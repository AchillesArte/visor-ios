import Foundation

/// Work for the session to do on the link. Runs on the session's own command task.
public typealias SessionCommand = (GlassesSession) async throws -> Void

/// Runs for every message of one service, before the message is published.
public protocol Responder: AnyObject {
    func respond(_ message: DataXMessage, _ connection: DataXConnection) async throws
    /// The peer closed [channelId], a channel of this service.
    func closed(_ channelId: Int, _ connection: DataXConnection) async throws
}

public extension Responder {
    func closed(_ channelId: Int, _ connection: DataXConnection) async throws {}
}

/// How a link switch went: [ok], and what happened, for the event log.
public struct LinkMove: Equatable {
    public let ok: Bool
    public let detail: String
}

/// The text a Kotlin `Throwable.message` would carry for [error], or nil.
public func errorMessage(_ error: Error) -> String? {
    switch error {
    case let e as TransportClosedError: return e.message
    case let e as TransportConnectError: return e.message
    case let e as AuthenticationError: return e.message
    case let e as SessionError:
        switch e {
        case .handshake(let m), .channelRefused(let m), .illegalState(let m), .linkTimeout(let m): return m
        }
    case let e as ProtocolError:
        switch e { case .format(let m), .invalidArgument(let m): return m }
    case let e as VisorCryptoError: return String(describing: e)
    default: return nil
    }
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    /// Kotlin `compareAndSet(false, true)`.
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if value { return false }; value = true; return true }
}

/// Run [body], closing [transport] if it waits on the peer longer than [millis].
public func withLinkDeadline<T>(_ transport: Transport, _ millis: Int64, _ what: String,
                                _ body: () async throws -> T) async throws -> T {
    let settled = AtomicFlag()
    let watchdog = Task {
        try await Task.sleep(nanoseconds: UInt64(max(0, millis)) * 1_000_000)
        if settled.claim() { transport.close() }
    }
    defer { watchdog.cancel() }
    do {
        let result = try await body()
        _ = settled.claim()
        return result
    } catch {
        // A failed claim means the watchdog got there first, so this failure IS the deadline.
        if !(error is CancellationError) && !settled.claim() { throw SessionError.linkTimeout(what) }
        throw error
    }
}

/// The one object that owns the link. Ported from core/session/GlassesSession.kt.
public final class GlassesSession: @unchecked Sendable {
    public struct Timing {
        /// How long the glasses get to send their EndLinkSetup.
        public var endLinkSetupMillis: Int64 = 5_000
        /// How long one read may wait during link setup.
        public var linkSetupReadMillis: Int64 = 10_000
        /// How long the glasses get to answer a SwitchTransportLink with their own.
        public var switchMillis: Int64 = 5_000
        /// While on the added link: a question this often, and how long a silence ends the attempt.
        public var watchMillis: Int64 = 4_000
        public var silentMillis: Int64 = 10_000
        public var backoffMillis: [Int64] = [1_000, 2_000, 4_000, 8_000]
        public init() {}
    }

    /// 0x1000 is the success status svc36 answers with; DataX's own is [ok].
    static let success = 0x1000
    /// DataX service_not_found: what a peer answers for a service it does not host.
    static let serviceNotFound = 0xC001
    /// DataX status for a channel the peer no longer has.
    static let channelGone = 0xC002
    static let refusedPeerServices: Set<Int> = [30, 79]
    static let ok = 0
    static let connectionMonitor = 4

    private let transport: Transport
    private let trust: TrustExchange?
    private let random: RandomSource
    private let timing: Timing
    private let lock = NSLock()

    private let eventChannel = AsyncChannel<SessionEvent>()
    private let commandChannel = AsyncChannel<SessionCommand>()
    private var responders: [Int: Responder] = [:]
    private let stopSignal = Deferred<Void>()

    private var _stopped = false
    private var stopped: Bool { lock.lock(); defer { lock.unlock() }; return _stopped }

    private var supervisor: Task<Void, Never>?
    private var secureLink: SecureLink?
    private var registry = ChannelRegistry()
    private var _connection: DataXConnection?
    private var _trustResult: TrustResult?
    private var attemptActive = false
    private var mainFrames: LinkFrames?
    private var attemptTasks: [Task<Void, Never>] = []

