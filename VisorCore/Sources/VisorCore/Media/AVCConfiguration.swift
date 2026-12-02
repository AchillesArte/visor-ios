/// AVCDecoderConfigurationRecord for the first SPS and every PPS in Annex-B order.
public func mediaAVCConfiguration(_ annexB: [UInt8]) -> [UInt8]? {
    let units = mediaAnnexBUnits(annexB)
    guard let sps = units.first(where: { $0[0] & 0x1f == 7 }), sps.count >= 4 else { return nil }
    let pps = units.filter { $0[0] & 0x1f == 8 }
    guard !pps.isEmpty else { return nil }
    func length(_ unit: [UInt8]) -> [UInt8] {
        [UInt8(truncatingIfNeeded: unit.count >> 8), UInt8(truncatingIfNeeded: unit.count)]
    }
    var record: [UInt8] = [1, sps[1], sps[2], sps[3], 0xff, 0xe1]
    record += length(sps) + sps
    record.append(UInt8(truncatingIfNeeded: pps.count))
    for unit in pps { record += length(unit) + unit }
    return record
}
