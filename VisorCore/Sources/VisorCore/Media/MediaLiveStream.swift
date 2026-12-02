import Foundation

public struct MediaLivePacket: Equatable {
    public let service: Int, type: Int, payload: [UInt8]
    public init(_ service: Int, _ type: Int, _ payload: [UInt8] = []) {
        self.service = service
        self.type = type
        self.payload = payload
    }
}

/// An adapter must install its reply filter before sending the request. A nonce filter matches field one.
@MainActor public protocol MediaLiveSession: AnyObject {
    func send(_ packet: MediaLivePacket) async throws
    func request(_ packet: MediaLivePacket, replyType: Int, nonce: Int64?, timeout: Int64) async throws -> [UInt8]?
    func subscribe() async throws
    func waitUntilReady(timeout: Int64) async -> Bool
    func stop() async
    /// How many times the glasses have answered [service] with status 0xC001 (service not found) on this session.
    func notServed(_ service: Int) -> Int
}

public extension MediaLiveSession {
    func notServed(_ service: Int) -> Int { 0 }
}

/// The DataX status the glasses send for a message to a service they do not run (GlassesSession.kt SERVICE_NOT_FOUND).
public let DATAX_SERVICE_NOT_FOUND = 0xC001

public typealias MediaLiveDial = @MainActor (String, Int, Bool, @escaping (SessionEvent) -> Void) throws -> any MediaLiveSession

@MainActor public protocol MediaLivePlatform: AnyObject {
    var bluetooth: any MediaLiveSession { get }
    var bluetoothReady: Bool { get }
    var inCase: Bool { get }
    var wifiOn: Bool { get }
    var wifiDirectAllowed: Bool { get }
    var countryCode: String { get }
    func makeGroup() -> MediaWifiGroup
    func joinSoftAP(_ credentials: MediaWifi.Credentials, timeout: Int64) async throws
    func leaveSoftAP() async
    /// Captures the target and identity before the Wi-Fi join. The dial starts the session before Bluetooth pauses.
    func prepareWifi() throws -> MediaLiveDial
    func pauseBluetooth(_ reason: String) async
    func resumeBluetooth()
}

public struct MediaLiveOptions: Equatable {
    public enum Mode: Equatable { case camera, liveAI }
    public enum Route: Equatable { case bluetooth, phoneGroup(MediaWifi.Band), glassesHotspot }

    public var mode: Mode
    public var route: Route
    public var quality: MediaStreamQuality.Quality
    public var bitrate: Int
    public var frameRate: Int
    public var autoQuality: Bool
    public init(mode: Mode = .camera, route: Route = .phoneGroup(.ghz2),
                quality: MediaStreamQuality.Quality = .fullHD, bitrate: Int = 4_000_000,
                frameRate: Int = 30, autoQuality: Bool = true) {
        self.mode = mode
        self.route = route
        self.quality = quality
        self.bitrate = bitrate
        self.frameRate = frameRate
        self.autoQuality = autoQuality
    }

    public static let liveAI = MediaLiveOptions(mode: .liveAI, route: .bluetooth, quality: .low,
                                               bitrate: 250_000, frameRate: 2, autoQuality: false)
}

public struct MediaLiveHealth: Equatable {
    public var thermal: String?
    public var battery: Int?
}

@MainActor public final class MediaLiveStream {
    public let receiver: MediaStreamReceiver
    public let notes = Broadcast<String>()
    public let statuses = Broadcast<MediaLiveStatus>()
    public let stopped = Broadcast<Int64>()
    public private(set) var status = MediaLiveStatus() {
        didSet { if oldValue != status { statuses.emit(status) } }
    }
    public private(set) var wifiLost = false
    public private(set) var running = false
    public private(set) var generation = 0
    public private(set) var health = MediaLiveHealth()
    public private(set) var requested: MediaStreamQuality.Rung?
    public var suggestGlassesHost: Bool { monitor.suggestGlassesHost }
    public var since: Int64 { monitor.since }
    public var usingWifi: Bool { wifi != nil || group != nil || hosted || lent }
    public var forLiveAI: Bool { running && options?.mode == .liveAI }

