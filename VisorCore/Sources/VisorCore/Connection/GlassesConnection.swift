import Foundation

// Ported from core/connection/GlassesConnection.kt, GlassesState.kt, SessionHost.kt and GlassesSessionHost.kt.
//
// Concurrency model. The Kotlin class runs its event collector, timers and lifecycle steps as coroutines; here they run
// as closures on one serial ConnectionLoop, so no two of them ever overlap, exactly as on a single-threaded coroutine
// dispatcher. Timers come from the loop too, so a test can drive the whole thing on virtual time (Tests: VirtualLoop).
// Suspending session calls (stop, addLink, dropLink) are callbacks that continue on the loop.

// MARK: - State

/// Where the glasses are reached.
public enum GlassesLink: Equatable, CustomStringConvertible {
    /// An address as Android's `BluetoothAdapter.checkBluetoothAddress` reads it.
    case bluetooth(address: String)
    /// The glasses' socket on Wi-Fi.
    case wifi(host: String, port: Int)

    public var description: String {
        switch self {
        case let .bluetooth(a): return "bt:\(a)"
        case let .wifi(h, p): return "wifi:\(h):\(p)"
        }
    }
}

/// Which glasses, and how to reach them.
public struct GlassesTarget: Equatable {
    public var link: GlassesLink
    public var serial: String
    public init(link: GlassesLink, serial: String) { self.link = link; self.serial = serial }
}

/// Everything the app knows about the connection, in one value.
public struct GlassesState: Equatable {
    /// Nil when no glasses are claimed on this machine, or before the store is read.
    public var target: GlassesTarget? = nil
    /// True once the store was read and holds no glasses.
    public var noGlasses = false
    public var link: LinkState = .disconnected
    /// Why the link last dropped, or why it paused: the session's own words.
    public var reason = ""
    /// What a person could do about a connect that failed. Nil when none has.
    public var failure: ConnectFailure? = nil
    /// The verdict, once one has been reached on this attempt.
    public var diagnosis: Diagnosis? = nil
    /// svc28's device state on this attempt: the 2005 snapshot with every later push merged in.
    public var device: DeviceState? = nil
    /// svc100's answer on this attempt, the canary's reply decoded.
    public var info: DeviceInfo? = nil
    public init(target: GlassesTarget? = nil, noGlasses: Bool = false) { self.target = target; self.noGlasses = noGlasses }
}

// MARK: - Loop

/// A cancellable timer from a [ConnectionLoop].
public protocol LoopTimer: AnyObject { func cancel() }

/// One serial executor with timers. Every closure runs alone, in submission order.
public protocol ConnectionLoop: AnyObject {
    func run(_ work: @escaping () -> Void)
    func after(_ millis: Int64, _ work: @escaping () -> Void) -> LoopTimer
    /// True when called from a closure this loop is running.
    var isCurrent: Bool { get }
}

/// The production loop: a serial dispatch queue.
public final class DispatchLoop: ConnectionLoop, @unchecked Sendable {
    private let queue: DispatchQueue
    private let key = DispatchSpecificKey<ObjectIdentifier>()

    public init(label: String = "visor.connection") {
        queue = DispatchQueue(label: label)
        queue.setSpecific(key: key, value: ObjectIdentifier(self))
    }

    public var isCurrent: Bool { DispatchQueue.getSpecific(key: key) == ObjectIdentifier(self) }
    public func run(_ work: @escaping () -> Void) { queue.async(execute: work) }

    private final class Item: LoopTimer {
        let item: DispatchWorkItem
        init(_ item: DispatchWorkItem) { self.item = item }
        func cancel() { item.cancel() }
    }

    public func after(_ millis: Int64, _ work: @escaping () -> Void) -> LoopTimer {
        let item = DispatchWorkItem(block: work)
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(max(0, millis))), execute: item)
        return Item(item)
    }
}

