import Foundation

// svc33, RLDrive: the replicated store the glasses keep their settings in.
public let SVC_RLDRIVE = 33
public let MT_SYNC_MESSAGE = 1

private let TYPE_SYNC_MESSAGE: Int64 = 1
private let TYPE_CHUNKED_SYNC_MESSAGE: Int64 = 5
private let API_VERSION: Int64 = 1

public let TYPE_KV = "kv"
private let ALL_TYPES = [TYPE_KV, "sync_metadata", "media"]

/// Our writer id, shaped like the glasses' own (a uuid). Reads claim it at version 0; writes count it up.
public let LOCAL_WRITER = "5f1c0de0-7615-4a0e-9d1e-000000000001"

/// Writer id to version, in Kotlin's map order.
public typealias WriterVersions = KMap<Int64>

/// Per object type: a LinkedHashMap when we build it, a HashMap when decodeSync does.
public protocol VersionsLike {
    var typeKeys: [String] { get }
    func writers(_ type: String) -> WriterVersions?
}
extension KMap: VersionsLike where V == WriterVersions {
    public var typeKeys: [String] { keys }
    public func writers(_ type: String) -> WriterVersions? { self[type] }
}
extension JHashMap: VersionsLike where V == WriterVersions {
    public var typeKeys: [String] { keys }
    public func writers(_ type: String) -> WriterVersions? { self[type] }
}

/// An object to hand the glasses as another replica of a namespace would: `data` is the type's own encoding.
public struct PushObject: Equatable {
    public let uri: String
    public let type: String
    public let data: [UInt8]
    public let deleted: Bool
    public init(_ uri: String, _ type: String, _ data: [UInt8], deleted: Bool = false) {
        self.uri = uri; self.type = type; self.data = data; self.deleted = deleted
    }
}

/// `raw` is the whole InternalObject as it came, for looking at what this code does not decode.
public struct DriveObject: Equatable {
    public let uri: String
    public let type: String
    public let data: String
    public let deleted: Bool
    public let raw: [UInt8]
    public let bytes: [UInt8]
}

public struct SyncReply {
    public let namespace: String
    public let round: Int64
    public let terminated: Bool
    public let requestId: String
    public let versions: JHashMap<WriterVersions>
    public let objects: [DriveObject]
    /// The use case tag of a sync the sender started.
    public let usecaseTag: String
}

private func distinct(_ xs: [String]) -> [String] {
    var seen = Set<String>(); return xs.filter { seen.insert($0).inserted }
}

/// One SYNC_MESSAGE. We claim `known` (their writers at the versions last seen) plus ourselves at 0: nothing known
/// asks for everything, the versions from last time ask for what changed since. Throws where Kotlin's Wire refuses a
/// negative version (a counter past Long.MAX_VALUE).
public func buildSync(
    _ namespace: String, _ requestId: String, _ round: Int64,
    known: VersionsLike = KMap<WriterVersions>(),
    types: [String]? = nil,
    objects: [PushObject] = [],
    terminated: Bool = false,
    usecaseTag: String = ""
) throws -> [UInt8] {
    let types = types ?? distinct(ALL_TYPES + known.typeKeys)
    var sync: [UInt8] = []
    for type in distinct(types + objects.map(\.type)) {
        let theirs = known.writers(type) ?? WriterVersions()
        let base = theirs[LOCAL_WRITER] ?? 0
        let mine = round == 0 ? [] : objects.filter { $0.type == type }
        // Each object we add is one step of our writer's counter.
        let own = base &+ Int64(mine.count)
        let writers = theirs.plus(LOCAL_WRITER, round == 0 ? 0 : own)
        var typeData: [UInt8] = []
        for (writer, version) in writers.entries {
            typeData += try Wire.fieldBytes(11, Wire.fieldString(1, writer) + Wire.fieldVarint(2, version))
        }
        typeData += try Wire.fieldString(12, type)
        for (i, o) in mine.enumerated() {
            let obj = try Wire.fieldString(1, o.uri) + Wire.fieldString(2, o.type) + Wire.fieldBytes(3, o.data) +
                (o.deleted ? Wire.fieldVarint(8, 1) : [])
            let version = try Wire.fieldString(1, LOCAL_WRITER) + Wire.fieldVarint(2, base &+ Int64(i) &+ 1)
            typeData += try Wire.fieldBytes(13, Wire.fieldBytes(6, obj) + Wire.fieldBytes(7, version))
        }
        sync += try Wire.fieldBytes(16, typeData)
    }
    sync += try Wire.fieldVarint(17, round) +
        Wire.fieldString(18, requestId) +
        Wire.fieldVarint(19, API_VERSION) +
        Wire.fieldString(20, namespace) +
        Wire.fieldString(21, LOCAL_WRITER) +
        (terminated ? Wire.fieldVarint(22, 1) : []) +
        (usecaseTag.isEmpty ? [] : Wire.fieldString(31, usecaseTag))
    return try Wire.fieldVarint(1, TYPE_SYNC_MESSAGE) + Wire.fieldBytes(2, sync) + Wire.fieldString(6, namespace)
}

