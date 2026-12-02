#if os(Windows)
import CVisorImaging
import Foundation

public struct MediaFoundationClipReader: MediaClipReader {
    private let scratch: URL
    public init(scratch: URL = FileManager.default.temporaryDirectory) { self.scratch = scratch }

    public func frameTimes(in file: URL, range: Range<Int64>?) throws -> [Int64] {
        try open(file, range: range, decode: false) { reader in
            var times: [Int64] = []
            while let frame = try next(reader) { times.append(frame.pts) }
            return times
        }
    }

    public func frames(in file: URL, count: Int) throws -> [MediaImage] {
        try open(file, range: nil, decode: true) { reader in
            var frames: [MediaImage] = []
            while frames.count < count, let decoded = try next(reader)?.image { frames.append(decoded) }
            return frames
        }
    }

    public func frame(in file: URL, range: Range<Int64>?, nearestTo ptsUs: Int64) throws -> MediaImage? {
        try open(file, range: range, decode: true) { reader in
            var nearest: MediaImage?
            var distance = UInt64.max
            while let frame = try next(reader) {
                let delta = ptsUs.subtractingReportingOverflow(frame.pts)
                let magnitude = delta.overflow ? UInt64.max : delta.partialValue.magnitude
                if nearest == nil || magnitude < distance {
                    nearest = frame.image
                    distance = magnitude
                }
                if distance == 0 { break }
            }
            return nearest
        }
    }

    private func open<T>(_ file: URL, range: Range<Int64>?, decode: Bool,
                         use: (OpaquePointer) throws -> T) throws -> T {
        let selectedFile = try range.map { try extract(file, range: $0) } ?? file
        defer { if range != nil { try? FileManager.default.removeItem(at: selectedFile) } }
        var reader: OpaquePointer?
        let path = Array(selectedFile.path.utf16) + [0]
        let result = path.withUnsafeBufferPointer { visor_clip_open($0.baseAddress, decode ? 1 : 0, &reader) }
        guard result >= 0, let reader else { throw MediaWICError(hresult: result) }
        defer { visor_clip_close(reader) }
        return try use(reader)
    }

    private func next(_ reader: OpaquePointer) throws -> (pts: Int64, image: MediaImage?)? {
        var pts: Int64 = 0
        var width: UInt32 = 0, height: UInt32 = 0, end: UInt32 = 0
        var pixels: UnsafeMutablePointer<UInt32>?
        let result = visor_clip_next(reader, &pts, &width, &height, &pixels, &end)
        guard result >= 0 else { throw MediaWICError(hresult: result) }
        if end != 0 { return nil }
        guard let pixels else { return (pts, nil) }
        defer { visor_image_free(pixels) }
        let values = Array(UnsafeBufferPointer(start: pixels, count: Int(width) * Int(height)))
        return (pts, try MediaImage(width: Int(width), height: Int(height), pixels: values))
    }

    private func extract(_ file: URL, range: Range<Int64>) throws -> URL {
        guard range.lowerBound >= 0, !range.isEmpty else {
            throw ProtocolError.invalidArgument("Invalid embedded clip range")
        }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let destination = scratch.appendingPathComponent(UUID().uuidString + ".mp4")
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            try input.seek(toOffset: UInt64(range.lowerBound))
            var remaining = range.upperBound - range.lowerBound
            while remaining > 0 {
                let chunk = try input.read(upToCount: Int(min(remaining, 64 * 1024))) ?? Data()
                guard !chunk.isEmpty else { throw ProtocolError.invalidArgument("Truncated embedded clip") }
                try output.write(contentsOf: chunk)
                remaining -= Int64(chunk.count)
            }
            return destination
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}
#endif
