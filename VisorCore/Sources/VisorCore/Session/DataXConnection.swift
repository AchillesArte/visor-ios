import Foundation

/// Where a [DataXConnection] reads its sealed frames from.
public protocol FrameSource: AnyObject {
    func receive() async throws -> [UInt8]
}

/// A [FrameSource] from a closure (Kotlin `FrameSource { ... }`).
public final class ClosureFrameSource: FrameSource {
    private let body: () async throws -> [UInt8]
    public init(_ body: @escaping () async throws -> [UInt8]) { self.body = body }
    public func receive() async throws -> [UInt8] { try await body() }
}

/// One decoded DataX message: its header and its application payload. On a close, [closedService] is the channel's service.
public struct DataXMessage: Equatable {
    public let info: MessageInfo
    public let payload: [UInt8]
    public let closedService: Int
    public init(info: MessageInfo, payload: [UInt8], closedService: Int = 0) {
        self.info = info; self.payload = payload; self.closedService = closedService
    }
}

extension MessageInfo {
    func with(messageType: Int) -> MessageInfo {
        MessageInfo(flags: flags, length: length, channelId: channelId, serviceId: serviceId,
                    messageType: messageType, errorId: errorId, headerLen: headerLen)
    }
}

/// The channel mux riding on one [SecureLink], whose frames may come from another link's transport after a switch.
/// Ported from core/session/DataXConnection.kt.
public final class DataXConnection: @unchecked Sendable {
    public static let originatorBit = 0x8000
    public static func hasOriginatorBit(_ channelId: Int) -> Bool { (channelId & originatorBit) != 0 }
    /// The ack channel for a peer-opened channel: the originator bit cleared.
    public static func mirror(_ channelId: Int) -> Int { channelId & (originatorBit - 1) }
    /// The reply channel for a message: the originator bit flipped.
    public static func own(_ channelId: Int) -> Int { channelId ^ originatorBit }

    /// Debug builds: each decrypted frame and the messages walked out of it.
    public static var trace: ((String) -> Void)?
    /// Optional local observer of decoded messages. It must return without waiting on the link.
    public static var observer: ((DataXObservation) -> Void)?
    static let tracePayload = 512
    // What [trace] logs of what Visor sends: svc28.
    static let tracedSends: Set<Int> = [28]

    private let link: SecureLink
    private let registry: ChannelRegistry
    private let lock = NSLock()

    private var _rx: FrameSource
    private var rx: FrameSource {
        get { lock.lock(); defer { lock.unlock() }; return _rx }
        set { lock.lock(); _rx = newValue; lock.unlock() }
    }
    private let writeLock = AsyncLock()

    private var _heardAt = monotonicNanos()
    /// When the reader last got a frame, in monotonic nanoseconds.
    public var heardAt: UInt64 { lock.lock(); defer { lock.unlock() }; return _heardAt }

    private final class RxMove {
        let next: FrameSource
        let trigger: (DataXMessage) -> Bool
        let done: Deferred<FrameSource>
        init(_ next: FrameSource, _ trigger: @escaping (DataXMessage) -> Bool, _ done: Deferred<FrameSource>) {
            self.next = next; self.trigger = trigger; self.done = done
        }
    }
    private var rxMove: RxMove?

    private var inbox: [DataXMessage] = []
    private let fromReader = AsyncChannel<DataXMessage>()
    private var reader: Task<Void, Never>?
    private let gone = Deferred<Void>()

    private var rxLastType: [Int: Int] = [:]
    private var txLastType: [Int: Int] = [:]
    private let observedServices = DataXServiceTracker()
    private var carry: [UInt8] = []
    private var serviceChannels: [Int: Int] = [:]

    public init(link: SecureLink, registry: ChannelRegistry, frames: FrameSource? = nil) {
        self.link = link
        self.registry = registry
        self._rx = frames ?? ClosureFrameSource { [unowned link] in try await link.nextSdu() }
    }

    /// True once [startReader] has run.
    public var hasReader: Bool { lock.lock(); defer { lock.unlock() }; return reader != nil }

    /// Start the one task that reads the link into this connection, and return it.
    @discardableResult
    public func startReader() throws -> Task<Void, Never> {
        lock.lock()
        if reader != nil { lock.unlock(); throw SessionError.illegalState("this connection already has a reader") }
        let task = Task { [self] in
            do {
                while true {
                    try Task.checkCancellation()
                    guard let plaintext = try link.open(try await rx.receive()) else { continue }
                    lock.lock(); _heardAt = monotonicNanos(); lock.unlock()
                    for message in try decode(plaintext) {
                        fromReader.send(message)
                        lock.lock()
                        let move = rxMove
                        lock.unlock()
                        if let move, move.trigger(message), move.done.complete(rx) {
                            lock.lock(); rxMove = nil; _rx = move.next; lock.unlock()
                        }
                    }
                }
            } catch is CancellationError {
                fromReader.close()
            } catch {
                fromReader.close(error)
            }
            gone.complete(())
        }
        reader = task
        lock.unlock()
        return task
    }

