import Foundation

/// One field as it sits in the message: varints in `varint`, everything else as raw `bytes`.
public struct ProtoField: Equatable {
    public let number: Int32
    public let wireType: Int
    public let varint: Int64
    public let bytes: [UInt8]
    public init(_ number: Int32, _ wireType: Int, varint: Int64 = 0, bytes: [UInt8] = []) {
        self.number = number; self.wireType = wireType; self.varint = varint; self.bytes = bytes
    }
}

/// A message read in field order, so whatever an edit does not touch is written back as it was. Nil if malformed.
public func parseProto(_ data: [UInt8]) -> [ProtoField]? {
    var out: [ProtoField] = []
    var at = 0
    do {
        while at < data.count {
            let tag = try Wire.decodeVarint(data, at)
            at = tag.offset
            let number = Int32(truncatingIfNeeded: tag.value >> 3)
            let type = Int(tag.value & 7)
            if number <= 0 { return nil }
            switch type {
            case 0:
                let v = try Wire.decodeVarint(data, at)
                out.append(ProtoField(number, 0, varint: Int64(bitPattern: v.value)))
                at = v.offset
            case 1, 5:
                let size = type == 1 ? 8 : 4
                if at + size > data.count { return nil }
                out.append(ProtoField(number, type, bytes: Array(data[at..<(at + size)])))
                at += size
            case 2:
                let len = try Wire.decodeVarint(data, at)
                at = len.offset
                let n = Int64(bitPattern: len.value)
                if n < 0 || n > Int64(data.count - at) { return nil }
                let end = at + Int(n)
                out.append(ProtoField(number, 2, bytes: Array(data[at..<end])))
                at = end
            default:
                return nil
            }
        }
    } catch {
        return nil
    }
    return out
}

public func encodeProto(_ fields: [ProtoField]) -> [UInt8] {
    var out: [UInt8] = []
    for f in fields {
        out += try! Wire.encodeVarint((Int64(f.number) << 3) | Int64(f.wireType))
        switch f.wireType {
        case 0: out += Wire.encodeVarintUnsigned(f.varint)
        case 2: out += try! Wire.encodeVarint(Int64(f.bytes.count)); out += f.bytes
        default: out += f.bytes
        }
    }
    return out
}

/// The layout of an encoded setting: its messages and enums, from the mapping.
public struct ProtoSchema {
    public let root: String
    public let messages: [String: [ProtoFieldSpec]]
    public let enums: [String: [ControlOption]]
    /// Status the phone or the glasses keep; shown, not edited.
    public let readOnly: Bool
}

/// `type` is bool, int, enum, string or message; `ref` names the enum or message.
public struct ProtoFieldSpec: Equatable {
    public let number: Int
    public let label: String
    public let type: String
    public let ref: String?
    public let repeated: Bool
}

public func parseSchema(_ json: [String: Any]) throws -> ProtoSchema? {
    let o = JO(json)
    let root = o.optString("root")
    if root.isEmpty { return nil }
    guard let messages = o.optObject("messages") else { return nil }
    let enums = o.optObject("enums") ?? JO([:])
    var m: [String: [ProtoFieldSpec]] = [:]
    for name in messages.keys {
        m[name] = try messages.getArray(name).objects().map {
            ProtoFieldSpec(number: try $0.getInt("n"), label: try $0.getString("label"), type: try $0.getString("type"),
                           ref: $0.optString("ref").isEmpty ? nil : $0.optString("ref"), repeated: $0.optBoolean("repeated"))
        }
    }
    var e: [String: [ControlOption]] = [:]
    for name in enums.keys {
        e[name] = try enums.getArray(name).objects().map { ControlOption(value: try $0.getString("v"), label: try $0.getString("label")) }
    }
    return ProtoSchema(root: root, messages: m, enums: e, readOnly: o.optBoolean("read_only"))
}

// MARK: - Android org.json, as much as core/settings uses

struct JSONError: Error { let what: String }

