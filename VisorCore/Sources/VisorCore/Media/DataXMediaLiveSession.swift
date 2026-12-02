import Foundation

/// Access to an isolated network on which the glasses are already the access point.
/// The returned host factory must dial through that network, not the system default route.
@MainActor public protocol MediaSoftAPNetwork: AnyObject {
    var hosts: any SessionHostFactory { get }
    func join(_ credentials: MediaWifi.Credentials, timeout: Int64) async throws
    func leave() async
}

/// Wires the portable controller to the existing DataX connection and host factory.
@MainActor public final class VisorMediaLivePlatform: MediaLivePlatform {
    public let bluetooth: any MediaLiveSession
    private let connection: GlassesConnection
    private let store: any IdentityStore
    private let hosts: any SessionHostFactory
    private let group: () -> MediaWifiGroup
    private let softAP: (any MediaSoftAPNetwork)?
    private let radioOn: () -> Bool
    private let directAllowed: () -> Bool

    public init(connection: GlassesConnection, receiver: MediaStreamReceiver, store: any IdentityStore,
                hosts: any SessionHostFactory, softAP: (any MediaSoftAPNetwork)? = nil,
                wifiOn: @escaping () -> Bool, wifiDirectAllowed: @escaping () -> Bool,
                makeGroup: @escaping () -> MediaWifiGroup) {
        self.connection = connection
        self.store = store
        self.hosts = hosts
        self.softAP = softAP
        radioOn = wifiOn
        directAllowed = wifiDirectAllowed
        group = makeGroup
        bluetooth = DataXMediaLiveSession(connection: connection, receiver: receiver)
    }

    public var bluetoothReady: Bool { connection.state.link == .ready }
    public var inCase: Bool {
        guard let device = connection.state.device else { return false }
        return device.battery?.charging == true && device.hinge != "OPEN"
    }
    public var wifiOn: Bool { radioOn() }
    public var wifiDirectAllowed: Bool { directAllowed() }
    public var countryCode: String {
        guard let code = Locale.current.region?.identifier, code.utf16.count == 2 else { return "US" }
        return code
    }

    public func makeGroup() -> MediaWifiGroup { group() }

    public func joinSoftAP(_ credentials: MediaWifi.Credentials, timeout: Int64) async throws {
        guard let softAP else { throw MediaLiveProblem.joinFailed }
        try await softAP.join(credentials, timeout: timeout)
    }
    public func leaveSoftAP() async { await softAP?.leave() }

    public func prepareWifi() throws -> MediaLiveDial {
        guard let serial = connection.state.target?.serial else { throw MediaLiveProblem.notConnected }
        guard let bundle = try store.load(serial) else { throw MediaLiveProblem.noKey }
        return { [self] address, port, viaSoftAP, events in
            guard connection.state.target?.serial == serial else { throw MediaLiveProblem.notConnected }
            let factory = viaSoftAP ? softAP?.hosts : hosts
            guard let factory else { throw MediaLiveProblem.sessionFailed }
            let host = factory.create(.init(link: .wifi(host: address, port: port), serial: serial), bundle)
            return DataXMediaLiveSession(host: host, events: events)
        }
    }

    public func pauseBluetooth(_ reason: String) async { await connection.pause(reason) }
    public func resumeBluetooth() { connection.resume() }
}

/// Submits commands to DataX in queue order, and attaches reply listeners before submitting.
@MainActor final class DataXMediaLiveSession: MediaLiveSession {
    typealias Submit = (@escaping (DataXConnection) async throws -> Void) -> Void
    private let submit: Submit
    private weak var connection: GlassesConnection?
    private let host: (any SessionHost)?
    private let packets = Broadcast<MediaLivePacket>(buffer: 256)
    private let links = Broadcast<LinkState>()
    private var listeners: [() -> Void] = []
    private var eventPump: Task<Void, Never>?
    private var eventFeed: AsyncStream<SessionEvent>.Continuation?
    private var link: LinkState = .disconnected
    private let refusals = RefusalCount()