    /// Returns once the link under this connection has gone. Sends fail from then on.
    public func awaitGone() async throws { try await gone.await() }

    /// Allocate a local channel id for [serviceId] and bind it in the registry.
    public func openChannel(_ serviceId: Int) -> Int {
        let channelId = registry.nextLocalChannel()
        registry.bindLocal(channelId, serviceId)
        return channelId
    }

    public func localService(_ channelId: Int) -> Int { registry.localService(channelId) }

    /// Send one DataX message on [channelId]. One with the originator bit must be open here, for [serviceId] if given.
    public func send(_ channelId: Int, _ payload: [UInt8], messageType: Int? = nil, serviceId: Int? = nil) async throws {
        let opened = Self.hasOriginatorBit(channelId)
        let bound = opened ? registry.localService(channelId) : 0
        if opened && (bound == 0 || (serviceId != nil && serviceId != bound)) {
            let why = String(format: "refused a send on channel 0x%04x: tag %@, open for %d", channelId,
                             serviceId.map(String.init) ?? "none", bound)
            Self.trace?("TX \(identity) \(why)")
            throw SessionError.channelRefused(why)
        }
        let header = Header.build(channelId: channelId, dataLen: payload.count, serviceId: serviceId, messageType: messageType)
        try await write(header + payload)
        let service = outgoingService(channelId, opened, bound, serviceId)
        observe(DataXObservation(direction: .tx, serviceId: service, messageType: sentType(channelId, messageType),
                                 channelId: channelId, payload: payload))
        if let t = Self.trace, Self.tracedSends.contains(service) {
            t(sentLine(channelId, service, messageType, serviceId, payload))
        }
    }

    private var identity: String { String(format: "%08x", UInt32(truncatingIfNeeded: ObjectIdentifier(self).hashValue)) }

    private func sentLine(_ channelId: Int, _ service: Int, _ messageType: Int?, _ tag: Int?, _ payload: [UInt8]) -> String {
        var s = String(format: "TX %@ ch=0x%04x svc=%d tag=%@ mt=%@ payload=%d", identity, channelId, service,
                       tag.map(String.init) ?? "-", messageType.map { String(format: "0x%04x", $0) } ?? "-", payload.count)
        if payload.count <= Self.tracePayload { s += " data=" + Thrift.hex(payload) }
        return s
    }

    private func outgoingService(_ channelId: Int, _ opened: Bool, _ bound: Int, _ tag: Int?) -> Int {
        if let tag { return tag }
        return opened ? bound : registry.serviceForInbound(channelId | Self.originatorBit)
    }

    private func sentType(_ channelId: Int, _ type: Int?) -> Int {
        lock.lock(); defer { lock.unlock() }
        if let type { txLastType[channelId] = type; return type }
        return txLastType[channelId] ?? 0
    }

    private func write(_ plaintext: [UInt8]) async throws {
        try await writeLock.withLock { try await writeNow(plaintext) }
    }

    private func writeNow(_ plaintext: [UInt8]) async throws {
        if gone.isCompleted { throw SessionError.illegalState("the link under this connection has gone") }
        try await link.send(plaintext)
    }

    /// Send [payload] for [serviceId] on a channel of its own, then send nothing until a message passes [answer]: from
    /// then on frames come from [next], and [move] runs before the next send. False, with nothing moved, when no answer
    /// comes in [waitMillis].
    public func switchLinks(serviceId: Int, messageType: Int, payload: [UInt8], next: FrameSource,
                            answer: @escaping (DataXMessage) -> Bool, waitMillis: Int64,
                            move: () -> Void) async throws -> Bool {
        try await writeLock.withLock {
            let done = Deferred<FrameSource>()
            lock.lock(); rxMove = RxMove(next, answer, done); lock.unlock()
            let channelId = openChannel(serviceId)
            let header = Header.build(channelId: channelId, dataLen: payload.count, serviceId: serviceId, messageType: messageType)
            try await writeNow(header + payload)
            observe(DataXObservation(direction: .tx, serviceId: serviceId, messageType: messageType, channelId: channelId, payload: payload))
            let answered = try await withTimeoutOrNil(waitMillis) { try await done.await() }
            if answered == nil && done.completeExceptionally(CancellationError()) {
                lock.lock(); rxMove = nil; lock.unlock()
                return false
            }
            move()
            return true
        }
    }

    /// Send on this connection's one channel for [serviceId], opening it the first time and again after the glasses close it.
    public func sendOnService(_ serviceId: Int, _ messageType: Int, _ payload: [UInt8]) async throws {
        lock.lock()
        let known = serviceChannels[serviceId]
        lock.unlock()
        if let known, registry.localService(known) == serviceId {
            try await send(known, payload, messageType: messageType)
            return
        }
        let channel = openChannel(serviceId)
        lock.lock(); serviceChannels[serviceId] = channel; lock.unlock()
        try await send(channel, payload, messageType: messageType, serviceId: serviceId)
    }

