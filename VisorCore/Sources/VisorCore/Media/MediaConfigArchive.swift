import Foundation

public struct MediaConfigArchiveEntry {
    public let name: String
    public let bytes: [UInt8]
}

/// Platform supplies ZIP framing and compression. Directory records end in a slash.
public protocol MediaConfigArchiveWriter {
    func zip(_ entries: [MediaConfigArchiveEntry]) throws -> [UInt8]
}

public struct MediaConfigArchive {
    public let name: String
    public let bytes: [UInt8]
    public let sessionID: String
    public let stampMs: Int64
}

extension MediaConfigSchema {
    public func archive<W: MediaConfigArchiveWriter>(values: [(String, Value)], sessionID: String,
        nowMs: Int64, reportedStamp: String?, lastStampMs: Int64?, zone: TimeZone = .current,
        makeUUID: () -> UUID = UUID.init, using writer: W) throws -> MediaConfigArchive {
        let now = Date(timeIntervalSince1970: Double(nowMs) / 1000)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = zone.secondsFromGMT(for: now) > 0 ? zone : TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "MMM-dd-yyyy-HH-mm-ss"
        fmt.isLenient = true
        var stampMs = nowMs
        if let reportedStamp, let date = fmt.date(from: kotlinTrim(reportedStamp)) {
            stampMs = max(stampMs, Int64((date.timeIntervalSince1970 * 1000).rounded()) &+ 900_000)
        }
        if let lastStampMs { stampMs = max(stampMs, lastStampMs &+ 1000) }
        let id = sessionID.utf16.count == 36 ? sessionID : makeUUID().uuidString.lowercased()
        let stamp = fmt.string(from: Date(timeIntervalSince1970: Double(stampMs) / 1000))
        var files = ["sessionless.data/", "params.data/"].map { MediaConfigArchiveEntry(name: $0, bytes: []) }
        for (path, bytes) in archiveEntries(values: values) {
            files.append(MediaConfigArchiveEntry(name: path, bytes: bytes))
        }
        return MediaConfigArchive(name: stamp + "_" + id + "_mobileconfig_params_values.zip",
            bytes: try writer.zip(files), sessionID: id, stampMs: stampMs)
    }
}
