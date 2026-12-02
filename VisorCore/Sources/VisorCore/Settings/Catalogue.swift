import Foundation

/// svc31, smartglasses_settings: write-only. Its ack is always SUCCESS, so a write is checked by reading back.
public let SVC_SETTINGS = 31

public enum Kind: String { case BOOL, INT, STR, FLOAT, OTHER }

/// One setting from the tables: svc31 field number, kind, firmware default and RLDrive namespace.
public struct SettingInfo: Equatable {
    public let key: String
    public let field: Int?
    public let kind: Kind
    public let `default`: String?
    public let namespace: String?
    /// This firmware's settingsservice names it.
    public let parsed: Bool

    /// No svc31 field, or one this firmware acks and drops: written into RLDrive, where every key lives.
    public var viaDrive: Bool { field == nil || !parsed }
    /// The RLDrive namespace a write goes to: the schema's, else the one the glasses file unknown keys under.
    public var driveNamespace: String { namespace ?? "individual_device_settings" }
    public var writable: Bool { [.BOOL, .INT, .STR, .FLOAT].contains(kind) && !PROTECTED.contains(key) }
}

// The one key Visor never writes: the skin-temperature controller uses it to shut hot glasses down.
private let PROTECTED: Set<String> = ["sg_disable_thermal_shutdown"]

/// Visor will not write `key`.
public func isProtected(_ key: String) -> Bool { PROTECTED.contains(key) }

/// True when the stored text `have` means the same as `want`. RLDrive keeps every value as text.
public func same(_ kind: Kind?, _ have: String?, _ want: String) -> Bool {
    guard let have else { return false }
    switch kind {
    case .BOOL: return asBool(have) == asBool(want)
    case .INT: return kotlinToLong(kotlinTrim(have)) == kotlinToLong(kotlinTrim(want))
    case .FLOAT: return kotlinToDouble(kotlinTrim(have)) == kotlinToDouble(kotlinTrim(want))
    default: return have == want
    }
}

public func asBool(_ text: String?) -> Bool {
    guard let text else { return false }
    let t = kotlinTrim(text).lowercased()
    return t == "true" || t == "1"
}

/// SettingsSyncData with one field: the setting's number, and its value as the app encodes it.
public func encodeWrite(_ info: SettingInfo, _ value: String) -> [UInt8]? {
    guard let field = info.field else { return nil }
    switch info.kind {
    case .BOOL: return try? Wire.fieldVarint(field, asBool(value) ? 1 : 0)
    // Unsigned, so a negative int goes out as protobuf's ten-byte two's complement.
    case .INT: return kotlinToLong(kotlinTrim(value)).flatMap { try? Wire.fieldVarintUnsigned(field, $0) }
    case .STR: return try? Wire.fieldString(field, value)
    // SettingsSyncData keeps these as double: fixed64, wire type 1.
    case .FLOAT: return kotlinToDouble(kotlinTrim(value)).flatMap { try? Wire.fieldDouble(field, $0) }
    case .OTHER: return nil
    }
}

/// settings.tsv in file order: key, svc31 field, kind, default, namespace, parsed.
public func loadCatalogue() -> [(String, SettingInfo)] {
    guard let data = SettingsResources.data("settings", "tsv") else { return [] }
    return parseCatalogue(String(decoding: data, as: UTF8.self))
}

func parseCatalogue(_ text: String) -> [(String, SettingInfo)] {
    var out: [(String, SettingInfo)] = []
    var seen: [String: Int] = [:]
    // useLines splits on \n, \r\n and \r.
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
    for line in lines where !kotlinIsBlank(line) && !line.hasPrefix("#") {
        let c = line.components(separatedBy: "\t")
        let namespace = c[4].isEmpty ? nil : c[4]
        let kind: Kind
        switch c[2] { case "bool": kind = .BOOL; case "int": kind = .INT; case "str": kind = .STR; case "float": kind = .FLOAT; default: kind = .OTHER }
        let info = SettingInfo(
            key: c[0], field: kotlinToLong(c[1]).flatMap { Int32(exactly: $0) }.map(Int.init), kind: kind,
            // No schema means no default, which is different from an empty one.
            default: namespace == nil ? nil : c[3], namespace: namespace, parsed: c[5] == "1")
        if let i = seen[info.key] { out[i] = (info.key, info) } else { seen[info.key] = out.count; out.append((info.key, info)) }
    }
    return out
}
