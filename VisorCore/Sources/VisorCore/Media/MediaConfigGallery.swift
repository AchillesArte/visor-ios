import Foundation

public struct MediaAlbumLayout: Equatable {
    public let photos: String
    public let videos: String
    public let together: Bool

    public init(photos: String? = nil, videos: String? = nil, together: Bool = false) {
        self.photos = Self.folder(photos)
        self.videos = Self.folder(videos)
        self.together = together
    }

    public static func folder(_ raw: String?) -> String {
        var units = Array((raw ?? "").utf16)
        for i in units.indices {
            switch units[i] {
            case 47, 92: units[i] = 32
            case 0...31, 127, 34, 42, 58, 60, 62, 63, 124: units[i] = 95
            default: break
            }
        }
        var first = 0
        while first < units.count && (units[first] == 46 || kotlinIsWhitespace(units[first])) { first += 1 }
        let end = min(units.count, first + 80)
        let name = kotlinTrim(String(decoding: units[first..<end], as: UTF16.self))
        return name.isEmpty ? "Visor" : name
    }

    public func path(video: Bool) -> String {
        if together { return "DCIM/" + photos }
        return video ? "Movies/" + videos : "Pictures/" + photos
    }

    public func selectionPattern(video: Bool) -> String {
        var pattern = ""
        for scalar in (path(video: video) + "/").unicodeScalars {
            if scalar == "%" || scalar == "_" || scalar == "\\" { pattern.append("\\") }
            pattern.unicodeScalars.append(scalar)
        }
        return pattern + "%"
    }

    /// Paths to query in the old layout, in MediaStore move order.
    public func moveSources(to next: Self) -> [String] {
        let photo = path(video: false), video = path(video: true)
        if photo == next.path(video: false) && video == next.path(video: true) { return [] }
        return photo == video ? [photo] : [photo, video]
    }
}

public enum MediaAssembly {
    public enum Format: String { case jpeg = "jpg", heic, mp4 }
    public enum Straggler { case keep, assemble, discard }

    public static func straggler(ageMs: Int64, olderThanMs: Int64, hasMain: Bool,
                                 alreadySaved: Bool) -> Straggler {
        if ageMs < olderThanMs { return .keep }
        if hasMain { return .assemble }
        return alreadySaved || ageMs > 604_800_000 ? .discard : .keep
    }

    public static func partName(asset: String, main: String?, motion: String?, imu: String?,
                                frames: String?) -> String? {
        if asset == main { return "main" }
        if asset == motion { return "motion" }
        if asset == imu { return "imu" }
        return asset == frames ? "frames" : nil
    }

    public static func shutterTime(frameTimes: [Int64], keyFrame: Int?) -> Int64 {
        if let keyFrame { return frameTimes.indices.contains(keyFrame) ? frameTimes[keyFrame] : 0 }
        return frameTimes.count == 1 ? frameTimes[0] : 0
    }

    public static func fileName(format: Format, takenAtMs: Int64, zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = zone
        let date = Date(timeIntervalSince1970: Double(takenAtMs) / 1000)
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let stamp = String(format: "%04d%02d%02d_%02d%02d%02d", c.year!, c.month!, c.day!,
                           c.hour!, c.minute!, c.second!)
        return "Visor_" + stamp + "." + format.rawValue
    }
}