/// A hot stream of values, as Kotlin's `MutableSharedFlow(extraBufferCapacity = 64, DROP_OLDEST)`: a slow reader
/// loses the oldest values and never stalls the writer.
public final class Broadcast<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [UInt64: AsyncStream<T>.Continuation] = [:]
    private var observers: [(id: UInt64, f: (T) -> Void)] = []
    private var next: UInt64 = 0
    private let buffer: Int

    public init(buffer: Int = 64) { self.buffer = buffer }

    /// Values from now on.
    public func stream() -> AsyncStream<T> {
        AsyncStream(bufferingPolicy: .bufferingNewest(buffer)) { cont in
            lock.lock()
            let id = next
            next += 1
            streams[id] = cont
            lock.unlock()
            cont.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); self.streams[id] = nil; self.lock.unlock()
            }
        }
    }

    /// Call [observer] with every value, on the writer's thread. It must return at once.
    @discardableResult
    public func observe(_ observer: @escaping (T) -> Void) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        let id = next
        next += 1
        observers.append((id, observer))
        return id
    }

    /// Stop calling the observer [observe] returned [id] for.
    public func unobserve(_ id: UInt64) {
        lock.lock(); observers.removeAll { $0.id == id }; lock.unlock()
    }

    func emit(_ value: T) {
        lock.lock()
        let s = Array(streams.values)
        let o = observers
        lock.unlock()
        for c in s { c.yield(value) }
        for (_, f) in o { f(value) }
    }
}

// MARK: - Session seam

/// One live session, as the layer above it needs to see one.
public protocol SessionHost: AnyObject {
    /// True once the svc36 exchange has completed in both directions on this attempt.
    var trustComplete: Bool { get }
    /// True once the glasses have sent their own svc36 credential on this attempt, even if they refused ours.
    var credentialReceived: Bool { get }
    /// What the glasses sent in the link handshake, or nil before the link is up.
    var handshake: String? { get }
    /// The session's secure link, for a relay to carry sub-streams on.
    var link: SecureLink? { get }
    /// True while the traffic runs on the link [addLink] brought up.
    var onAddedLink: Bool { get }
    /// Start, and hand every event to [events], in order, one at a time. The connection is the only consumer.
    func start(events: @escaping (SessionEvent) -> Void)
    /// Finish; call [done] (on any thread) once the socket has been let go of.
    func stop(_ done: @escaping () -> Void)
    /// Run [work] on the session's own task, with its live mux.
    func submit(_ work: @escaping (DataXConnection) async throws -> Void)
    /// Bring [link] up beside the session's own and move the traffic onto it, every channel kept.
    func addLink(_ link: GlassesLink, _ done: @escaping (LinkMove) -> Void)
    /// Move the traffic back to the session's own link and close the one [addLink] brought up.
    func dropLink(_ done: @escaping (LinkMove) -> Void)
}

/// Builds one [SessionHost] per connection.
public protocol SessionHostFactory: AnyObject {
    func create(_ target: GlassesTarget, _ bundle: IdentityBundle?) -> SessionHost
}

/// A [SessionHostFactory] from a closure.
public final class SessionHostFactoryFn: SessionHostFactory {
    private let make: (GlassesTarget, IdentityBundle?) -> SessionHost
    public init(_ make: @escaping (GlassesTarget, IdentityBundle?) -> SessionHost) { self.make = make }
    public func create(_ target: GlassesTarget, _ bundle: IdentityBundle?) -> SessionHost { make(target, bundle) }
}

/// The real session, behind the seam the connection is written against.
public final class GlassesSessionHost: SessionHost, @unchecked Sendable {
    private let session: GlassesSession
    private let transports: ((GlassesLink) -> Transport)?
    private let trust: () -> TrustExchange?

    public init(_ session: GlassesSession, transports: ((GlassesLink) -> Transport)? = nil, trust: @escaping () -> TrustExchange? = { nil }) {
        self.session = session
        self.transports = transports
        self.trust = trust
    }

    public var trustComplete: Bool { session.trustResult?.complete == true }
    public var credentialReceived: Bool { session.trustResult?.rxOk == true }
    public var handshake: String? { session.handshake }
    public var link: SecureLink? { session.link }
    public var onAddedLink: Bool { session.onExtraLink }

    public func start(events: @escaping (SessionEvent) -> Void) {
        session.start()
        let channel = session.events
        Task {
            while let event = try? await channel.receive() { events(event) }
        }
    }

    public func stop(_ done: @escaping () -> Void) {
        let session = self.session
        Task { await session.stop(); done() }
    }

    public func submit(_ work: @escaping (DataXConnection) async throws -> Void) {
        session.submit { running in
            // `connection` is nil between attempts. A command queued then runs when the next attempt has one.
            if let connection = running.connection { try await work(connection) }
        }
    }

