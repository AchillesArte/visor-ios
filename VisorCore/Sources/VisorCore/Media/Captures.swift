import Foundation

public struct CaptureAsset: Equatable {
    public let id: String
    public let typeCode, size: Int64
    public var kind: Int { Int(typeCode & 255) }
    public var delivered: Bool { typeCode & 0x100000 != 0 }
    public func asDelivered() -> Self { .init(id: id, typeCode: typeCode | 0x100000, size: size) }
}

public enum CaptureType: String { case photo, live, video, other }

public struct Capture {
    public let handle: String
    public let kindCode: Int64
    public let assets: [CaptureAsset]
    public let timestampNs: Int64
    public let landscape: Bool
    public let steadiness: Int
    private var stills: [CaptureAsset] { assets.filter { $0.kind == 2 }.sorted { $0.size < $1.size } }
    // Kotlin maxByOrNull picks the first largest asset; stills.last picks the last tie.
    private var video: CaptureAsset? {
        assets.filter { $0.kind == 1 }.reduce(nil as CaptureAsset?) { a, b in
            if let a, a.size >= b.size { return a }
            return b
        }
    }
    public var still: CaptureAsset? { kindCode != 3074 && stills.count >= 2 ? stills.last : nil }
    public var type: CaptureType {
        if kindCode == 3074 { return .video }
        if still != nil { return video == nil ? .photo : .live }
        return video == nil ? .other : .video
    }
    public var isVideo: Bool { type == .video }
    public var isMedia: Bool { type != .other }
    public var main: CaptureAsset? { isVideo ? video : still }
    public var motion: CaptureAsset? { type == .live ? video : nil }
    public var imu: CaptureAsset? { assets.first { $0.kind == 3 } }
    public var frames: CaptureAsset? { assets.first { $0.kind == 4 } }
    public var wanted: [CaptureAsset] { isMedia ? [main,motion,imu,frames].compactMap { $0 } : [] }
    public var preview: CaptureAsset? { stills.first }
    public var isNew: Bool { main?.delivered == false }
    public var takenAtMillis: Int64? {
        let millis = timestampNs/1_000_000
        return (1_577_836_800_000...4_102_444_800_000).contains(millis) ? millis : nil
    }
}

public enum CaptureService {
    public static let id = 18, capture = 6, listDone = 2, deleteOK = 4, deleteFail = 5,
                      assetGone = 0x85, linkChangeOK = 0x87, captureGone = 0x82
    public static func enumerate(_ connection: DataXConnection) async throws {
        try await connection.sendOnService(id, 1, [])
    }
    public static func requestCapture(_ connection: DataXConnection, handle: String, linkType: Int = 1) async throws {
        try await connection.sendOnService(id, 0x86, Array((handle + ":" + String(linkType)).utf8))
    }
    public static func requestAsset(_ connection: DataXConnection, handle: String, assetId: String) async throws {
        try await connection.sendOnService(id, 0x83, Array((handle + ":" + assetId).utf8))
    }
    public static func deleteCapture(_ connection: DataXConnection, handle: String) async throws {
        try await connection.sendOnService(id, 3, Array(handle.utf8))
    }
}

private struct CaptureTable {
    let b: [UInt8]
    func fits(_ p: Int, _ n: Int) -> Bool { p >= 0 && p <= b.count && n <= b.count-p }
    func u16(_ p: Int) -> Int { Int(b[p]) | Int(b[p+1])<<8 }
    func u32(_ p: Int) -> Int { u16(p) | u16(p+2)<<16 }
    func vtable(_ p: Int) -> (Int,Int)? {
        guard fits(p,4) else { return nil }
        let vt = p-Int(Int32(bitPattern: UInt32(u32(p))))
        guard fits(vt,4) else { return nil }
        let n = u16(vt), size = u16(vt+2)
        guard n >= 4, n.isMultiple(of: 2), fits(vt,n), size >= 4, fits(p,size) else { return nil }
        return (vt,n)
    }
    func field(_ p: Int, _ slot: Int) -> Int? {
        guard let (vt,n) = vtable(p), slot+2 <= n else { return nil }
        let off = u16(vt+slot)
        return off != 0 && fits(p+off,0) ? p+off : nil
    }
    func target(_ p: Int?) -> Int? {
        guard let p, fits(p,4) else { return nil }
        let t = p+u32(p)
        return fits(t,4) ? t : nil
    }
    func string(_ pos: Int?) -> String? {
        guard let p = target(pos) else { return nil }
        let n = u32(p)
        guard n > 0, n <= 8192, fits(p+4,n+1), b[p+4+n] == 0 else { return nil }
        return String(bytes: b[(p+4)..<(p+4+n)], encoding: .utf8)
    }
    func tables(_ pos: Int?) -> [Int] {
        guard let p = target(pos) else { return [] }
        let n = u32(p)
        guard n <= 4096, fits(p+4,n*4) else { return [] }
        var result = [Int]()
        for k in 0..<n {
            guard let t = target(p+4+k*4), vtable(t) != nil else { return [] }
            result.append(t)
        }
        return result
    }
    func byte(_ pos: Int?) -> Int { pos.flatMap { fits($0,1) ? Int(b[$0]) : nil } ?? 0 }
    func number(_ pos: Int?, wide: Bool = false) -> Int64 {
        guard let p = pos, fits(p,4) else { return 0 }
        let low = Int64(u32(p))
        return wide && fits(p,8) ? low | (Int64(u32(p+4))<<32) : low
    }
}

public func parseCapture(_ payload: [UInt8]) -> Capture? {
    guard payload.count >= 4 else { return nil }
    let f = CaptureTable(b: payload)
    let root = f.u32(0)
    guard let info = f.target(f.field(root,4)), let handle = f.string(f.field(info,4)) else { return nil }
    let assets = f.tables(f.field(info,10)).compactMap { t -> CaptureAsset? in
        guard let id = f.string(f.field(t,4)) else { return nil }
        return CaptureAsset(id: id,typeCode: f.number(f.field(t,6)),size: f.number(f.field(t,12)))
    }
    let meta = f.target(f.field(info,12))
    let video = meta.flatMap { f.target(f.field($0,32)) }
    return Capture(handle: handle,kindCode: f.number(f.field(info,8)),assets: assets,
                   timestampNs: f.number(meta.flatMap { f.field($0,4) },wide: true),
                   landscape: f.byte(meta.flatMap { f.field($0,34) }) == 1,
                   steadiness: f.byte(video.flatMap { f.field($0,4) }))
}
