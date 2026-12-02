/// Split Annex-B bytes, excluding start codes and incomplete NAL headers.
public func mediaAnnexBUnits(_ data: [UInt8]) -> [[UInt8]] {
    var units = [[UInt8]]()
    var start: Int?
    var i = 0
    while i + 2 < data.count {
        if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            let end = i > 0 && data[i - 1] == 0 ? i - 1 : i
            if let start, end - start >= 2 { units.append(Array(data[start..<end])) }
            i += 3
            start = i
        } else {
            i += 1
        }
    }
    if let start, data.count - start >= 2 { units.append(Array(data[start...])) }
    return units
}

public enum MediaVideoCodec: String {
    case hevc = "video/hevc"
    case avc = "video/avc"

    public static func detect(_ config: [UInt8]) -> Self? {
        let units = mediaAnnexBUnits(config)
        if units.contains(where: { [0x40, 0x42, 0x44].contains(Int($0[0])) && $0[1] == 1 }) { return .hevc }
        return units.contains { $0[0] & 0x9f == 7 && $0[0] & 0x60 != 0 } ? .avc : nil
    }

    public func isParameterSet(_ unit: [UInt8]) -> Bool {
        guard let first = unit.first else { return false }
        switch self {
        case .hevc: return (32...34).contains((first >> 1) & 63)
        case .avc: return (7...8).contains(first & 31)
        }
    }

    public func isKeyFrame(_ data: [UInt8]) -> Bool {
        switch self {
        case .avc: return mediaAnnexBUnits(data).contains { $0[0] & 31 == 5 }
        case .hevc:
            // nalTypes also counts a header with no payload.
            var i = 0
            while i + 3 < data.count {
                if data[i] == 0 && data[i+1] == 0 && data[i+2] == 1 {
                    if (16...21).contains((data[i+3] >> 1) & 63) { return true }
                    i += 3
                } else { i += 1 }
            }
            return false
        }
    }
}

public func mediaLengthPrefixed(_ data: [UInt8], dropParameterSets: Bool = false) -> [UInt8] {
    var result = [UInt8]()
    for unit in mediaAnnexBUnits(data) {
        if dropParameterSets && MediaVideoCodec.hevc.isParameterSet(unit) { continue }
        let n = unit.count
        result += [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: n >> $0) }
        result += unit
    }
    return result
}
