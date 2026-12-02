#if os(Windows)
import CVisorImaging
import Foundation

public struct MediaMP4Error: Error {
    public let operation: String
    public let hresult: Int32
}

/// Records native AVC through Media Foundation and writes HEVC without transcoding.
public final class MediaFoundationMP4Sink: MediaRecordingSink {
    private struct Sample {
        let bytes: [UInt8]
        let ptsUs: Int64
        let key: Bool
    }

    private struct Track {
        var pending: Sample?
        var durationUs: Int64
    }

    private let library: MediaPicturesStorage
    private let scratch: URL
    private var handle: OpaquePointer?
    private var temporary: URL?
    private var name = ""
    private var hevc: HEVCMP4Writer?
    private var takenAtMs: Int64 = 0
    private var picture = Track(durationUs: 33_333)
    private var sound = Track(durationUs: 21_333)

    public init(library: MediaPicturesStorage, scratch: URL = FileManager.default.temporaryDirectory) {
        self.library = library
        self.scratch = scratch
    }

    deinit { discard() }

    public func start(name: String, takenAtMs: Int64, album: String, tracks: MediaRecordingTracks) throws {
        guard handle == nil, hevc == nil, tracks.width > 0, tracks.height > 0, !tracks.parameterSets.isEmpty else {
            throw ProtocolError.invalidArgument("Invalid MP4 track setup")
        }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tmp = scratch.appendingPathComponent(UUID().uuidString + ".mp4")
        temporary = tmp
        if tracks.codec == .hevc {
            hevc = try HEVCMP4Writer(file: tmp, tracks: tracks)
        } else {
            try startAVC(file: tmp, tracks: tracks)
        }
        self.name = name
        self.takenAtMs = takenAtMs
        picture = Track(durationUs: 33_333)
        sound = Track(durationUs: tracks.audio.map { 1_024_000_000 / Int64($0.sampleRate) } ?? 21_333)
    }

    private func startAVC(file: URL, tracks: MediaRecordingTracks) throws {
        let config = tracks.parameterSets
        let asc = tracks.audio?.asc ?? []
        let rate = tracks.audio.map { UInt32($0.sampleRate) } ?? 0
        let channels = tracks.audio.map { UInt32($0.channels) } ?? 0
        var writer: OpaquePointer?
        let path = Array(file.path.utf16) + [0]
        let result = path.withUnsafeBufferPointer {
            visor_mp4_open($0.baseAddress,
                           UInt32(tracks.width), UInt32(tracks.height), config, UInt32(config.count),
                           rate, channels, asc, UInt32(asc.count), &writer)
        }
        guard result >= 0, let writer else {
            discard()
            throw MediaMP4Error(operation: "open", hresult: result)
        }
        self.handle = writer
    }

    public func video(_ bytes: [UInt8], ptsUs: Int64, key: Bool) throws {
        var track = picture
        try enqueue(.init(bytes: bytes, ptsUs: ptsUs, key: key), audio: false, track: &track)
        picture = track
    }

    public func audio(_ bytes: [UInt8], ptsUs: Int64) throws {
        var track = sound
        try enqueue(.init(bytes: bytes, ptsUs: ptsUs, key: false), audio: true, track: &track)
        sound = track
    }

    private func enqueue(_ sample: Sample, audio: Bool, track: inout Track) throws {
        if let previous = track.pending {
            let delta = sample.ptsUs &- previous.ptsUs
            if delta > 0 { track.durationUs = delta }
            try write(previous, audio: audio, durationUs: track.durationUs)
        }
        track.pending = sample
    }

    private func write(_ sample: Sample, audio: Bool, durationUs: Int64) throws {
        if let hevc {
            try hevc.write(sample.bytes, ptsUs: sample.ptsUs, durationUs: durationUs, audio: audio, key: sample.key)
            return
        }
        guard let handle, let count = UInt32(exactly: sample.bytes.count) else {
            throw ProtocolError.invalidArgument("MP4 recorder is closed or sample is too large")
        }
        let result = visor_mp4_sample(handle, audio ? 1 : 0, sample.bytes, count, sample.ptsUs,
                                      durationUs, sample.key ? 1 : 0)
        if result < 0 { throw MediaMP4Error(operation: audio ? "audio sample" : "video sample", hresult: result) }
    }

    public func finish() throws -> URL {
        guard let temporary else { throw ProtocolError.invalidArgument("MP4 recorder is closed") }
        if let sample = picture.pending { try write(sample, audio: false, durationUs: picture.durationUs) }
        if let sample = sound.pending { try write(sample, audio: true, durationUs: sound.durationUs) }
        if let hevc {
            try hevc.finish()
        } else if let handle {
            let result = visor_mp4_finish(handle)
            visor_mp4_close(handle)
            self.handle = nil
            if result < 0 { throw MediaMP4Error(operation: "finalise", hresult: result) }
        }
        let output = try library.save(temporary, named: name, takenAtMs: takenAtMs)
        discard()
        return output
    }

    public func discard() {
        if let handle { visor_mp4_close(handle) }
        hevc?.close()
        hevc = nil
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
        handle = nil
        temporary = nil
        picture.pending = nil
        sound.pending = nil
    }
}
#endif
