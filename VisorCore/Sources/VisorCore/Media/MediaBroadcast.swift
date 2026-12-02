import Foundation

public struct MediaBroadcast {
    public enum Phase { case off, connecting, live, reconnecting, failed }
    public enum Item {
        case video(pts: Int64, bytes: [UInt8], key: Bool)
        case audio(pts: Int64, bytes: [UInt8])
    }
    /// The platform supplies its encoder for HEVC input destined for an AVC-only target.
    public enum Output {
        case packet(Data)
        case encodeAVC(pts: Int64, bytes: [UInt8])
    }
    public enum Failure: Error { case invalidPhase, invalidParameterSets }

    public private(set) var phase: Phase = .off
    public private(set) var since: Int64 = 0
    public private(set) var kbps = 0
    public private(set) var problem = ""
    public private(set) var retryAt: Int64?
    public var airing: Bool { phase != .off && phase != .failed }
    public private(set) var queuedBytes = 0
    private var items: [Item?] = []
    private var head = 0
    private var skipToKey = false
    private var attempts = 0
    private var base: Int64 = -1
    private var sent: Int64 = 0
    private var window: Int64 = 0
    private var encoder: RTMPMediaEncoder?
    private var codec: BroadcastVideoCodec = .hevc
    private var transcode = false
    private var headerSent = false

    public init() {}

    /// Start and stop bracket a publisher lifetime. A reconnect retains its original on-air time.
    public mutating func start() {
        guard !airing else { return }
        stop()
        phase = .connecting
    }

    public mutating func stop() {
        clearQueue()
        phase = .off
        since = 0
        kbps = 0
        problem = ""
        retryAt = nil
        attempts = 0
        encoder = nil
    }

    private mutating func clearQueue() {
        items.removeAll()
        head = 0
        queuedBytes = 0
    }

    public mutating func enqueue(_ item: Item) {
        guard airing else { return }
        if case let .video(_, bytes, key) = item {
            if queuedBytes > 4_000_000 { skipToKey = true }
            if skipToKey {
                guard key && queuedBytes <= 2_000_000 else { return }
                skipToKey = false
            }
            queuedBytes += bytes.count
        }
        items.append(item)
    }

    public mutating func connected(_ publisher: RTMPMediaEncoder, config: [UInt8], target: BroadcastVideoCodec,
                                   rate: Int, audio: (sampleRate: Int, channels: Int, asc: [UInt8])?,
                                   now: Int64, activate: Bool = true) throws -> [Data] {
        guard phase == .connecting else { throw Failure.invalidPhase }
        let size = mediaVideoSize(config) ?? (1080, 1920)
        let input = MediaVideoCodec.detect(config) ?? .hevc
        codec = input == .avc ? .h264 : target
        transcode = input == .hevc && codec == .h264
        var headers = [publisher.metadata(width: Int(size.0), height: Int(size.1), rate: rate,
                                          codec: codec, audio: audio.map { ($0.sampleRate, $0.channels) })]
        if let audio { headers.append(publisher.audioHeader(config: audio.asc)) }
        if !transcode {
            let record = codec == .hevc ? mediaHVCC(config) : mediaAVCConfiguration(config)
            guard let record else { throw Failure.invalidParameterSets }
            headers.append(publisher.videoHeader(codec, record: record))
        }
        encoder = publisher
        headerSent = false
        if activate { didConnect(now: now) }
        return headers
    }

    mutating func didConnect(now: Int64) {
        phase = .live
        if since == 0 { since = now }
        problem = ""
        attempts = 0
        window = now
        base = -1
        sent = 0
    }

    /// One item is consumed per call, including dropped interframes. Nil means no item was ready.
    public mutating func next(now: Int64) -> [Output]? {
        guard phase == .live, head < items.count, let encoder, let item = items[head] else { return nil }
        items[head] = nil
        head += 1
        if head == items.count { items.removeAll(keepingCapacity: true); head = 0 }
        else if head >= 256 && head >= items.count / 2 { items.removeFirst(head); head = 0 }
        var output: [Output] = []
        switch item {
        case let .video(pts, bytes, key):
            queuedBytes -= bytes.count
            if base < 0 {
                guard key else { return [] }
                base = pts
            }
            if transcode { output = [.encodeAVC(pts: pts, bytes: bytes)] }
            else {
                let units = mediaLengthPrefixed(bytes, dropParameterSets: codec == .hevc)
                output = [.packet(encoder.video(codec, ms: ms(pts), key: key, units: units))]
            }
            sent &+= Int64(bytes.count)
        case let .audio(pts, bytes):
            if base >= 0 && pts >= base {
                output = [.packet(encoder.audio(ms: ms(pts), frame: bytes))]
                sent &+= Int64(bytes.count)
            }
        }
        let elapsed = now &- window
        if elapsed >= 1_000 {
            kbps = Int(Int32(truncatingIfNeeded: (sent &* 8) / elapsed))
            window = now
            sent = 0
        }
        return output
    }

    private func ms(_ pts: Int64) -> Int64 { max(0, (pts &- base) / 1_000) }

    public mutating func transcoderConfig(_ bytes: [UInt8]) -> Data? {
        guard phase == .live, transcode, let encoder else { return nil }
        headerSent = true
        return mediaAVCConfiguration(bytes).map { encoder.videoHeader(.h264, record: $0) }
    }

    public func transcoded(pts: Int64, key: Bool, bytes: [UInt8]) -> Data? {
        guard phase == .live, transcode, headerSent, base >= 0 else { return nil }
        return encoder?.video(.h264, ms: ms(pts), key: key, units: mediaLengthPrefixed(bytes))
    }

    public mutating func failed(_ reason: String, now: Int64) {
        guard phase == .live || phase == .connecting else { return }
        encoder = nil
        problem = reason
        attempts += 1
        if attempts > 5 {
            phase = .failed
            retryAt = nil
            clearQueue()
        } else {
            phase = .reconnecting
            retryAt = now &+ (2_000 << (attempts - 1))
        }
    }

    @discardableResult public mutating func retry(now: Int64) -> Bool {
        guard phase == .reconnecting, let deadline = retryAt, now >= deadline else { return false }
        clearQueue()
        skipToKey = true
        retryAt = nil
        phase = .connecting
        return true
    }
}