    public func addLink(_ link: GlassesLink, _ done: @escaping (LinkMove) -> Void) {
        guard let pipes = transports else { done(LinkMove(ok: false, detail: "this session cannot add a link")); return }
        let session = self.session, next = pipes(link), nextTrust = trust()
        Task { done(await session.addLink(next, nextTrust)) }
    }

    public func dropLink(_ done: @escaping (LinkMove) -> Void) {
        let session = self.session
        Task { done(await session.dropLink()) }
    }
}

/// Builds a real session on a real transport, with the svc36 exchange the bundle's key needs.
public final class RealSessionHostFactory: SessionHostFactory {
    private let transports: (GlassesLink) -> Transport
    private let responders: [Int: Responder]
    private let trust: (IdentityBundle) -> TrustExchange?

    public init(transports: @escaping (GlassesLink) -> Transport, responders: [Int: Responder] = [:],
                trust: @escaping (IdentityBundle) -> TrustExchange?) {
        self.transports = transports
        self.responders = responders
        self.trust = trust
    }

    public func create(_ target: GlassesTarget, _ bundle: IdentityBundle?) -> SessionHost {
        let session = GlassesSession(transport: transports(target.link), trust: bundle.flatMap(trust))
        for (service, responder) in responders.sorted(by: { $0.key < $1.key }) { session.addResponder(service, responder) }
        let trust = self.trust
        return GlassesSessionHost(session, transports: transports) { bundle.flatMap(trust) }
    }
}

// MARK: - Connection

/// The one object that decides which glasses, holds one session, and publishes one state.
public final class GlassesConnection: @unchecked Sendable {
    private let store: IdentityStore
    private let hosts: SessionHostFactory
    private let chooses: Bool
    /// The serial loop everything here runs on; the helpers (Shutter, Nexus, Captions...) run on it too.
    let loop: ConnectionLoop
    /// Where request ids come from; the helpers draw theirs here too.
    let random: RandomSource
    /// Wall clock in epoch millis and time zone id: what syncClock sends, and Captions' timestamps.
    let clock: () -> Int64
    let zone: String

    // Everything below is touched only on the loop, except what `lock` guards (read from any thread).
    private let lock = NSLock()
    private var _state = GlassesState()
    private var _pair: String?
    private var _running = false
    private var _paused = false
    private var _host: SessionHost?
    private var _bluetooth: GlassesTarget?
    private var _statusChannel: (DataXConnection, Int)?

    /// The helpers' state collectors, woken in Kotlin's StateFlow slot order.
    let stateSlots = StateSlots()
    /// Every change of [state], newest last.
    public let stateUpdates = Broadcast<GlassesState>()
    /// Every service message but airship's and the live stream's, undecoded; svc28 and svc100 also land in [state].
    public let serviceData = Broadcast<(serviceId: Int, messageType: Int, payload: [UInt8])>()
    /// What the session reported as a protocol error, and any service message that would not decode.
    public let warnings = Broadcast<String>()
    /// Every DataX status the glasses send but svc36's 0x1000, OK included.
    public let errors = Broadcast<(serviceId: Int, channelId: Int, errorId: Int)>()
    /// Every change of [pair].
    public let pairUpdates = Broadcast<String?>()
    /// Every change of [running].
    public let runningUpdates = Broadcast<Bool>()

    private final class Job {
        var cancelled = false
        var timers: [Timer] = []
        func cancel() { cancelled = true; for t in timers { t.cancel() }; timers = [] }
    }
    private final class Timer {
        var cancelled = false
        var timer: LoopTimer?
        func cancel() { cancelled = true; timer?.cancel(); timer = nil }
    }

    private var job: Job?
    private let lifecycle: LoopMutex
    private var started = false // Kotlin lastScope != null
    private var lastOverride: GlassesTarget?

    // Per attempt, and reset on CONNECTING.
    private var canaryAnswered = false
    private var judged = false
    private var deadline: Timer?
    // svc28 state that came before svc100 said which model this is. Let through after a while if svc100 never decodes.
    private var heldStatus: [(Int, [UInt8])] = []
    private var holdingStatus = true
    private var statusTimer: Timer?