/// A JSONObject read the way Android's org.json reads it: get* throws on a missing or mistyped value, opt* falls back.
struct JO {
    let raw: [String: Any]
    init(_ raw: [String: Any]) { self.raw = raw }

    var keys: [String] { Array(raw.keys) }
    func has(_ k: String) -> Bool { raw[k] != nil && !(raw[k] is NSNull) }

    // Android's JSON.toString: a String as it is, a number or boolean as its text, null (absent) otherwise.
    private static func text(_ v: Any?) -> String? {
        switch v {
        case nil, is NSNull: return nil
        case let s as String: return s
        case let n as NSNumber: return JO.numberText(n)
        default: return String(describing: v!)
        }
    }
    private static func numberText(_ n: NSNumber) -> String {
        let d = n.doubleValue
        if d == d.rounded(), abs(d) < 9.2e18, !String(describing: n).contains(".") { return String(Int64(d)) }
        return String(describing: d)
    }
    private static func number(_ v: Any?) -> Double? {
        switch v {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return kotlinToDouble(s)
        default: return nil
        }
    }

    func optString(_ k: String, _ fallback: String = "") -> String { JO.text(raw[k]) ?? fallback }
    func getString(_ k: String) throws -> String {
        guard let s = JO.text(raw[k]) else { throw JSONError(what: "JSONObject[\(k)] not found") }
        return s
    }
    func optBoolean(_ k: String) -> Bool {
        switch raw[k] {
        case let b as Bool: return b
        case let s as String: return s.lowercased() == "true"
        default: return false
        }
    }
    func getInt(_ k: String) throws -> Int {
        guard let d = JO.number(raw[k]) else { throw JSONError(what: "JSONObject[\(k)] is not a number") }
        return Int(Int32(truncatingIfNeeded: Int64(d)))
    }
    func getLong(_ k: String) throws -> Int64 {
        guard let d = JO.number(raw[k]) else { throw JSONError(what: "JSONObject[\(k)] is not a number") }
        if let n = raw[k] as? NSNumber, !(d.truncatingRemainder(dividingBy: 1) != 0) { return n.int64Value }
        return Int64(d)
    }
    func optInt(_ k: String, _ fallback: Int) -> Int { (try? getInt(k)) ?? fallback }
    func getDouble(_ k: String) throws -> Double {
        guard let d = JO.number(raw[k]) else { throw JSONError(what: "JSONObject[\(k)] is not a number") }
        return d
    }
    func optDouble(_ k: String, _ fallback: Double) -> Double { JO.number(raw[k]) ?? fallback }
    func optObject(_ k: String) -> JO? { (raw[k] as? [String: Any]).map(JO.init) }
    func getObject(_ k: String) throws -> JO {
        guard let o = optObject(k) else { throw JSONError(what: "JSONObject[\(k)] is not a JSONObject") }
        return o
    }
    func optArray(_ k: String) -> JA? { (raw[k] as? [Any]).map(JA.init) }
    func getArray(_ k: String) throws -> JA {
        guard let a = optArray(k) else { throw JSONError(what: "JSONObject[\(k)] is not a JSONArray") }
        return a
    }
}

struct JA {
    let raw: [Any]
    init(_ raw: [Any]) { self.raw = raw }
    var count: Int { raw.count }
    /// connection Json.kt's `objects()`: throws on an element that is not an object.
    func objects() throws -> [JO] {
        try raw.map { guard let o = $0 as? [String: Any] else { throw JSONError(what: "not a JSONObject") }; return JO(o) }
    }
    func getInt(_ i: Int) throws -> Int {
        switch raw[i] {
        case let n as NSNumber: return Int(Int32(truncatingIfNeeded: Int64(n.doubleValue)))
        case let s as String: guard let d = kotlinToDouble(s) else { fallthrough }; return Int(Int32(truncatingIfNeeded: Int64(d)))
        default: throw JSONError(what: "JSONArray[\(i)] is not a number")
        }
    }
}
