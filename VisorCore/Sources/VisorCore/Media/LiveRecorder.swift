import Foundation

public struct MediaRecordingVideo: Equatable {
    public let codec: MediaVideoCodec
    public let ptsUs: Int64
    public let data: [UInt8]
    public var isKey: Bool { codec.isKeyFrame(data) }

    public init(codec: MediaVideoCodec, ptsUs: Int64, data: [UInt8]) {
        self.codec = codec
        self.ptsUs = ptsUs
        self.data = data
    }
}

public struct MediaRecordingAudio: Equatable {
    public let ptsUs: Int64
    public let data: [UInt8]

    public init(ptsUs: Int64, data: [UInt8]) {
        self.ptsUs = ptsUs
        self.data = data
    }
}

public struct MediaRecordingTracks {
    public let codec: MediaVideoCodec
    public let width, height: Int32
    public let parameterSets: [UInt8]
    public let audio: MediaAACFormat?
}

public protocol MediaRecordingSink: AnyObject {
    func start(name: String, takenAtMs: Int64, album: String, tracks: MediaRecordingTracks) throws
    func video(_ bytes: [UInt8], ptsUs: Int64, key: Bool) throws
    func audio(_ bytes: [UInt8], ptsUs: Int64) throws
    func finish() throws -> URL
    func discard()
}

/// The caller owns the serial stream. The sink owns the pending file and the muxer.
public final class MediaMP4Recording {
    private let sink: MediaRecordingSink
    private let hasAudio: Bool
    private var firstPts: Int64 = -1
    private var lastPts: Int64 = 0
    private var lastAudioPts: Int64 = -1
    private var finished = false

    public init(config: [UInt8], audio: MediaAACFormat?, name: String, takenAtMs: Int64,
                album: String, sink: MediaRecordingSink) throws {
        self.sink = sink
        self.hasAudio = audio != nil
        let codec = MediaVideoCodec.detect(config) ?? .hevc
        let (width, height) = mediaVideoSize(config) ?? (1080, 1920)
        let sets = mediaAnnexBUnits(config).filter(codec.isParameterSet)
        let tracks = MediaRecordingTracks(codec: codec, width: width, height: height,
                                          parameterSets: recordingAnnexB(sets), audio: audio)
        do {
            try sink.start(name: name, takenAtMs: takenAtMs, album: album, tracks: tracks)
        } catch {
            sink.discard()
            finished = true
            throw error
        }
    }

    deinit {
        if !finished { sink.discard() }
    }

    public func video(_ frame: MediaRecordingVideo) throws {
        guard !finished else { return }
        let key = frame.isKey
        if firstPts < 0 {
            guard key else { return }
            firstPts = frame.ptsUs
        }
        guard frame.ptsUs >= lastPts else { return }
        let units = mediaAnnexBUnits(frame.data)
        let picture = units.filter { !frame.codec.isParameterSet($0) }
        let bytes = picture.count == units.count ? frame.data : recordingAnnexB(picture)
        try sink.video(bytes, ptsUs: frame.ptsUs &- firstPts, key: key)
        lastPts = frame.ptsUs
    }

    public func audio(_ packet: MediaRecordingAudio) throws {
        guard !finished, hasAudio, firstPts >= 0, packet.ptsUs >= firstPts,
              packet.ptsUs > lastAudioPts else { return }
        try sink.audio(packet.data, ptsUs: packet.ptsUs &- firstPts)
        lastAudioPts = packet.ptsUs
    }

    public func finish() -> URL? {
        guard !finished else { return nil }
        finished = true
        if firstPts >= 0, let result = try? sink.finish() { return result }
        sink.discard()
        return nil
    }
}

private func recordingAnnexB(_ units: [[UInt8]]) -> [UInt8] {
    var bytes = [UInt8]()
    for unit in units {
        bytes += [0, 0, 0, 1]
        bytes += unit
    }
    return bytes
}

public struct MediaReplay {
    public let config: [UInt8]
    public let video: [MediaRecordingVideo]
    public let audio: [MediaRecordingAudio]
}

public final class MediaReplayRing {
    private let lock = NSLock()
    private var window: Int64
    private var configBytes: [UInt8]?
    private var video = RecordingQueue<MediaRecordingVideo>()
    private var audio = RecordingQueue<MediaRecordingAudio>()

    public init(windowUs: Int64) { window = windowUs }
    public var windowUs: Int64 {
        get { lock.withLock { window } }
        set { lock.withLock { window = newValue } }
    }

    public func config(_ next: [UInt8]) {
        lock.withLock {
            let before = configBytes.flatMap(mediaVideoSize)
            let after = mediaVideoSize(next)
            if before?.0 != after?.0 || before?.1 != after?.1 {
                video.clear()
                audio.clear()
            }
            configBytes = next
        }
    }

    public func add(_ frame: MediaRecordingVideo) {
        lock.withLock {
            guard !video.isEmpty || frame.isKey else { return }
            video.append(frame)
            while video.count > 1, let oldest = video.first, frame.ptsUs &- oldest.ptsUs > window {
                video.popFirst()
            }
            while video.first?.isKey == false { video.popFirst() }
            guard let start = video.first?.ptsUs else { return }
            while let oldest = audio.first, oldest.ptsUs < start { audio.popFirst() }
        }
    }

    public func add(_ packet: MediaRecordingAudio) {
        lock.withLock {
            if !video.isEmpty { audio.append(packet) }
        }
    }

    public func clear() {
        lock.withLock {
            video.clear()
            audio.clear()
        }
    }

    public var heldUs: Int64 {
        lock.withLock {
            guard let first = video.first, let last = video.elements.last else { return 0 }
            return last.ptsUs &- first.ptsUs
        }
    }

    public func take() -> MediaReplay? {
        lock.withLock {
            guard let configBytes, !video.isEmpty else { return nil }
            return MediaReplay(config: configBytes, video: Array(video.elements), audio: Array(audio.elements))
        }
    }

    public func lastPicture() -> MediaReplay? {
        lock.withLock {
            let frames = video.elements
            guard let configBytes, let key = frames.lastIndex(where: { $0.isKey }) else { return nil }
            return MediaReplay(config: configBytes, video: Array(frames[key...]), audio: [])
        }
    }
}

/// Compact in batches, so eviction costs amortised constant time.
private struct RecordingQueue<Element> {
    private var storage: [Element] = []
    private var head = 0
    var count: Int { storage.count - head }
    var isEmpty: Bool { count == 0 }
    var elements: ArraySlice<Element> { storage[head...] }
    var first: Element? { elements.first }

    mutating func append(_ element: Element) { storage.append(element) }

    mutating func popFirst() {
        head += 1
        if head == storage.count || (head >= 64 && head >= count) {
            storage.removeFirst(head)
            head = 0
        }
    }

    mutating func clear() {
        storage.removeAll(keepingCapacity: true)
        head = 0
    }
}