    init(connection: GlassesConnection, receiver: MediaStreamReceiver) {
        self.connection = connection
        submit = connection.submit
        host = nil
        let packets = self.packets
        let listener = connection.serviceData.observe {
            packets.emit(.init($0.serviceId, $0.messageType, $0.payload))
        }
        listeners.append { connection.serviceData.unobserve(listener) }
        let controls = receiver.controlEvents
        let controlListener = controls.observe {
            packets.emit(.init(SVC_MEDIA_STREAMING_CONTROL, $0.info.messageType, $0.payload))
        }
        listeners.append { controls.unobserve(controlListener) }
        let refusals = self.refusals
        let errorListener = connection.errors.observe { error in
            if error.errorId == DATAX_SERVICE_NOT_FOUND { refusals.add(error.serviceId) }
        }
        listeners.append { connection.errors.unobserve(errorListener) }
    }

    init(host: any SessionHost, events: @escaping (SessionEvent) -> Void) {
        self.host = host
        submit = host.submit
        let (stream, feed) = AsyncStream<SessionEvent>.makeStream()
        eventFeed = feed
        eventPump = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                self.handle(event)
                events(event)
            }
        }
        host.start { event in
            if case let .serviceData(service, type, _) = event, Self.isMediaChunk(service: service, type: type) {
                return
            }
            feed.yield(event)
        }
    }

    deinit {
        eventFeed?.finish()
        eventPump?.cancel()
        for listener in listeners { listener() }
    }

    private func handle(_ event: SessionEvent) {
        switch event {
        case let .linkStateChanged(state, _):
            link = state
            links.emit(state)
        case let .serviceData(service, type, payload):
            packets.emit(.init(service, type, payload))
        case let .dataXError(service, _, errorId) where errorId == DATAX_SERVICE_NOT_FOUND:
            refusals.add(service)
        default: break
        }
    }

    nonisolated private static func isMediaChunk(service: Int, type: Int) -> Bool {
        guard service == SVC_MEDIA_STREAMING_CONTROL else { return false }
        switch MediaStreamProto.MessageType(rawValue: type) {
        case .videoCastBuffer, .videoCastBufferEnd, .audioCastBuffer, .audioCastBufferEnd,
             .photoCastBuffer, .photoCastBufferEnd, .metadataCastBuffer: return true
        default: return false
        }
    }

    func send(_ packet: MediaLivePacket) async throws {
        try Task.checkCancellation()
        submit { try await $0.sendOnService(packet.service, packet.type, packet.payload) }
    }

    func request(_ packet: MediaLivePacket, replyType: Int, nonce: Int64?, timeout: Int64) async throws -> [UInt8]? {
        let stream = packets.stream()
        try await send(packet)
        let received = try await withTimeoutOrNil(timeout) { () async throws -> [UInt8]? in
            for await message in stream {
                guard message.service == packet.service, message.type == replyType else { continue }
                if let nonce, (try? Wire.parse(message.payload).varint(1)) != nonce { continue }
                return message.payload
            }
            return nil
        }
        return received ?? nil
    }

    func notServed(_ service: Int) -> Int { refusals.count(service) }

    func subscribe() async throws {
        try Task.checkCancellation()
        submit { _ = try await subscribeOn($0, nil, SystemRandom()) }
    }

    func waitUntilReady(timeout: Int64) async -> Bool {
        if let connection {
            let updates = connection.stateUpdates.stream()
            if connection.state.link == .ready { return true }
            return (try? await withTimeoutOrNil(timeout) {
                for await state in updates where state.link == .ready { return true }
                return false
            }) == true
        }
        let updates = links.stream()
        if link == .ready { return true }
        return (try? await withTimeoutOrNil(timeout) {
            for await state in updates where state == .ready { return true }
            return false
        }) == true
    }

    func stop() async {
        eventFeed?.finish()
        eventPump?.cancel()
        if let host { await withCheckedContinuation { resume in host.stop { resume.resume() } } }
    }
}

/// 0xC001 answers per service. The connection reports them from its own thread.
private final class RefusalCount: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int: Int] = [:]
    func add(_ service: Int) { lock.lock(); counts[service, default: 0] += 1; lock.unlock() }
    func count(_ service: Int) -> Int { lock.lock(); defer { lock.unlock() }; return counts[service] ?? 0 }
}
