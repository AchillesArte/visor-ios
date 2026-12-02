import Foundation

/// Writes a standard MP4 for HEVC devices. The Windows MPEG-4 sink can reject
/// this codec at finalisation even when its media type accepts the parameter sets.
final class HEVCMP4Writer {
    private struct Entry {
        let offset: UInt64
        let size, duration: UInt32
        let key: Bool
    }

    private struct Track {
        let description: Data
        var entries: [Entry] = []
        var firstPts: UInt64?
        var duration: UInt64 { entries.reduce(0) { $0 + UInt64($1.duration) } }
        var end: UInt64 { (firstPts ?? 0) + duration }
    }

    private let file: FileHandle
    private let mdat: UInt64
    private let width, height: UInt16
    private var video: Track
    private var audio: Track?
    private var closed = false

    init(file url: URL, tracks: MediaRecordingTracks) throws {
        guard let width = UInt16(exactly: tracks.width), let height = UInt16(exactly: tracks.height),
              let config = mediaHVCC(tracks.parameterSets) else {
            throw ProtocolError.invalidArgument("Invalid HEVC parameter sets")
        }
        self.width = width
        self.height = height
        self.video = Track(description: MP4Box.video(width: width, height: height, config: Data(config)))
        self.audio = try tracks.audio.map { try Track(description: MP4Box.audio($0)) }
        let header = MP4Box.box("ftyp", Data("isom".utf8) + MP4Box.u32(512) + Data("isomiso2mp41hvc1".utf8))
        self.mdat = UInt64(header.count)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        file = try FileHandle(forWritingTo: url)
        try file.write(contentsOf: header)
        try file.write(contentsOf: MP4Box.u32(1) + Data("mdat".utf8) + MP4Box.u64(0))
    }

    deinit { close() }

    func write(_ bytes: [UInt8], ptsUs: Int64, durationUs: Int64, audio isAudio: Bool, key: Bool) throws {
        let payload = isAudio ? bytes : mediaLengthPrefixed(bytes)
        guard !closed, !payload.isEmpty, let size = UInt32(exactly: payload.count),
              let pts = UInt64(exactly: ptsUs), let duration = UInt32(exactly: max(1, durationUs)) else {
            throw ProtocolError.invalidArgument("Invalid HEVC MP4 sample")
        }
        if isAudio && audio == nil { throw ProtocolError.invalidArgument("No AAC track") }
        let sample = Entry(offset: try file.offset(), size: size, duration: duration, key: key)
        try file.write(contentsOf: Data(payload))
        if isAudio {
            if audio?.firstPts == nil { audio?.firstPts = pts }
            audio?.entries.append(sample)
        } else {
            if video.firstPts == nil { video.firstPts = pts }
            video.entries.append(sample)
        }
    }

    func finish() throws {
        guard !closed, !video.entries.isEmpty else {
            throw ProtocolError.invalidArgument("No HEVC samples")
        }
        let end = try file.offset()
        try file.seek(toOffset: mdat + 8)
        try file.write(contentsOf: MP4Box.u64(end - mdat))
        try file.seek(toOffset: end)
        var movie = MP4Box.movieHeader(duration: max(video.end, audio?.end ?? 0))
        movie += trackBox(video, picture: true)
        if let audio, !audio.entries.isEmpty { movie += trackBox(audio, picture: false) }
        try file.write(contentsOf: MP4Box.box("moov", movie))
        try file.close()
        closed = true
    }

    func close() {
        if !closed { try? file.close(); closed = true }
    }

    private func trackBox(_ track: Track, picture: Bool) -> Data {
        let id: UInt32 = picture ? 1 : 2
        var body = MP4Box.trackHeader(id: id, duration: track.end,
                                      width: picture ? width : 0, height: picture ? height : 0)
        if let start = track.firstPts, start > 0 {
            let edits = MP4Box.u32(2) + MP4Box.u64(start) + MP4Box.u64(.max) + MP4Box.u32(0x10000)
                + MP4Box.u64(track.duration) + MP4Box.u64(0) + MP4Box.u32(0x10000)
            body += MP4Box.box("edts", MP4Box.full("elst", version: 1, edits))
        }

        var media = MP4Box.mediaHeader(duration: track.duration, picture: picture)
        let header = picture ? MP4Box.full("vmhd", flags: 1, Data(repeating: 0, count: 8))
                             : MP4Box.full("smhd", Data(repeating: 0, count: 4))
        let location = MP4Box.full("url ", flags: 1, Data())
        let refs = MP4Box.full("dref", MP4Box.u32(1) + location)
        media += MP4Box.box("minf", header + MP4Box.box("dinf", refs) + sampleTable(track, picture: picture))
        body += MP4Box.box("mdia", media)
        return MP4Box.box("trak", body)
    }