/// `message` as the glasses send theirs: whole up to a kilobyte of SyncMessage, beyond that CHUNKED_SYNC_MESSAGE
/// slices tied by an id (`newId`, a random UUID in production) and counted from 0.
public func chunks(_ message: [UInt8], max: Int = 1024, newId: () -> String = { UUID().uuidString.lowercased() }) throws -> [[UInt8]] {
    let outer = try Wire.parse(message)
    let data = outer.bytes(2)
    if data.count <= max { return [message] }
    let id = newId()
    let slices = stride(from: 0, to: data.count, by: max).map { Array(data[$0..<Swift.min($0 + max, data.count)]) }
    return try slices.enumerated().map { i, slice in
        try Wire.fieldVarint(1, TYPE_CHUNKED_SYNC_MESSAGE) + Wire.fieldBytes(2, slice) + Wire.fieldString(5, id) +
            Wire.fieldBytes(6, outer.bytes(6)) + Wire.fieldVarint(7, Int64(slices.count)) + Wire.fieldVarint(8, Int64(i))
    }
}

private func text(_ b: [UInt8]) -> String { kotlinDecodeToString(b) }

public func decodeSync(_ payload: [UInt8]) throws -> SyncReply {
    let outer = try Wire.parse(payload)
    let sync = try Wire.parse(outer.bytes(2))
    var versions = JHashMap<WriterVersions>()
    var objects: [DriveObject] = []
    for blob in sync.repeatedBytes(16) {
        let typeData = try Wire.parse(blob)
        let type = text(typeData.bytes(12))
        var writers = WriterVersions()
        for e in try typeData.repeatedBytes(11).map(Wire.parse) { writers[text(e.bytes(1))] = e.varint(2) }
        versions[type] = writers
        for inner in typeData.repeatedBytes(13) {
            let obj = try Wire.parse(Wire.parse(inner).bytes(6))
            if !obj.has(1) { continue }
            objects.append(DriveObject(uri: text(obj.bytes(1)), type: text(obj.bytes(2)), data: text(obj.bytes(3)),
                                       deleted: obj.varint(8) != 0, raw: inner, bytes: obj.bytes(3)))
        }
    }
    let ns = text(outer.bytes(6))
    return SyncReply(
        namespace: ns.isEmpty ? text(sync.bytes(20)) : ns,
        round: sync.varint(17),
        terminated: sync.varint(22) != 0,
        requestId: text(sync.bytes(18)),
        versions: versions,
        objects: objects,
        usecaseTag: text(sync.bytes(31))
    )
}

/// RlDriveResponder's reassembly: a reply over about a kilobyte comes as CHUNKED_SYNC_MESSAGE slices of one
/// serialized SyncMessage, tied by field 5 and counted in 7 and 8. Returns the whole message, or nil while parts are
/// missing. Not thread-safe, like Kotlin's HashMap; the responder calls it from one channel.
public final class RlDriveAssembler {
    private var parts: [String: [Int64: [UInt8]]] = [:]
    public init() {}

    public func assemble(_ payload: [UInt8]) throws -> [UInt8]? {
        let f = try Wire.parse(payload)
        let total = f.varint(7)
        if f.varint(1) != TYPE_CHUNKED_SYNC_MESSAGE || total <= 1 { return payload }
        let id = text(f.bytes(5))
        var chunks = parts[id] ?? [:]
        chunks[f.varint(8)] = f.bytes(2)
        parts[id] = chunks
        if Int64(chunks.count) < total { return nil }
        parts[id] = nil
        let data = chunks.keys.sorted().flatMap { chunks[$0]! }
        return try Wire.fieldVarint(1, TYPE_SYNC_MESSAGE) + Wire.fieldBytes(2, data) + Wire.fieldBytes(6, f.bytes(6))
    }
}
