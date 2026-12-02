import Foundation

public struct MediaAACFormat: Equatable {
    public let sampleRate: Int
    public let channels: Int
    public let asc: [UInt8]
    private static let rates = [96000,88200,64000,48000,44100,32000,24000,22050,16000,12000,11025,8000,7350]

    public init?(asc: [UInt8]) {
        guard asc.count >= 2, (1...4).contains(asc[0] >> 3) else { return nil }
        let index = Int(((asc[0] & 7) << 1) | (asc[1] >> 7))
        guard index < Self.rates.count else { return nil }
        self.sampleRate = Self.rates[index]
        self.channels = max(1, Int((asc[1] >> 3) & 15))
        self.asc = asc
    }

    public init?(sampleRate: Int, channels: Int) {
        guard let index = Self.rates.firstIndex(of: sampleRate) else { return nil }
        self.init(asc: [UInt8(16 | index >> 1), UInt8(truncatingIfNeeded: ((index & 1) << 7) | channels << 3)])
    }
}

public struct MediaReceiveStats: Equatable {
    public fileprivate(set) var frames: Int32 = 0
    public fileprivate(set) var bytes: Int64 = 0
    public fileprivate(set) var bytesPerSecond: Int64 = 0
    public fileprivate(set) var fps: Int32 = 0
    public fileprivate(set) var delayMs: Int64 = 0
    public fileprivate(set) var maxGapMs: Int64 = 0
}

public enum MediaReceiveEvent: Equatable {
    case video(sequence: Int64, ptsUs: Int64, bytes: [UInt8], arrivedNs: Int64, codec: MediaVideoCodec)
    case audio(ptsUs: Int64, bytes: [UInt8])
    case photo([UInt8])
    case control(DataXMessage)
}

public actor MediaStreamReceiver: Responder {
    public nonisolated let controlEvents = Broadcast<DataXMessage>()
    public nonisolated let photos = Broadcast<[UInt8]>(buffer: 4)
    public private(set) var stats = MediaReceiveStats()
    public private(set) var aac: MediaAACFormat?
    public private(set) var codecConfig: [UInt8]?
    public private(set) var videoCodec: MediaVideoCodec?
    public private(set) var lastFrameAt: Int64 = 0
    private var frame = [UInt8](), audio = [UInt8](), photo = [UInt8]()
    private var seq: Int64 = 0, windowStart: Int64 = 0, windowBytes: Int64 = 0
    private var lastArrival: Int64 = 0, fpsStart: Int64 = 0, fpsCount: Int32 = 0, gapMax: Int64 = 0
    private var clockOffset: Int64?
    private let wallMs: () -> Int64
    private let elapsedNs: () -> Int64
    private let onEvent: (MediaReceiveEvent) -> Void

    public init(wallMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                elapsedNs: @escaping () -> Int64 = { Int64(bitPattern: DispatchTime.now().uptimeNanoseconds) },
                onEvent: @escaping (MediaReceiveEvent) -> Void = { _ in }) {
        self.wallMs = wallMs
        self.elapsedNs = elapsedNs
        self.onEvent = onEvent
    }

    public func reset() {
        frame = []; audio = []; photo = []
        aac = nil; codecConfig = nil; videoCodec = nil
        clockOffset = nil; lastArrival = 0; lastFrameAt = 0
        fpsStart = 0; fpsCount = 0; gapMax = 0
        stats = MediaReceiveStats()
        // The reference preserves the frame sequence and throughput window across resets.
    }

    public func respond(_ message: DataXMessage, _ connection: DataXConnection) async throws {
        guard let event = try receive(message) else { return }
        switch event {
        case let .control(message): controlEvents.emit(message)
        case let .photo(bytes): photos.emit(bytes)
        default: break
        }
        onEvent(event)
    }

    public func receive(_ message: DataXMessage) throws -> MediaReceiveEvent? {
        let payload = message.payload
        switch MediaStreamProto.MessageType(rawValue: message.info.messageType) {
        case .videoCastBuffer, .videoCastBufferEnd:
            frame += payload
            let now = wallMs()
            let since = now &- windowStart
            if since >= 1000 {
                stats.bytesPerSecond = (windowBytes &* 1000) / since
                windowStart = now; windowBytes = 0
            }
            windowBytes &+= Int64(payload.count)
            if message.info.messageType == MediaStreamProto.MessageType.videoCastBufferEnd.rawValue {
                return finishFrame()
            }
        case .codecConfigurationUpdateRequest:
            let fields = try Wire.parse(payload)
            let config = fields.bytes(3), type = fields.varint(2)
            if type == 2 || (type != 1 && !mediaAnnexBUnits(config).isEmpty) {
                codecConfig = config
                if videoCodec == nil { videoCodec = MediaVideoCodec.detect(config) }
            } else if let format = MediaAACFormat(asc: config) {
                aac = format
            }
            return .control(message)
        case .audioCastBuffer: audio += payload
        case .audioCastBufferEnd:
            let whole = audio + payload
            audio = []
            guard whole.count > 8 else { return nil }
            if aac == nil { aac = MediaAACFormat(sampleRate: 48000, channels: 2) }
            return .audio(ptsUs: timestamp(whole), bytes: Array(whole.dropFirst(8)))
        case .photoCastBuffer: photo += payload
        case .photoCastBufferEnd:
            let whole = photo + payload
            photo = []
            let bare = whole.count > 12 && whole[4..<8].elementsEqual("ftyp".utf8)
            return .photo(bare || whole.count <= 16 ? whole : Array(whole.dropFirst(8)))
        default: return .control(message)
        }
        return nil
    }

    private func timestamp(_ whole: [UInt8]) -> Int64 {
        whole.prefix(8).reversed().reduce(0) { ($0 << 8) | Int64($1) }
    }

    private func finishFrame() -> MediaReceiveEvent? {
        let whole = frame
        frame = []
        guard whole.count > 8 else { return nil }
        let data = Array(whole.dropFirst(8)), pts = timestamp(whole)
        lastFrameAt = wallMs()
        let now = elapsedNs() / 1000
        let offset = clockOffset ?? (now &- pts)
        clockOffset = offset
        if lastArrival > 0 { gapMax = max(gapMax, now &- lastArrival) }
        lastArrival = now
        fpsCount &+= 1
        let duration = now &- fpsStart
        if duration >= 1_000_000 {
            let fps = Int32(truncatingIfNeeded: Int64(fpsCount) * 1_000_000 / duration)
            if fps >= 0 { stats.fps = fps }
            stats.maxGapMs = gapMax / 1000
            fpsStart = now; fpsCount = 0; gapMax = 0
        }
        stats.frames &+= 1
        stats.bytes &+= Int64(whole.count)
        stats.delayMs = (now &- pts &- offset) / 1000
        if videoCodec == nil { videoCodec = MediaVideoCodec.detect(data) }
        defer { seq &+= 1 }
        return .video(sequence: seq, ptsUs: pts, bytes: data, arrivedNs: elapsedNs(), codec: videoCodec ?? .hevc)
    }
}