    private func sampleTable(_ track: Track, picture: Bool) -> Data {
        let samples = track.entries
        let count = MP4Box.u32(UInt32(samples.count))
        var table = MP4Box.full("stsd", MP4Box.u32(1) + track.description)
        var ticks: [(count: UInt32, duration: UInt32)] = []
        var sizes = Data(), offsets = Data(), sync = Data()
        for (index, sample) in samples.enumerated() {
            if ticks.last?.duration == sample.duration {
                ticks[ticks.count - 1].count += 1
            } else {
                ticks.append((1, sample.duration))
            }
            sizes += MP4Box.u32(sample.size)
            offsets += MP4Box.u64(sample.offset)
            if sample.key { sync += MP4Box.u32(UInt32(index + 1)) }
        }
        var timing = MP4Box.u32(UInt32(ticks.count))
        for tick in ticks { timing += MP4Box.u32(tick.count) + MP4Box.u32(tick.duration) }
        table += MP4Box.full("stts", timing)
        table += MP4Box.full("stsc", MP4Box.u32(1) + MP4Box.u32(1) + MP4Box.u32(1) + MP4Box.u32(1))
        table += MP4Box.full("stsz", MP4Box.u32(0) + count + sizes)
        table += MP4Box.full("co64", count + offsets)
        if picture { table += MP4Box.full("stss", MP4Box.u32(UInt32(sync.count / 4)) + sync) }
        return MP4Box.box("stbl", table)
    }
}

private enum MP4Box {
    static func u16(_ value: UInt16) -> Data { Data([UInt8(value >> 8), UInt8(truncatingIfNeeded: value)]) }
    static func u32(_ value: UInt32) -> Data { u16(UInt16(value >> 16)) + u16(UInt16(truncatingIfNeeded: value)) }
    static func u64(_ value: UInt64) -> Data { u32(UInt32(value >> 32)) + u32(UInt32(truncatingIfNeeded: value)) }

    static func box(_ name: String, _ body: Data) -> Data { u32(UInt32(body.count + 8)) + Data(name.utf8) + body }

    static func full(_ name: String, version: UInt32 = 0, flags: UInt32 = 0, _ body: Data) -> Data {
        box(name, u32(version << 24 | flags) + body)
    }

    private static let matrix = ([0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000] as [UInt32])
        .reduce(into: Data()) { $0 += u32($1) }

    private static func clock(_ duration: UInt64) -> Data { Data(repeating: 0, count: 16) + u32(1_000_000) + u64(duration) }

    static func movieHeader(duration: UInt64) -> Data {
        var body = clock(duration)
        body += u32(0x10000) + u16(0x100) + Data(repeating: 0, count: 10)
        body += matrix + Data(repeating: 0, count: 24) + u32(3)
        return full("mvhd", version: 1, body)
    }

    static func trackHeader(id: UInt32, duration: UInt64, width: UInt16, height: UInt16) -> Data {
        var body = Data(repeating: 0, count: 16) + u32(id) + u32(0) + u64(duration)
        body += Data(repeating: 0, count: 12) + u16(id == 2 ? 0x100 : 0) + u16(0)
        body += matrix + u32(UInt32(width) << 16) + u32(UInt32(height) << 16)
        return full("tkhd", version: 1, flags: 7, body)
    }

    static func mediaHeader(duration: UInt64, picture: Bool) -> Data {
        let handler = picture ? "vide" : "soun"
        var descriptor = u32(0) + Data(handler.utf8) + Data(repeating: 0, count: 12)
        descriptor += Data((picture ? "Video\0" : "Audio\0").utf8)
        return full("mdhd", version: 1, clock(duration) + u16(0x55c4) + u16(0)) + full("hdlr", descriptor)
    }

    static func video(width: UInt16, height: UInt16, config: Data) -> Data {
        var entry = Data(repeating: 0, count: 24)
        entry[7] = 1
        entry += u16(width) + u16(height) + u32(0x480000) + u32(0x480000) + u32(0) + u16(1)
        entry += Data(repeating: 0, count: 32) + u16(24) + u16(.max)
        entry += box("hvcC", config)
        return box("hvc1", entry)
    }

    static func audio(_ format: MediaAACFormat) throws -> Data {
        guard format.asc.count <= 96, let rate = UInt16(exactly: format.sampleRate),
              let channels = UInt16(exactly: format.channels) else {
            throw ProtocolError.invalidArgument("Unsupported AAC MP4 profile")
        }
        func descriptor(_ id: UInt8, _ bytes: Data) -> Data { Data([id, UInt8(bytes.count)]) + bytes }
        let decoder = Data([0x40, 0x15]) + Data(repeating: 0, count: 11) + descriptor(5, Data(format.asc))
        let es = u16(2) + Data([0]) + descriptor(4, decoder) + descriptor(6, Data([2]))
        var entry = Data(repeating: 0, count: 16)
        entry[7] = 1
        entry += u16(channels) + u16(16) + u32(0) + u32(UInt32(rate) << 16)
        return box("mp4a", entry + full("esds", descriptor(3, es)))
    }
}