    private final class Extra { let transport: Transport; let pump: Task<Void, Never>
        init(_ t: Transport, _ p: Task<Void, Never>) { transport = t; pump = p } }
    private var extra: Extra?
    private var _onExtraLink = false

    public init(transport: Transport, trust: TrustExchange? = nil, random: RandomSource = SystemRandom(), timing: Timing = Timing()) {
        self.transport = transport
        self.trust = trust
        self.random = random
        self.timing = timing
    }

    /// Everything that happens on the link. One consumer, unbounded, drops nothing. Throws [ChannelClosed] after [stop].
    public func nextEvent() async throws -> SessionEvent { try await eventChannel.receive() }
    public var events: AsyncChannel<SessionEvent> { eventChannel }

    /// The live channel mux, rebuilt on every connect.
    public var connection: DataXConnection? { lock.lock(); defer { lock.unlock() }; return _connection }
    public var trustResult: TrustResult? { lock.lock(); defer { lock.unlock() }; return _trustResult }
    /// The handshake line of the current attempt, once its link is up.
    public var handshake: String? { link?.handshake }
    /// The link of the attempt under way, for a relay to borrow its sub-streams.
    public var link: SecureLink? { lock.lock(); defer { lock.unlock() }; return secureLink }
    /// True while the traffic runs on the link [addLink] brought up.
    public var onExtraLink: Bool { lock.lock(); defer { lock.unlock() }; return _onExtraLink }

    /// Start connecting. Returns at once; the work happens on a task.
    public func start() {
        let task = Task { [self] in await supervise() }
        lock.lock(); supervisor = task; lock.unlock()
    }

    /// Ask the session to finish, and wait until it lets go of the socket.
    public func stop() async {
        lock.lock(); _stopped = true; let added = extra; let sup = supervisor; supervisor = nil; lock.unlock()
        stopSignal.complete(())
        added?.transport.close()
        transport.close()
        await sup?.value
        eventChannel.close()
    }

    /// Queue work for the session's command task.
    public func submit(_ command: @escaping SessionCommand) { commandChannel.send(command) }

    /// Run [responder] for every message of [serviceId], before the message is published.
    public func addResponder(_ serviceId: Int, _ responder: Responder) {
        lock.lock(); responders[serviceId] = responder; lock.unlock()
    }

    private func responder(_ serviceId: Int) -> Responder? { lock.lock(); defer { lock.unlock() }; return responders[serviceId] }

    private func publish(_ event: SessionEvent) { eventChannel.send(event) }

    /// Connect, then keep reconnecting with backoff until [stop].
    private func supervise() async {
        var attempt = 0
        while true {
            if await runOnce() { attempt = 0 }
            if stopped { return }
            let wait = timing.backoffMillis[min(attempt, timing.backoffMillis.count - 1)]
            _ = try? await withTimeoutOrNil(wait) { try await self.stopSignal.await() }
            if stopped { return }
            attempt += 1
        }
    }