    private let platform: any MediaLivePlatform
    private let now: () -> Int64
    private let delay: (Int64) async throws -> Void
    private let uuid: () -> UUID
    private let holdSize: () -> Bool
    private let onStreamBegun: () -> Void
    private let onStreamEnded: () -> Void
    private var monitor = MediaLiveWatchdog()
    private var pilot = MediaStreamQuality()
    private var options: MediaLiveOptions?
    private var startup: Task<Void, Never>?
    private var watch: Task<Void, Never>?
    private var keepalive: Task<Void, Never>?
    private var teardown: Task<Void, Never>?
    private var handoff: Task<Void, Never>?
    private var cameraAdjustment: Task<Void, Never>?
    private var group: MediaWifiGroup?
    private var wifi: (any MediaLiveSession)?
    private var hosted = false
    private var usedSoftAP = false
    private var lent = false
    private var wanted = false
    private var nonce: Int32 = 1
    private var supported: Int?
    private var keyframeAt: Int64 = 0
    private var lastVideo: MediaStreamQuality.Rung?
    private var lastKeepaliveReply: Int64 = 0
    private var restarting = false
    private var wifiGeneration = 0
    private var controlListener: UInt64?
    private var refusedAtStart = 0

    public init(platform: any MediaLivePlatform, receiver: MediaStreamReceiver, now: @escaping () -> Int64,
                delay: @escaping (Int64) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0) * 1_000_000) },
                uuid: @escaping () -> UUID = UUID.init, holdSize: @escaping () -> Bool = { false },
                onStreamBegun: @escaping () -> Void = {}, onStreamEnded: @escaping () -> Void = {}) {
        self.platform = platform
        self.receiver = receiver
        self.now = now
        self.delay = delay
        self.uuid = uuid
        self.holdSize = holdSize
        self.onStreamBegun = onStreamBegun
        self.onStreamEnded = onStreamEnded
        controlListener = receiver.controlEvents.observe { [weak self] message in
            Task { @MainActor in
                try? self?.handleControl(.init(SVC_MEDIA_STREAMING_CONTROL, message.info.messageType, message.payload))
            }
        }
    }

    deinit {
        if let controlListener { receiver.controlEvents.unobserve(controlListener) }
    }

    public func start(_ options: MediaLiveOptions) {
        guard startup == nil, teardown == nil, !wanted else { return }
        if lent {
            fail(.wifiBusy)
            return
        }
        self.options = options
        monitor = MediaLiveWatchdog()
        pilot.reset(now: now())
        requested = options.autoQuality ? pilot.rung : .init(quality: options.quality, bitrate: options.bitrate,
                                                             frameRate: options.frameRate)
        health = MediaLiveHealth()
        supported = nil
        status = MediaLiveStatus(.wifi)
        wanted = true
        onStreamBegun()
        watch = Task { [weak self] in await self?.watchFrames() }
        launch(options)
    }

    private func launch(_ options: MediaLiveOptions) {
        startup = Task { [weak self] in
            guard let self else { return }
            defer { self.startup = nil }
            do {
                try await self.run(options)
            } catch is CancellationError {
                return
            } catch {
                if self.status.phase != .restarting {
                    self.fail(error as? MediaLiveProblem ?? .sessionFailed)
                }
                await self.tearDownWifi()
                self.running = false
            }
        }
    }

    private func run(_ options: MediaLiveOptions) async throws {
        monitor.startedAt = now()
        guard platform.bluetoothReady else { throw MediaLiveProblem.notConnected }
        guard !platform.inCase else { throw MediaLiveProblem.inCase }
        running = true
        generation += 1
        wifiLost = false
        await receiver.reset()
        try await connect(options.route, live: true)
        try Task.checkCancellation()
        if let wifi { try await wifi.subscribe() }
        if status.phase != .restarting { status = MediaLiveStatus(.camera) }
        try await startCamera(options)
    }

    private func connect(_ route: MediaLiveOptions.Route, live: Bool) async throws {
        if route == .bluetooth { return }
        guard platform.wifiOn else { throw MediaLiveProblem.wifiOff }
        if case .phoneGroup = route, !platform.wifiDirectAllowed { throw MediaLiveProblem.wifiDirectDenied }
        let dial = try platform.prepareWifi()
        let endpoint: (String, Int)
        switch route {
        case .bluetooth: return
        case let .phoneGroup(band): endpoint = try await groupEndpoint(band)
        case .glassesHotspot: endpoint = try await hotspotEndpoint()
        }
        try Task.checkCancellation()
        if live, status.phase != .restarting { status = MediaLiveStatus(.glasses) }
        notes.emit("Opening the Wi-Fi link to the glasses at \(endpoint.0):\(endpoint.1)")
        wifiGeneration += 1
        let generation = wifiGeneration
        let session = try dial(endpoint.0, endpoint.1, hosted) { [weak self] event in
            guard let self, self.wifiGeneration == generation else { return }
            self.handleWifiEvent(event)
        }
        wifi = session
        let role = live ? "the live view runs" : "a transfer runs"
        await platform.pauseBluetooth("Paused while \(role) over Wi-Fi")
        let dialled = now()
        guard await session.waitUntilReady(timeout: 25_000) else {
            notes.emit("The Wi-Fi link to \(endpoint.0):\(endpoint.1) was not ready after 25 s")
            throw MediaLiveProblem.sessionFailed
        }
        notes.emit("Wi-Fi link ready after \(now() - dialled) ms")
        try Task.checkCancellation()
        keepalive = Task { [weak self] in await self?.keepAlive(session) }
    }

    private func groupEndpoint(_ band: MediaWifi.Band) async throws -> (String, Int) {
        let network = platform.makeGroup()
        group = network
        do {
            _ = try await network.create(band: band)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            notes.emit("Wi-Fi Direct could not start: \(error)")
            throw MediaLiveProblem.joinFailed
        }
        for attempt in 0..<8 {
            if attempt > 0 { try await delay(4_000) }
            let packet = try MediaWifi.joinPacket(network.credentials, bandwidth: .mhz20, id: uuid())
            guard let bytes = try await platform.bluetooth.request(
                .init(MediaWifi.service, MediaWifi.joinAccessPoint, packet), replyType: MediaWifi.joinResult,
                nonce: nil, timeout: 45_000) else { break }
            let result = try MediaWifi.decodeJoin(bytes)
            notes.emit("Join reply: \(result.statusName), address \(result.address ?? "none"), port \(result.port)")
            if result.ok, let address = result.address { return (address, result.port) }
            notes.emit("The glasses could not join Wi-Fi Direct (\(result.statusName))")
        }
        throw MediaLiveProblem.joinFailed
    }

    private func hotspotEndpoint() async throws -> (String, Int) {
        let credentials = MediaWifi.Credentials(ssid: "Visor-" + uuid().uuidString.prefix(4).lowercased(),
                                                passphrase: MediaWifi.randomPassword())
        let packet = try MediaWifi.softAPPacket(credentials, country: platform.countryCode, id: uuid())
        guard let bytes = try await platform.bluetooth.request(
            .init(MediaWifi.service, MediaWifi.createSoftAP, packet), replyType: MediaWifi.softAPInfo,
            nonce: nil, timeout: 30_000) else { throw MediaLiveProblem.joinFailed }
        let info = try MediaWifi.decodeSoftAP(bytes, fallback: credentials)
        guard info.ok, let address = info.address else { throw MediaLiveProblem.joinFailed }
        hosted = true
        usedSoftAP = true
        try await platform.joinSoftAP(info.credentials, timeout: 60_000)
        return (address, info.port)
    }

    private var cameraSession: any MediaLiveSession { wifi ?? platform.bluetooth }

    private func startCamera(_ options: MediaLiveOptions) async throws {
        notes.emit("Starting the camera app on the glasses")
        let ai = options.mode == .liveAI
        // A 0xC001 for svc51350 after this point, with no answer, means the glasses do not serve the stream here.
        refusedAtStart = cameraSession.notServed(SVC_MEDIA_STREAMING_CONTROL)
        let app = try SnApp.app(ai ? 28 : 3)
        _ = try await cameraSession.request(.init(SVC_STATUS, SnApp.MT_START_APP, app),
                                            replyType: SnApp.MT_START_APP_RESPONSE, nonce: nil, timeout: 7_000)
        let settings = try MediaStreamProto.sessionSettings(app: ai ? 4 : 3, doffTimerSec: 30,
                                                            inactivityTimerSec: 600, bypassDonCheck: true, allowOcr: ai)
        try await cameraSession.send(.init(SVC_MEDIA_STREAMING_CONTROL, MediaStreamProto.MessageType.sessionSettings.rawValue, settings))
        if var rung = requested {
            var code = try await configure(rung, ai: ai)
            while options.autoQuality, let refusal = code, refusal != 0, let next = pilot.refused(now: now()) {
                rung = next
                requested = next
                code = try await configure(rung, ai: ai)
            }
        }
        _ = try await ask(.configureAudioStreamRequest, reply: .configureAudioStreamResponse) {
            try MediaStreamProto.configureAudio(nonce: $0, enabled: !ai)
        }
        let answer = try await sendControl(.start)
        notes.emit("Stream start answered: \(answer.map(String.init) ?? "no reply")")
        monitor.commandedAt = now()
    }

    private func configure(_ rung: MediaStreamQuality.Rung, ai: Bool) async throws -> Int64? {
        lastVideo = rung
        let size = ai ? (432, 576) : rung.quality.streamSize
        return try await ask(.configureVideoStreamRequest, reply: .configureVideoStreamResponse) {
            try MediaStreamProto.configureVideo(nonce: $0, width: Int32(size.0), height: Int32(size.1),
                                                bitrate: Int32(clamping: rung.bitrate), frameRate: Int32(clamping: rung.frameRate),
                                                iFrameInterval: ai ? 0 : 1)
        }
    }

    private func sendControl(_ action: MediaStreamProto.Action) async throws -> Int64? {
        try await ask(.controlStreamRequest, reply: .controlStreamResponse) {
            try MediaStreamProto.controlStream(nonce: $0, action: Int32(action.rawValue))
        }
    }

    private func ask(_ type: MediaStreamProto.MessageType, reply: MediaStreamProto.MessageType,
                     body: (Int32) throws -> [UInt8]) async throws -> Int64? {
        try Task.checkCancellation()
        let n = nonce
        nonce &+= 1
        let packet = try MediaLivePacket(SVC_MEDIA_STREAMING_CONTROL, type.rawValue, body(n))
        let bytes = try await cameraSession.request(packet, replyType: reply.rawValue, nonce: Int64(n), timeout: 5_000)
        try Task.checkCancellation()
        // No answer and a "service not found": on Bluetooth the glasses serve svc51350 only inside a Live AI session
        // they started themselves (ev289 mode 2); a cold start gets 0xC001 for every message and never a frame.
        if bytes == nil, cameraSession.notServed(SVC_MEDIA_STREAMING_CONTROL) > refusedAtStart {
            throw MediaLiveProblem.notServed
        }
        return try bytes.map { try MediaStreamProto.parseAnswer($0).code }
    }

    public func handleControl(_ packet: MediaLivePacket) throws {
        switch MediaStreamProto.MessageType(rawValue: packet.type) {
        case .controlStreamStopped: stopped.emit(try MediaStreamProto.parseStopped(packet.payload))
        case .systemHealthEvent:
            let event = try MediaStreamProto.parseHealth(packet.payload)
            if event.type == 2 { health.battery = Int(Int32(truncatingIfNeeded: event.level)) }
            if event.type == 3 { health.thermal = MediaStreamProto.thermalWords(event.status) }
        case .supportedConfigurationUpdateRequest:
            supported = Int(Int32(truncatingIfNeeded: try Wire.parse(packet.payload).varint(2)))
        default: break
        }
    }

    public func handleWifiEvent(_ event: SessionEvent) {
        guard wifi != nil else { return }
        if case let .linkStateChanged(state, reason) = event {
            notes.emit("Wi-Fi link \(state)" + (reason.isEmpty ? "" : ": \(reason)"))
        }
        switch event {
        case .linkStateChanged(.lost, _), .linkStateChanged(.disconnected, _): wifiLost = true
        case .serviceData(SVC_PEER_BUILD_INFO, MT_PEER_DEVICE_INFO, _): lastKeepaliveReply = now()
        case let .protocolError(detail): notes.emit("Wi-Fi: \(detail)")
        case let .connectFailed(failure): notes.emit("Wi-Fi connect failed: \(failure)")
        default: break
        }
    }

    private func keepAlive(_ session: any MediaLiveSession) async {
        lastKeepaliveReply = 0
        let started = now()
        var told = false
        while !Task.isCancelled, wifi === session {
            try? await session.send(.init(SVC_PEER_BUILD_INFO, MT_PEER_GET_INFO))
            guard (try? await delay(2_000)) != nil, !Task.isCancelled, wifi === session else { return }
            let stamp = now()
            if lastKeepaliveReply > 0, stamp - lastKeepaliveReply > 8_000 {
                wifiLost = true
            } else if lastKeepaliveReply == 0, stamp - started > 8_000, !told {
                notes.emit("svc100 does not answer over Wi-Fi; the keepalive only sends")
                told = true
            }
        }
    }

    private func watchFrames() async {
        while wanted, !Task.isCancelled {
            guard (try? await delay(1_000)) != nil, wanted, !Task.isCancelled else { return }
            let last = await receiver.lastFrameAt
            guard wanted, !Task.isCancelled else { return }
            let decision = monitor.tick(now: now(), lastFrame: last, active: startup != nil || restarting, wifiLost: wifiLost,
                                        phoneGroup: usesPhoneGroup, status: &status)
            switch decision {
            case .none:
                if status.phase == .running, startup == nil, options?.autoQuality == true { await steer() }
            case let .restart(attempt, reason):
                notes.emit("Restarting the stream (attempt \(attempt)): \(reason)")
                await restart()
            case let .stop(problem):
                stop()
                fail(problem)
                return
            }
        }
    }

    private var usesPhoneGroup: Bool {
        if case .phoneGroup = options?.route { return true }
        return false
    }

    private func steer() async {
        let stats = await receiver.stats
        guard wanted, !Task.isCancelled, cameraAdjustment == nil, startup == nil, !wifiLost else { return }
        guard let next = pilot.step(now: now(), fps: Int(stats.fps), delayMs: stats.delayMs, maxGapMs: stats.maxGapMs,
                                    thermal: health.thermal, supported: supported, holdSize: holdSize()) else { return }
        if requested?.quality != next.quality { generation += 1 }
        requested = next
        adjust(next)
    }

    public func requestKeyframe() {
        let stamp = now()
        guard running, cameraAdjustment == nil, stamp - keyframeAt >= 2_000, let rung = lastVideo else { return }
        if options?.route != .bluetooth, wifi == nil { return }
        keyframeAt = stamp
        adjust(rung)
    }

    private func adjust(_ rung: MediaStreamQuality.Rung) {
        cameraAdjustment = Task { [weak self] in
            guard let self else { return }
            defer { self.cameraAdjustment = nil }
            _ = try? await self.configure(rung, ai: self.options?.mode == .liveAI)
        }
    }

    public func useGlassesHost() async {
        guard var next = options, usesPhoneGroup, wanted, !restarting, handoff == nil else { return }
        next.route = .glassesHotspot
        options = next
        monitor.clearHostSuggestion()
        status = MediaLiveStatus(.restarting)
        handoff = Task { [weak self] in
            guard let self else { return }
            await self.restart()
            self.handoff = nil
        }
        await handoff?.value
    }

    private func restart() async {
        guard !restarting, let options else { return }
        restarting = true
        defer { restarting = false }
        await cancelCameraTasks()
        await tearDownWifi()
        if !platform.bluetoothReady {
            _ = await platform.bluetooth.waitUntilReady(timeout: 30_000)
        }
        guard wanted, !Task.isCancelled else { return }
        launch(options)
    }

    public func stop() {
        guard teardown == nil, wanted || running else { return }
        wanted = false
        let previousWatch = watch
        watch = nil
        previousWatch?.cancel()
        let previousHandoff = handoff
        previousHandoff?.cancel()
        status = MediaLiveStatus()
        onStreamEnded()
        teardown = Task { [weak self] in
            guard let self else { return }
            await previousWatch?.value
            await previousHandoff?.value
            await self.cancelCameraTasks()
            if self.wifi != nil || (self.options?.route == .bluetooth && self.platform.bluetoothReady) {
                await bounded(3_000) { [weak self] in _ = try? await self?.sendControl(.stop) }
            }
            await self.tearDownWifi()
            self.running = false
            self.teardown = nil
        }
    }

    public func waitForStop() async { await teardown?.value }
    func waitForStartup() async { await startup?.value }

    private func cancelCameraTasks() async {
        startup?.cancel()
        cameraAdjustment?.cancel()
        await startup?.value
        await cameraAdjustment?.value
    }

    private func tearDownWifi() async {
        keepalive?.cancel()
        keepalive = nil
        let session = wifi
        wifiGeneration += 1
        wifi = nil
        if let session {
            if !wifiLost {
                let type = hosted ? MediaWifi.destroySoftAP : MediaWifi.leaveAccessPoint
                await bounded(2_000) { try? await session.send(.init(MediaWifi.service, type)) }
                try? await delay(300)
            }
            await bounded(3_000) { await session.stop() }
        }
        await group?.remove()
        group = nil
        if usedSoftAP { await platform.leaveSoftAP() }
        if session != nil { platform.resumeBluetooth() }
        if hosted {
            let bluetooth = platform.bluetooth
            await bounded(2_000) { try? await bluetooth.send(.init(MediaWifi.service, MediaWifi.destroySoftAP)) }
        }
        hosted = false
        usedSoftAP = false
    }

    public func capturePhoto() async throws -> [UInt8]? {
        guard running, options?.route == .bluetooth || wifi != nil else { return nil }
        let photos = receiver.photos.stream()
        try await cameraSession.send(.init(SVC_MEDIA_STREAMING_CONTROL,
                                          MediaStreamProto.MessageType.userEventNotification.rawValue,
                                          MediaStreamProto.requestPhotoCapture()))
        let result = try await withTimeoutOrNil(8_000) { () async -> [UInt8]? in
            for await photo in photos { return photo }
            return nil
        }
        return result ?? nil
    }

    public func overWifi(band: MediaWifi.Band = .ghz2, _ work: (any MediaLiveSession) async throws -> Void) async throws {
        guard !wanted, startup == nil, teardown == nil, !usingWifi else { throw MediaLiveProblem.wifiBusy }
        lent = true
        wifiLost = false
        do {
            try await connect(.phoneGroup(band), live: false)
            guard let wifi else { throw MediaLiveProblem.sessionFailed }
            try await work(wifi)
        } catch {
            await tearDownWifi()
            lent = false
            throw error
        }
        await tearDownWifi()
        lent = false
    }

    private func fail(_ problem: MediaLiveProblem) {
        status = MediaLiveStatus(.failed, platform.inCase ? .inCase : problem)
        wanted = false
    }
}

private extension MediaStreamQuality.Quality {
    var streamSize: (Int, Int) {
        switch self {
        case .fullHD: return (1080, 1920)
        case .high: return (720, 1280)
        case .medium: return (504, 896)
        case .low: return (432, 768)
        case .veryLow: return (360, 640)
        }
    }
}

/// Waits for [body] at most [millis], then returns even if [body] ignores cancellation (a blocked socket send).
/// Teardown must always finish, or the stop button and the next start hang behind it.
@MainActor func bounded(_ millis: Int64, _ body: @escaping @MainActor () async -> Void) async {
    let once = OnceGate()
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        Task { @MainActor in
            await body()
            if once.open() { done.resume() }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, millis)) * 1_000_000)
            if once.open() { done.resume() }
        }
    }
}

final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func open() -> Bool { lock.withLock { if used { return false }; used = true; return true } }
}
