private enum ParameterError: Error { case exhausted, scalingMatrix }

/// Read escaped NAL syntax with the JVM's wrapping 32-bit Exp-Golomb arithmetic.
private struct NALBits {
    let bytes: [UInt8]
    var pos: Int

    init(_ unit: [UInt8], after header: Int) {
        var raw = [UInt8]()
        raw.reserveCapacity(unit.count)
        var zeros = 0
        for byte in unit {
            if zeros >= 2 && byte == 3 { zeros = 0; continue }
            raw.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        bytes = raw
        pos = header * 8
    }

    mutating func read(_ n: Int) throws -> Int32 {
        guard pos + n <= bytes.count * 8 else { throw ParameterError.exhausted }
        var value: Int32 = 0
        for _ in 0..<n {
            value = value << 1 | Int32((bytes[pos / 8] >> (7 - pos % 8)) & 1)
            pos += 1
        }
        return value
    }

    mutating func ue() throws -> Int32 {
        var zeros = 0
        while try read(1) == 0 { zeros += 1 }
        return try ((1 &<< zeros) &- 1) &+ read(zeros)
    }
}

private struct MediaHEVCSequence {
    let width: Int32
    let height: Int32
    let profile: [UInt8]
    let chroma: Int32
    let lumaDepthMinus8: Int32
    let chromaDepthMinus8: Int32

    init(_ unit: [UInt8]) throws {
        var r = NALBits(unit, after: 2)
        _ = try r.read(4)
        let layers = Int(try r.read(3))
        _ = try r.read(1)
        profile = try (0..<12).map { _ in UInt8(try r.read(8)) }
        var skip = 0
        for _ in 0..<layers {
            if try r.read(1) != 0 { skip += 88 }
            if try r.read(1) != 0 { skip += 8 }
        }
        if layers > 0 { r.pos += 2 * (8 - layers) + skip }
        _ = try r.ue()
        chroma = try r.ue()
        if chroma == 3 { _ = try r.read(1) }
        var w = try r.ue()
        var h = try r.ue()
        if try r.read(1) == 1 {
            let horizontal = try r.ue() &+ r.ue()
            let vertical = try r.ue() &+ r.ue()
            w = w &- (chroma == 1 || chroma == 2 ? 2 : 1) &* horizontal
            h = h &- (chroma == 1 ? 2 : 1) &* vertical
        }
        width = w
        height = h
        lumaDepthMinus8 = try r.ue()
        chromaDepthMinus8 = try r.ue()
    }
}

private func avcSize(_ unit: [UInt8]) throws -> (Int32, Int32) {
    var r = NALBits(unit, after: 1)
    let profile = try r.read(8)
    _ = try r.read(16)
    _ = try r.ue()
    var chroma: Int32 = 1
    if [100,110,122,244,44,83,86,118,128,138,139,134,135].contains(profile) {
        chroma = try r.ue()
        if chroma == 3 { _ = try r.read(1) }
        _ = try r.ue()
        _ = try r.ue()
        _ = try r.read(1)
        if try r.read(1) != 0 { throw ParameterError.scalingMatrix }
    }
    _ = try r.ue()
    switch try r.ue() {
    case 0:
        _ = try r.ue()
    case 1:
        _ = try r.read(1)
        _ = try r.ue()
        _ = try r.ue()
        let count = max(0, try r.ue())
        for _ in 0..<count { _ = try r.ue() }
    default: break
    }
    _ = try r.ue()
    _ = try r.read(1)
    let w = try r.ue() &+ 1
    let h = try r.ue() &+ 1
    let framesOnly = try r.read(1)
    if framesOnly == 0 { _ = try r.read(1) }
    _ = try r.read(1)
    var cropX: Int32 = 0, cropY: Int32 = 0
    if try r.read(1) == 1 {
        cropX = try r.ue() &+ r.ue()
        cropY = try r.ue() &+ r.ue()
    }
    let subX: Int32 = chroma == 1 || chroma == 2 ? 2 : 1
    let subY: Int32 = (chroma == 1 ? 2 : 1) * (2 - framesOnly)
    return (w &* 16 &- cropX &* subX, (2 - framesOnly) &* h &* 16 &- cropY &* subY)
}

public func mediaVideoSize(_ bytes: [UInt8]) -> (Int32, Int32)? {
    let units = mediaAnnexBUnits(bytes)
    if MediaVideoCodec.detect(bytes) == .avc {
        guard let sps = units.first(where: { $0[0] & 31 == 7 }) else { return nil }
        return try? avcSize(sps)
    }
    guard let sps = units.first(where: { ($0[0] >> 1) & 63 == 33 }),
          let seq = try? MediaHEVCSequence(sps) else { return nil }
    return (seq.width, seq.height)
}

public func mediaHVCC(_ bytes: [UInt8]) -> [UInt8]? {
    let sets = Dictionary(grouping: mediaAnnexBUnits(bytes).filter(MediaVideoCodec.hevc.isParameterSet)) { ($0[0] >> 1) & 63 }
    guard let first = sets[33]?.first, let seq = try? MediaHEVCSequence(first) else { return nil }
    let types = [UInt8](32...34).filter { sets[$0] != nil }
    var out: [UInt8] = [1] + seq.profile + [0xf0, 0, 0xfc]
    out += [UInt8(truncatingIfNeeded: 0xfc | seq.chroma),
            UInt8(truncatingIfNeeded: 0xf8 | seq.lumaDepthMinus8),
            UInt8(truncatingIfNeeded: 0xf8 | seq.chromaDepthMinus8), 0, 0, 15, UInt8(types.count)]
    for type in types {
        let units = sets[type]!
        out += [0x80 | type, UInt8(truncatingIfNeeded: units.count >> 8), UInt8(truncatingIfNeeded: units.count)]
        for unit in units {
            out += [UInt8(truncatingIfNeeded: unit.count >> 8), UInt8(truncatingIfNeeded: unit.count)]
            out += unit
        }
    }
    return out
}