    /// Forgets [channelId] as its service's channel, so the next [sendOnService] opens a new one.
    public func forgetServiceChannel(_ channelId: Int) {
        let id = channelId & (Self.originatorBit - 1)
        lock.lock()
        serviceChannels = serviceChannels.filter { ($0.value & (Self.originatorBit - 1)) != id }
        lock.unlock()
    }

    /// Send a bare DataX status frame: an error id tag, zero payload, on [channelId].
    public func sendStatus(_ channelId: Int, _ errorId: Int) async throws {
        try await write(Header.build(channelId: channelId, dataLen: 0, errorId: errorId))
    }

    /// The next DataX message, decrypting more link frames as needed.
    public func receive() async throws -> DataXMessage { deliver(try await nextMessage()) }

    private func popInbox() -> DataXMessage? {
        lock.lock(); defer { lock.unlock() }
        return inbox.isEmpty ? nil : inbox.removeFirst()
    }

    private func nextMessage() async throws -> DataXMessage {
        if let m = popInbox() { return m }
        if hasReader { return try await fromReader.receive() }
        while true {
            if let m = popInbox() { return m }
            if let p = try link.open(try await rx.receive()) {
                let ms = try decode(p)
                lock.lock(); inbox.append(contentsOf: ms); lock.unlock()
            }
        }
    }

    private func deliver(_ message: DataXMessage) -> DataXMessage {
        // A close pushed back keeps the service its first delivery found.
        if !message.info.flags.isClosed || message.closedService != 0 { return message }
        return DataXMessage(info: message.info, payload: message.payload, closedService: registry.closeInbound(message.info.channelId))
    }

    /// Return messages to the front of the inbox, in their original order.
    public func pushback(_ messages: [DataXMessage]) {
        lock.lock(); inbox.insert(contentsOf: messages, at: 0); lock.unlock()
    }

    /// Read whatever is already decoded, without waiting on the peer at all.
    public func poll() -> DataXMessage? {
        if let m = popInbox() { return deliver(m) }
        return fromReader.tryReceive().map(deliver)
    }

    private func decode(_ plaintext: [UInt8]) throws -> [DataXMessage] {
        let messages = try splitMessages(plaintext).map { DataXMessage(info: applyTypeCache($0.info), payload: $0.payload) }
        for m in messages {
            let service = observedServices.resolve(m.info, registeredService: registry.serviceForInbound(m.info.channelId))
            observe(DataXObservation(direction: .rx, serviceId: service, messageType: m.info.messageType,
                                     channelId: m.info.channelId, payload: m.payload))
        }
        if let t = Self.trace { t(traceLines(plaintext, messages)) }
        return messages
    }

    private func observe(_ message: DataXObservation) {
        // A debug observer must never tear down the link (Swift observers cannot throw).
        Self.observer?(message)
    }

    private func traceLines(_ plaintext: [UInt8], _ messages: [DataXMessage]) -> String {
        var s = String(format: "FRAME %@ %d pad=%d head=%@ tail=%@", identity, plaintext.count,
                       plaintext.count - AirShieldCipher.stripPad(plaintext).count,
                       Thrift.hex(Array(plaintext.prefix(16))), Thrift.hex(Array(plaintext.suffix(8))))
        for m in messages {
            s += String(format: "\n   msg ch=0x%04x svc=%d mt=0x%04x len=%d hdr=%d payload=%d", m.info.channelId,
                        m.info.serviceId, m.info.messageType, m.info.length, m.info.headerLen, m.payload.count)
            if m.payload.count <= Self.tracePayload { s += " data=" + Thrift.hex(m.payload) }
        }
        lock.lock(); let c = carry.count; lock.unlock()
        if c > 0 { s += "\n   CARRY \(c)" }
        return s
    }

    /// Update or apply the per-channel messageType cache.
    private func applyTypeCache(_ info: MessageInfo) -> MessageInfo {
        lock.lock(); defer { lock.unlock() }
        let channel = info.channelId
        // A type tag names the new type, 0 included; only a frame without one takes the last.
        if info.flags.setType || info.messageType != 0 {
            rxLastType[channel] = info.messageType
            return info
        }
        if !info.flags.hasError, let cached = rxLastType[channel] { return info.with(messageType: cached) }
        return info
    }

    /// Pad off first, then messages of `4 + length`, which may run across frames. A malformed header throws and
    /// leaves the carried bytes as they were, as the Kotlin does.
    private func splitMessages(_ plaintext: [UInt8]) throws -> [DataXMessage] {
        lock.lock()
        let stream = carry + AirShieldCipher.stripPad(plaintext)
        lock.unlock()
        var messages: [DataXMessage] = []
        var pos = 0
        while stream.count - pos >= 4 {
            let wireTotal = try Header.parse(Array(stream[pos..<(pos + 4)])).wireTotal
            if stream.count - pos < wireTotal { break }
            let whole = Array(stream[pos..<(pos + wireTotal)])
            let info = try Header.parse(whole)
            messages.append(DataXMessage(info: info, payload: Array(whole[info.headerLen..<wireTotal])))
            pos += wireTotal
        }
        lock.lock(); carry = Array(stream[pos...]); lock.unlock()
        return messages
    }
}