    /// One connection attempt.
    private func runOnce() async -> Bool {
        var reachedReady = false
        lock.lock(); _trustResult = nil; lock.unlock()
        publish(.linkStateChanged(.connecting))
        do {
            try await transport.connect()
            publish(.linkStateChanged(.linkSetup))
            let link = SecureLink(transport: transport, random: random)
            lock.lock(); secureLink = link; lock.unlock()
            try await withLinkDeadline(transport, timing.linkSetupReadMillis, "the glasses stopped answering during link setup") {
                try await link.open()
            }
            let registry = ChannelRegistry()
            let frames = LinkFrames(link: link) { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); let on = self._onExtraLink; let e = self.extra; self.lock.unlock()
                if on { e?.transport.close() }
            }
            let mux = DataXConnection(link: link, registry: registry, frames: frames)
            lock.lock(); self.registry = registry; _connection = mux; mainFrames = frames; lock.unlock()

            let framePump = frames.start()
            let reader = try mux.startReader()
            lock.lock(); attemptActive = true; attemptTasks = []; lock.unlock()
            defer {
                reader.cancel()
                framePump.cancel()
                dropExtra()
                lock.lock(); attemptActive = false; let ts = attemptTasks; attemptTasks = []; lock.unlock()
                ts.forEach { $0.cancel() }
            }
            if let exchange = trust {
                publish(.linkStateChanged(.trust))
                guard let binding = link.binding else { throw SessionError.illegalState("Required value was null.") }
                let result = try await exchange.run(mux, binding)
                lock.lock(); _trustResult = result; lock.unlock()
                if !result.complete { publish(.protocolError(trustFault(result))) }
            }
            try await link.finishLinkSetup()
            _ = try await answerTheirEndLinkSetup(mux, transport, registry)
            try await settleChannels(mux)
            publish(.linkStateChanged(.ready))
            reachedReady = true
            try await pump()
            publish(.linkStateChanged(.disconnected))
        } catch is CancellationError {
            // Kotlin rethrows cancellation; the supervisor's task ends.
        } catch {
            if stopped {
                publish(.linkStateChanged(.disconnected))
            } else {
                let why = reason(error)
                publish(.protocolError(why))
                if let e = error as? TransportConnectError { publish(.connectFailed(e.failure)) }
                publish(.linkStateChanged(.lost, reason: why))
            }
        }
        lock.lock(); secureLink = nil; _connection = nil; lock.unlock()
        transport.close()
        return reachedReady
    }

    /// Wait for the glasses' own EndLinkSetup, acknowledge it on the mirror when [ack], and return it.
    private func answerTheirEndLinkSetup(_ mux: DataXConnection, _ on: Transport, _ channels: ChannelRegistry,
                                         ack: Bool = true) async throws -> DataXMessage {
        try await withLinkDeadline(on, timing.endLinkSetupMillis, "the glasses did not send their EndLinkSetup") {
            while true {
                let message = try await mux.receive()
                if isTheirEndLinkSetup(message, channels) {
                    if ack { try await mux.sendStatus(DataXConnection.mirror(message.info.channelId), Self.success) }
                    return message
                }
                if mux === connection { try await handleMessage(message) }
            }
        }
    }

    // The glasses answer on the link setup channel our RequestEncryption opened; the Neural Band on one of its own.
    private func isTheirEndLinkSetup(_ message: DataXMessage, _ channels: ChannelRegistry) -> Bool {
        let info = message.info
        if info.messageType != LinkSetupMsgTypeValue.endLinkSetup || info.flags.hasError { return false }
        return info.channelId == linkSetupChannel ||
            (DataXConnection.hasOriginatorBit(info.channelId) && info.serviceId == 0 && channels.serviceForInbound(info.channelId) == 0)
    }

    /// Bring [next] up beside the session's link, kept ready, then move the traffic onto it with svc10
    /// SwitchTransportLink. Fails with [next] closed; a move half done ends the attempt.
    public func addLink(_ next: Transport, _ nextTrust: TrustExchange?) async -> LinkMove {
        lock.lock(); let mux = _connection; let active = attemptActive; let hasExtra = extra != nil; lock.unlock()
        guard let mux, active else { return LinkMove(ok: false, detail: "the session is not up") }
        if hasExtra { return LinkMove(ok: false, detail: "a second link is already up") }
        var pump: Task<Void, Never>?
        do {
            try await next.connect()
            let link = SecureLink(transport: next, random: random)
            try await withLinkDeadline(next, timing.linkSetupReadMillis, "the glasses stopped answering on the new link") {
                try await link.open()
            }
            let frames = LinkFrames(link: link)
            pump = frames.start()
            let setupChannels = ChannelRegistry()
            let setup = DataXConnection(link: link, registry: setupChannels, frames: frames)
            let reader = try setup.startReader()
            let theirs: DataXMessage
            do {
                defer { reader.cancel() }
                if let nextTrust {
                    guard let binding = link.binding else { throw SessionError.illegalState("Required value was null.") }
                    let result = try await nextTrust.run(setup, binding)
                    if !result.complete { throw SessionError.illegalState(trustFault(result)) }
                }
                try await link.finishLinkSetup(main: false)
                theirs = try await answerTheirEndLinkSetup(setup, next, setupChannels, ack: false)
            }
            lock.lock(); extra = Extra(next, pump!); let main = secureLink; lock.unlock()
            let theirUuid = EndLinkSetup.linkUuid(theirs.payload).map(uuidText) ?? "null"
            let ready = "the new link is ready (ours \(uuidText(link.linkUuid)), theirs \(theirUuid))"
            guard let main else { throw SessionError.illegalState("Required value was null.") }
            guard let named = try await move(mux, { main.moveTx(to: next) }, frames, link.linkUuid) else {
                transport.close()
                return LinkMove(ok: false, detail: "\(ready); the glasses did not switch, so the session starts again")
            }
            lock.lock(); _onExtraLink = true; let mf = mainFrames; lock.unlock()
            mf?.drain()
            let watcher = Task { [self] in await watch(mux) }
            lock.lock(); attemptTasks.append(watcher); lock.unlock()
            return LinkMove(ok: true, detail: "\(ready); switched, the glasses named \(named)")
        } catch {
            pump?.cancel()
            next.close()
            lock.lock(); extra = nil; lock.unlock()
            return LinkMove(ok: false, detail: "the new link failed: \(errorMessage(error) ?? String(describing: type(of: error)))")
        }
    }

    /// Move the traffic back to the link the session opened on, then close the one [addLink] added.
    public func dropLink() async -> LinkMove {
        lock.lock(); let hasExtra = extra != nil; let frames = mainFrames; let on = _onExtraLink
        let mux = _connection; let main = secureLink; lock.unlock()
        if !hasExtra { return LinkMove(ok: false, detail: "no second link") }
        if on {
            guard let mux, let main, let frames else { return LinkMove(ok: false, detail: "the session is not up") }
            frames.dropping = false
            let moved = (try? await move(mux, { main.moveTx(to: self.transport) }, frames, main.linkUuid)) ?? nil
            if moved == nil {
                transport.close()
                return LinkMove(ok: false, detail: "the glasses did not switch back, so the session starts again")
            }
            lock.lock(); _onExtraLink = false; lock.unlock()
        }
        dropExtra()
        return LinkMove(ok: true, detail: "back on the first link; \(frames?.dropped ?? 0) frames came on it meanwhile")
    }

    /// While the traffic runs on the added link, asks the glasses something every watch interval and ends the attempt
    /// when nothing comes for the silent interval.
    private func watch(_ mux: DataXConnection) async {
        while onExtraLink && connection === mux {
            do { try await Task.sleep(nanoseconds: UInt64(timing.watchMillis) * 1_000_000) } catch { return }
            if !onExtraLink || connection !== mux { return }
            if monotonicNanos() - mux.heardAt > UInt64(timing.silentMillis) * 1_000_000 {
                publish(.protocolError("the Wi-Fi link went quiet; starting over on Bluetooth"))
                lock.lock(); let e = extra; lock.unlock()
                e?.transport.close()
                transport.close()
                return
            }
            try? await mux.sendOnService(LinkSwitch.service, LinkSwitch.getManifestVersion, [])
        }
    }

    private func dropExtra() {
        lock.lock()
        guard let added = extra else { lock.unlock(); return }
        extra = nil
        _onExtraLink = false
        lock.unlock()
        added.pump.cancel()
        added.transport.close()
    }

    /// SwitchTransportLink to the link [ours] names; once the glasses answer with their own switch, read [frames] and
    /// send there, under the session's cipher. Their target, or nil.
    private func move(_ mux: DataXConnection, _ sendThere: () -> Void, _ frames: FrameSource, _ ours: [UInt8]) async throws -> String? {
        let namedBox = NamedBox()
        let registry = self.registry
        let answered: (DataXMessage) -> Bool = { message in
            let info = message.info
            let theirs = !info.flags.hasError && DataXConnection.hasOriginatorBit(info.channelId) &&
                (info.messageType == LinkSwitch.switchLink || info.messageType == LinkSwitch.switchTransportLink) &&
                (info.serviceId == LinkSwitch.service || registry.serviceForInbound(info.channelId) == LinkSwitch.service)
            if theirs, let t = LinkSwitch.target(message.payload) { namedBox.set(uuidText(t)) }
            return theirs
        }
        let switched = try await mux.switchLinks(serviceId: LinkSwitch.service, messageType: LinkSwitch.switchTransportLink,
                                                 payload: try LinkSwitch.encode(target: ours), next: frames, answer: answered,
                                                 waitMillis: timing.switchMillis, move: sendThere)
        return switched ? namedBox.get() : nil
    }

    private final class NamedBox: @unchecked Sendable {
        private let lock = NSLock(); private var v = "nothing"
        func set(_ s: String) { lock.lock(); v = s; lock.unlock() }
        func get() -> String { lock.lock(); defer { lock.unlock() }; return v }
    }

    /// Drain what the glasses said during link setup before anyone allocates a local channel.
    private func settleChannels(_ mux: DataXConnection) async throws {
        while !stopped {
            guard let message = mux.poll() else { break }
            try await handleMessage(message)
        }
    }

    /// Read the link until [stop], with commands going out beside the reads, not between.
    private func pump() async throws {
        let commands = Task { [self] in
            while let command = try? await commandChannel.receive() {
                await guarded("a command") { try await command(self) }
            }
        }
        defer { commands.cancel() }
        while !Task.isCancelled && !stopped {
            guard let mux = connection else { throw SessionError.illegalState("Required value was null.") }
            try await handleMessage(try await mux.receive())
        }
    }

    private func handleMessage(_ message: DataXMessage) async throws {
        let info = message.info
        guard let mux = connection else { throw SessionError.illegalState("Required value was null.") }
        lock.lock(); let registry = self.registry; lock.unlock()

        // A peer-opened channel names its service on its first message only.
        if info.serviceId != 0 { registry.bindInbound(info.channelId, info.serviceId) }
        let serviceId = registry.serviceForInbound(info.channelId)

        if Self.refusedPeerServices.contains(serviceId) && DataXConnection.hasOriginatorBit(info.channelId) && !info.flags.hasError {
            try await mux.sendStatus(DataXConnection.mirror(info.channelId), Self.serviceNotFound)
        }
        // svc4, connection_monitor: the glasses' delivery check is confirmed with a bare OK status.
        if serviceId == Self.connectionMonitor && DataXConnection.hasOriginatorBit(info.channelId) &&
            !info.flags.hasError && !info.flags.isClosed {
            try await mux.sendStatus(DataXConnection.mirror(info.channelId), Self.ok)
        }
        if let r = responder(serviceId), !info.flags.hasError {
            await guarded("responder for service \(serviceId)") { try await r.respond(message, mux) }
        }
        if let closing = responder(message.closedService), info.flags.isClosed, !info.flags.hasError {
            await guarded("responder for service \(message.closedService)") { try await closing.closed(info.channelId, mux) }
        }
        if info.flags.hasError {
            if info.errorId != Self.success {
                if info.errorId != Self.ok {
                    publish(.protocolError(String(format: "service %d answered status 0x%04x on channel 0x%04x",
                                                  serviceId, info.errorId, info.channelId)))
                }
                if info.errorId == Self.serviceNotFound || info.errorId == Self.channelGone { mux.forgetServiceChannel(info.channelId) }
                publish(.dataXError(serviceId: serviceId, channelId: info.channelId, errorId: info.errorId))
            }
            return
        }
        // An empty close frame only ends a channel.
        if info.flags.isClosed && message.payload.isEmpty { return }
        publish(.serviceData(serviceId: serviceId, messageType: info.messageType, payload: message.payload))
    }

    /// A responder or command that fails is reported; the link goes on.
    private func guarded(_ what: String, _ work: () async throws -> Void) async {
        do { try await work() } catch is CancellationError {} catch {
            publish(.protocolError("\(what) failed: \(errorMessage(error) ?? "null")"))
        }
    }

    /// A failure reason a reader can act on.
    private func reason(_ error: Error) -> String {
        let m = errorMessage(error)
        let detail = (m?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? m : nil)
            ?? String(describing: type(of: error))
        return link?.lastCommand == StreamCommandValue.lost ? "\(detail) (the glasses signalled stream 0 LOST)" : detail
    }

    /// Say which direction of the trust exchange failed.
    private func trustFault(_ r: TrustResult) -> String {
        let status = r.refusal.map { String(format: " (status 0x%04x)", $0) } ?? ""
        var faults: [String] = []
        if !r.txOk { faults.append("the glasses did not accept our credential\(status)") }
        if !r.rxOk { faults.append("the glasses sent no credential of their own") }
        return "trust incomplete: \(faults.joined(separator: " and ")) (txOk=\(r.txOk) rxOk=\(r.rxOk))"
    }
}