    static let canaryTimeoutMillis: Int64 = 20_000
    /// How long svc28 waits for svc100 before it is applied anyway.
    static let statusHoldMillis: Int64 = 5_000
    static let heldStatusMax = 64

    public init(store: IdentityStore, hosts: SessionHostFactory, chooses: Bool = true,
                loop: ConnectionLoop = DispatchLoop(), random: RandomSource = SystemRandom(),
                clock: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) },
                zone: String = TimeZone.current.identifier) {
        self.clock = clock
        self.zone = zone
        self.store = store
        self.hosts = hosts
        self.chooses = chooses
        self.loop = loop
        self.random = random
        lifecycle = LoopMutex(loop)
        _pair = (try? store.currentSerial()) ?? nil
    }

    // MARK: Published values

    public var state: GlassesState { lock.lock(); defer { lock.unlock() }; return _state }
    /// The serial of the pair Visor is for: the one connected, or chosen last.
    public var pair: String? { lock.lock(); defer { lock.unlock() }; return _pair }
    /// True from [start] until [stop] has let go of the socket.
    public var running: Bool { lock.lock(); defer { lock.unlock() }; return _running }
    /// True from [pause] until the session opens again.
    public var paused: Bool { lock.lock(); defer { lock.unlock() }; return _paused }
    /// True while the session runs on Wi-Fi for a lease, with Bluetooth to come back to.
    public var onWifi: Bool { lock.lock(); let b = _bluetooth; lock.unlock(); return b != nil || onAddedWifi }
    /// True while the traffic runs on a Wi-Fi link [addWifi] brought up beside the Bluetooth one.
    public var onAddedWifi: Bool { lock.lock(); let h = _host; lock.unlock(); return h?.onAddedLink == true }
    /// The current session's link handshake line, for the event log.
    public var handshake: String? { lock.lock(); let h = _host; lock.unlock(); return h?.handshake }
    /// The current session's secure link, while it has one.
    public var link: SecureLink? { lock.lock(); let h = _host; lock.unlock(); return h?.link }

    private var host: SessionHost? {
        get { lock.lock(); defer { lock.unlock() }; return _host }
        set { lock.lock(); _host = newValue; lock.unlock() }
    }
    private var bluetooth: GlassesTarget? {
        get { lock.lock(); defer { lock.unlock() }; return _bluetooth }
        set { lock.lock(); _bluetooth = newValue; lock.unlock() }
    }
    private var statusChannel: (DataXConnection, Int)? {
        get { lock.lock(); defer { lock.unlock() }; return _statusChannel }
        set { lock.lock(); _statusChannel = newValue; lock.unlock() }
    }

    private func update(_ change: (inout GlassesState) throws -> Void) rethrows {
        lock.lock()
        var s = _state
        do { try change(&s) } catch { lock.unlock(); throw error }
        let changed = s != _state
        _state = s
        lock.unlock()
        if changed { stateUpdates.emit(s); stateSlots.makePending() }
    }
    private func setRunning(_ v: Bool) {
        lock.lock(); let changed = _running != v; _running = v; lock.unlock()
        if changed { runningUpdates.emit(v) }
    }
    private func setPair(_ v: String?) {
        lock.lock(); let changed = _pair != v; _pair = v; lock.unlock()
        if changed { pairUpdates.emit(v) }
    }
    private func setPaused(_ v: Bool) { lock.lock(); _paused = v; lock.unlock() }

    /// Continue on the loop: at once when already there, else as the next closure.
    private func onLoop(_ work: @escaping () -> Void) { if loop.isCurrent { work() } else { loop.run(work) } }

    // MARK: Lifecycle

    /// Choose a target, open a session on it, and keep the state current until [stop].
    public func start(override: GlassesTarget? = nil) {
        onLoop { [self] in
            bluetooth = nil
            open(override)
        }
    }

    /// Move the session to [target], a Wi-Fi link, as the Meta app's link manager does for a lease.
    public func moveToWifi(_ target: GlassesTarget) async { await withCheckedContinuation { c in moveToWifi(target) { c.resume() } } }

    func moveToWifi(_ target: GlassesTarget, _ done: @escaping () -> Void) {
        onLoop { [self] in
            guard let current = state.target else { return done() }
            if bluetooth == nil {
                guard case .bluetooth = current.link else { return done() }
                bluetooth = current
            }
            reopen(target, done)
        }
    }

    /// Bring [target], a Wi-Fi link, up beside the Bluetooth one and move the traffic onto it.
    public func addWifi(_ target: GlassesTarget) async -> LinkMove { await withCheckedContinuation { c in addWifi(target) { c.resume(returning: $0) } } }

    func addWifi(_ target: GlassesTarget, _ done: @escaping (LinkMove) -> Void) {
        onLoop { [self] in
            lifecycle.withLock { unlock in
                guard let current = self.host, self.state.link == .ready else {
                    unlock(); return done(LinkMove(ok: false, detail: "the glasses are not connected"))
                }
                current.addLink(target.link) { move in self.onLoop { unlock(); done(move) } }
            }
        }
    }

    /// Back on Bluetooth after [addWifi], with the Wi-Fi link closed.
    public func dropWifi() async -> LinkMove { await withCheckedContinuation { c in dropWifi { c.resume(returning: $0) } } }

    func dropWifi(_ done: @escaping (LinkMove) -> Void) {
        onLoop { [self] in
            lifecycle.withLock { unlock in
                guard let current = self.host else { unlock(); return done(LinkMove(ok: false, detail: "no session")) }
                current.dropLink { move in self.onLoop { unlock(); done(move) } }
            }
        }
    }

    /// Back on the Bluetooth link the session left for [moveToWifi].
    public func backToBluetooth() async { await withCheckedContinuation { c in backToBluetooth { c.resume() } } }

    func backToBluetooth(_ done: @escaping () -> Void) {
        onLoop { [self] in
            guard let target = bluetooth else { return done() }
            bluetooth = nil
            reopen(target, done)
        }
    }

    private func reopen(_ target: GlassesTarget, _ done: @escaping () -> Void) {
        lifecycle.withLock { unlock in
            guard self.started, self.running else { unlock(); return done() }
            self.drop {
                self.open(target)
                unlock(); done()
            }
        }
    }

    /// [stop], then [start] on [target], as one step; nothing happens when [skip] holds for the state at that time.
    public func restart(_ target: GlassesTarget?, skip: @escaping (GlassesState) -> Bool = { _ in false }) async {
        await withCheckedContinuation { c in restart(target, skip: skip) { c.resume() } }
    }

    func restart(_ target: GlassesTarget?, skip: @escaping (GlassesState) -> Bool = { _ in false }, _ done: @escaping () -> Void) {
        onLoop { [self] in
            lifecycle.withLock { unlock in
                if skip(self.state) { unlock(); return done() }
                self.halt {
                    self.open(target)
                    unlock(); done()
                }
            }
        }
    }

    private func open(_ override: GlassesTarget?) {
        setPaused(false)
        started = true
        lastOverride = override
        setRunning(true)
        let job = Job()
        self.job = job
        // Kotlin launches this; it runs as the next closure on the loop.
        loop.run { [self] in
            if job.cancelled { return }
            let bundle: IdentityBundle?
            if let override { bundle = (try? store.load(override.serial)) ?? nil } else { bundle = (try? store.chosen()) ?? nil }
            if chooses, let serial = override?.serial ?? bundle?.serial { try? store.choose(serial) }
            let target = override ?? bundle.map { GlassesTarget(link: .bluetooth(address: $0.glassesAddress), serial: $0.serial) }
            guard let target else {
                update { $0 = GlassesState(noGlasses: true) }
                return
            }
            if chooses { setPair(target.serial) }
            update { $0 = GlassesState(target: target) }
            let opened = hosts.create(target, bundle)
            host = opened
            opened.start { [weak self] event in
                guard let self else { return }
                self.loop.run {
                    if job.cancelled { return }
                    self.onEvent(event, opened, bundle, job)
                }
            }
        }
    }

    /// Let go of the link without ending the connection, so another session can have the glasses.
    public func pause(_ why: String) async { await withCheckedContinuation { c in pause(why) { c.resume() } } }

    func pause(_ why: String, _ done: @escaping () -> Void) {
        onLoop { [self] in
            lifecycle.withLock { unlock in
                // The session that takes over runs on Wi-Fi of its own; this one comes back on Bluetooth.
                if let b = self.bluetooth { self.lastOverride = b }
                self.bluetooth = nil
                self.setPaused(true)
                self.drop {
                    self.update { $0.link = .disconnected; $0.reason = why }
                    unlock(); done()
                }
            }
        }
    }

    /// Reconnect after [pause], unless [stop] ran in between. A stop or restart under way decides instead.
    public func resume() {
        onLoop { [self] in
            guard started, lifecycle.tryLock() else { return }
            if running && job == nil { open(lastOverride) }
            lifecycle.unlock()
        }
    }

    /// Ask svc28 again on the session's own status channel: the glasses answer with a fresh full snapshot.
    public func refreshDeviceState() {
        if statusChannel == nil { return }
        let random = self.random
        submit { [weak self] mux in
            // Only on the connection that opened it: on the next one that id belongs to another service.
            guard let self, let current = self.statusChannel else { return }
            if current.0 === mux { self.statusChannel = (mux, try await subscribeOn(mux, current.1, random)) }
        }
    }

    /// Run [work] on the session with its mux: queued until READY while it reconnects, dropped when there is no session.
    public func submit(_ work: @escaping (DataXConnection) async throws -> Void) { host?.submit(work) }

    /// Finish, and do not return until the session has let go of the socket AND the event handling has stopped.
    public func stop() async { await withCheckedContinuation { c in stop { c.resume() } } }

    func stop(_ done: @escaping () -> Void) {
        onLoop { [self] in lifecycle.withLock { unlock in self.halt { unlock(); done() } } }
    }

    private func halt(_ then: @escaping () -> Void) {
        bluetooth = nil
        drop {
            self.setRunning(false)
            then()
        }
    }

    // Let go of the session and stop its event handling.
    private func drop(_ then: @escaping () -> Void) {
        statusChannel = nil
        let finish = { [self] in
            host = nil
            job?.cancel()
            job = nil
            then()
        }
        if let h = host { h.stop { self.onLoop(finish) } } else { finish() }
    }

    // MARK: Events

    private func onEvent(_ event: SessionEvent, _ host: SessionHost, _ bundle: IdentityBundle?, _ job: Job) {
        switch event {
        case let .linkStateChanged(linkState, reason):
            let fresh = linkState == .connecting
            if fresh { newAttempt() }
            // Glasses can turn the key down and still end link setup, then refuse every service: that is no link.
            let refused = linkState == .ready && !host.trustComplete && host.credentialReceived
            update {
                $0.link = refused ? .lost : linkState
                // The session publishes CONNECTING at the top of every attempt, so that is where the slate is cleared.
                $0.reason = fresh ? "" : reason
                if fresh { $0.failure = nil }
                // A refused key outlives the retries (newAttempt keeps it); a link that comes up is judged afresh.
                if refused { $0.diagnosis = .evicted } else if linkState == .ready { $0.diagnosis = nil }
            }
            if refused { judge(host, bundle) }
            else if linkState == .ready { onReady(host, bundle, job) }
            // An attempt that ended without a verdict gets one now.
            else if linkState == .lost || linkState == .disconnected { judge(host, bundle) }

        case let .connectFailed(failure):
            update { $0.failure = failure }

        case let .serviceData(serviceId, messageType, payload):
            // Whenever it arrives: an answer can legitimately come before READY.
            if serviceId == SVC_PEER_BUILD_INFO && messageType == MT_PEER_DEVICE_INFO {
                canaryAnswered = true
                decodeInto(serviceId, messageType, payload) { s in s.info = try decodePeerDeviceInfo(payload) }
                releaseHeld()
                judge(host, bundle)
            }
            if serviceId == SVC_STATUS && isDeviceStateType(messageType) {
                // How it is framed depends on the model, which svc100 names: what comes first waits for it.
                let held = holdingStatus && state.info == nil && heldStatus.count < Self.heldStatusMax
                if held { heldStatus.append((messageType, payload)) } else { applyStatus(messageType, payload) }
            }
            // Airship's file chunks and the live stream's frames are their responders' business.
            if serviceId != SVC_AIRSHIP && serviceId != SVC_MEDIA_STREAMING_CONTROL {
                serviceData.emit((serviceId, messageType, payload))
            }

        case let .protocolError(detail):
            warnings.emit(detail)

        case let .dataXError(serviceId, channelId, errorId):
            errors.emit((serviceId, channelId, errorId))
        }
    }

    private func applyStatus(_ messageType: Int, _ payload: [UInt8]) {
        decodeInto(SVC_STATUS, messageType, payload) { s in
            s.device = try decodeDeviceStatePush(payload, display: isDisplayBuild(s.info?.build), base: s.device)
        }
    }

    // Applies what svc28 held back, in order; [stop] ends the hold in the same step.
    private func releaseHeld(stop: Bool = false) {
        if stop { holdingStatus = false }
        let held = heldStatus
        heldStatus = []
        for (type, payload) in held { applyStatus(type, payload) }
    }

    /// Fold a decoded service message into the state, or report why it would not decode.
    private func decodeInto(_ serviceId: Int, _ messageType: Int, _ payload: [UInt8], _ apply: (inout GlassesState) throws -> Void) {
        do { try update(apply) } catch {
            let hex = String(messageType, radix: 16)
            let what = "ServiceData(service=\(serviceId), type=0x\(String(repeating: "0", count: max(0, 4 - hex.count)) + hex), \(payload.count) bytes)"
            warnings.emit("could not decode \(what): \(errorMessage(error) ?? "null")")
        }
    }

    private func newAttempt() {
        statusChannel = nil
        heldStatus = []
        holdingStatus = true
        statusTimer?.cancel()
        statusTimer = nil
        canaryAnswered = false
        judged = false
        deadline?.cancel()
        deadline = nil
        // A refused key stays said through the reconnect ladder: every try ends the same way until READY.
        update {
            if $0.diagnosis != .evicted { $0.diagnosis = nil }
            $0.device = nil
            $0.info = nil
        }
    }

    private func launchTimer(_ job: Job, _ millis: Int64, _ body: @escaping () -> Void) -> Timer {
        let t = Timer()
        job.timers.append(t)
        t.timer = loop.after(millis) {
            if t.cancelled || job.cancelled { return }
            job.timers.removeAll { $0 === t }
            body()
        }
        return t
    }

    /// Ask svc100, then start the clock on the answer.
    private func onReady(_ host: SessionHost, _ bundle: IdentityBundle?, _ job: Job) {
        let random = self.random, clock = self.clock, zone = self.zone
        // One piece of work, so they go out in this order.
        host.submit { [weak self] connection in
            try await askPeerDeviceInfo(connection)
            let channel = try await subscribeOn(connection, nil, random)
            self?.statusChannel = (connection, channel)
            try await syncClock(connection, random, nowMillis: clock(), zone: zone)
        }
        statusTimer = launchTimer(job, Self.statusHoldMillis) { [self] in
            if canaryAnswered { return }
            releaseHeld(stop: true)
        }
        if canaryAnswered {
            judge(host, bundle)
            return
        }
        deadline = launchTimer(job, Self.canaryTimeoutMillis) { [self] in
            deadline = nil
            judge(host, bundle)
        }
    }

    /// Decide once per attempt, as soon as the answer cannot change.
    private func judge(_ host: SessionHost, _ bundle: IdentityBundle?) {
        if judged { return }
        judged = true
        deadline?.cancel()
        deadline = nil
        let diagnosis = VisorCore.diagnose(trustOk: host.trustComplete, canaryAnswered: canaryAnswered,
                                           credentialReceived: host.credentialReceived)
        // Against what is stored now: a pair forgotten meanwhile stays gone.
        if let bundle {
            _ = try? store.update(bundle.serial) { b in
                var b = b
                b.state = stateAfter(b.state, diagnosis)
                return b
            }
        }
        update { $0.diagnosis = diagnosis }
    }
}

/// Kotlin's FIFO `Mutex` for closures on one loop. The owner calls `unlock` exactly once.
final class LoopMutex {
    private let loop: ConnectionLoop
    private var held = false
    private var waiters: [() -> Void] = []

    init(_ loop: ConnectionLoop) { self.loop = loop }

    func withLock(_ body: @escaping (_ unlock: @escaping () -> Void) -> Void) {
        if !held {
            held = true
            body(unlock)
        } else {
            waiters.append { [unowned self] in body(self.unlock) }
        }
    }

    func tryLock() -> Bool {
        if held { return false }
        held = true
        return true
    }

    func unlock() {
        if waiters.isEmpty { held = false; return }
        // Ownership passes straight to the next waiter, which resumes as its own closure.
        let next = waiters.removeFirst()
        loop.run(next)
    }
}
