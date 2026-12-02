import Foundation

/// How a setting is shown and what it accepts, from the firmware and Meta app mapping in settings_ui.json.
public struct SettingSpec {
    public let key: String
    public let label: String
    public let note: String?
    public let group: String
    public let control: Control
    /// The key says "disabled" and the label is the positive form, so the switch shows the opposite.
    public let invert: Bool
    public let confidence: String
    /// Meta product ids the Meta app shows this on (nil: all), and ones it never does.
    public let products: Set<Int>?
    public let notProducts: Set<Int>

    /// Whether the Meta app offers this on `product`; anything goes while the product is unknown.
    public func offeredOn(_ product: Int?) -> Bool { offered(products, notProducts, product) }
}

private func offered(_ only: Set<Int>?, _ not: Set<Int>, _ product: Int?) -> Bool {
    guard let product else { return true }
    return !not.contains(product) && (only == nil || only!.contains(product))
}

/// `detail` is the Meta app's second line, such as "3K at 30fps" under "High resolution".
public struct ControlOption {
    public let value: String
    public let label: String
    public var hidden: Bool = false
    public var detail: String? = nil
    public var products: Set<Int>? = nil
    public var notProducts: Set<Int> = []
    public func offeredOn(_ product: Int?) -> Bool { offered(products, notProducts, product) }
}

/// One number packing several values: `width` bits from `shift`, named by `options` when wider than one bit.
public struct BitField {
    public let label: String
    public let shift: Int
    public let width: Int
    public let options: [ControlOption]
}

public enum Control {
    case toggle
    case choice([ControlOption])
    case range(min: Double, max: Double, step: Double, unit: String)
    /// An open count or size: no bounds exist beyond the optional min and max.
    case number(unit: String, min: Int64?, max: Int64?)
    case text(max: Int, what: String)
    /// A locale as the phone app writes it, en_GB.
    case locale
    /// An installed app's package, for role "sms" or "media", plus fixed extra values.
    case app(role: String, extra: [ControlOption])
    /// Phone numbers joined by the separator.
    case phoneList(separator: String)
    case bits([BitField])
    /// The continuous AI camera's JSON calendar: profiles of settings, and weekly windows that pick one.
    case schedule
    /// An encoded value with a known layout; the schema is the field map an editor is built from.
    case structured(format: String, schema: [String: Any])
    case readOnly
}

/// The display order of groups.
public let GROUPS = [
    "Glasses", "Sound", "Touch and gestures", "Camera", "Video and live", "Meta AI", "Live AI and translation",
    "Calls and messages", "Notifications", "Music and media", "Connectivity", "Health and fitness",
    "Accessibility", "Privacy and data", "Updates and system", "Display", "Neural band gestures",
    "Developer and tests",
]

/// settings_ui.json and settings.tsv, shipped as package resources.
enum SettingsResources {
    static func data(_ name: String, _ ext: String) -> Data? {
        Bundle.module.url(forResource: name, withExtension: ext).flatMap { try? Data(contentsOf: $0) }
    }
}

/// The specs in catalogue order, labels in `language` where the catalogue has one ("label_it"), else English.
public func loadSpecs(language: String = Locale.current.language.languageCode?.identifier ?? "en") -> [(String, SettingSpec)] {
    guard let data = SettingsResources.data("settings_ui", "json") else { return [] }
    return (try? parseSpecs(data, language: language)) ?? []
}

func parseSpecs(_ data: Data, language: String) throws -> [(String, SettingSpec)] {
    guard let array = try JSONSerialization.jsonObject(with: data) as? [Any] else { throw JSONError(what: "not an array") }
    var seen: [String: Int] = [:]
    var out: [(String, SettingSpec)] = []
    // associateBy: a repeated key keeps its first place and takes the last spec.
    for o in try JA(array).objects() {
        let s = try parseSpec(o, language)
        if let i = seen[s.key] { out[i] = (s.key, s) } else { seen[s.key] = out.count; out.append((s.key, s)) }
    }
    return out
}

private extension JO {
    func text(_ name: String, _ language: String) -> String? {
        let l = optString("\(name)_\(language)")
        if !l.isEmpty { return l }
        let e = optString(name)
        return e.isEmpty ? nil : e
    }
    func ids(_ name: String) throws -> Set<Int>? {
        guard let a = optArray(name) else { return nil }
        return Set(try (0..<a.count).map { try a.getInt($0) })
    }
}

private func parseOption(_ o: JO, _ l: String) throws -> ControlOption {
    guard let label = o.text("label", l) else { throw JSONError(what: "option without label") }
    return ControlOption(value: try o.getString("value"), label: label, hidden: o.optBoolean("hidden"), detail: o.text("detail", l),
                         products: try o.ids("products"), notProducts: try o.ids("not_products") ?? [])
}

private func parseSpec(_ o: JO, _ l: String) throws -> SettingSpec {
    guard let label = o.text("label", l) else { throw JSONError(what: "spec without label") }
    return SettingSpec(
        key: try o.getString("key"), label: label, note: o.text("note", l), group: try o.getString("group"),
        control: try parseControl(try o.getObject("control"), l), invert: o.optBoolean("invert"),
        confidence: o.optString("confidence", "low"), products: try o.ids("products"), notProducts: try o.ids("not_products") ?? [])
}

private func parseControl(_ c: JO, _ l: String) throws -> Control {
    switch try c.getString("type") {
    case "toggle": return .toggle
    case "choice": return .choice(try c.getArray("options").objects().map { try parseOption($0, l) })
    case "range": return .range(min: try c.getDouble("min"), max: try c.getDouble("max"), step: c.optDouble("step", 1.0), unit: c.optString("unit"))
    case "number": return .number(unit: c.optString("unit"), min: c.has("min") ? try c.getLong("min") : nil, max: c.has("max") ? try c.getLong("max") : nil)
    case "text": return .text(max: c.optInt("max", 100), what: c.optString("what"))
    case "locale": return .locale
    case "app": return .app(role: c.optString("role"), extra: try c.optArray("extra")?.objects().map { try parseOption($0, l) } ?? [])
    case "phone_list": return .phoneList(separator: c.optString("separator", ","))
    case "bits":
        return .bits(try c.getArray("fields").objects().map { f in
            guard let label = f.text("label", l) else { throw JSONError(what: "bit field without label") }
            return BitField(label: label, shift: try f.getInt("shift"), width: f.optInt("width", 1),
                            options: try f.optArray("options")?.objects().map { try parseOption($0, l) } ?? [])
        })
    case "schedule": return .schedule
    case "structured": return .structured(format: try c.getString("format"), schema: c.optObject("schema")?.raw ?? [:])
    default: return .readOnly
    }
}

/// The phone's words for a switch's two states and for no value.
public struct DisplayWords {
    public let on: String
    public let off: String
    public let notSet: String
    public init(on: String, off: String, notSet: String) { self.on = on; self.off = off; self.notSet = notSet }
}

extension SettingSpec {
    /// The value as a person reads it: the option's name, or a number with its unit.
    public func display(_ value: String, _ words: DisplayWords) -> String {
        let v = kotlinTrim(value)
        func orNotSet(_ s: String) -> String { s.isEmpty ? words.notSet : s }
        switch control {
        case .toggle: return asBool(v) != invert ? words.on : words.off
        // A short spec line ("3K at 30fps") says more than its title ("High resolution").
        case let .choice(options):
            if let o = options.first(where: { $0.value == v }) {
                if let d = o.detail, d.utf16.count <= 24 { return d }
                return o.label
            }
            return orNotSet(v)
        case let .range(_, _, _, unit), let .number(unit, _, _):
            return kotlinToDouble(v).map { number($0) + unitSuffix(unit) } ?? v
        case .locale: return v.isEmpty ? words.notSet : localeDisplayName(v)
        case let .app(_, extra): return extra.first(where: { $0.value == v })?.label ?? orNotSet(v)
        case let .phoneList(separator):
            let parts = v.components(separatedBy: separator).map(kotlinTrim).filter { !$0.isEmpty }
            return orNotSet(parts.joined(separator: ", "))
        default: return orNotSet(v)
        }
    }
}

/// Kotlin's `"%.2f".format(Locale.ROOT, x)`: Java rounds the shortest decimal form half up (1.005 gives 1.01),
/// then the trailing zeros and point go. Whole numbers below 1e15 print as longs.
public func number(_ x: Double) -> String {
    if x == x.rounded(.down) && abs(x) < 1e15 { return String(Int64(x)) }
    var s = javaFixed2(x)
    while s.hasSuffix("0") { s.removeLast() }
    while s.hasSuffix(".") { s.removeLast() }
    return s
}

/// Java's `%.2f`.
func javaFixed2(_ x: Double) -> String {
    if x.isNaN { return "NaN" }
    if x.isInfinite { return x < 0 ? "-Infinity" : "Infinity" }
    let negative = x.sign == .minus
    // Shortest round-trip digits and decimal exponent: d1 d2 ... dn x 10^(e - n).
    var desc = "\(abs(x))"
    var exp10 = 0
    if let e = desc.firstIndex(where: { $0 == "e" || $0 == "E" }) {
        exp10 = Int(desc[desc.index(after: e)...])!
        desc = String(desc[..<e])
    }
    var digits = desc.replacingOccurrences(of: ".", with: "")
    let intLen = (desc.firstIndex(of: ".").map { desc.distance(from: desc.startIndex, to: $0) } ?? desc.count) + exp10
    // Point after `intLen` digits; pad so there are at least two decimals and one integer digit.
    var point = intLen
    if point <= 0 { digits = String(repeating: "0", count: 1 - point) + digits; point = 1 }
    if digits.count < point + 3 { digits += String(repeating: "0", count: point + 3 - digits.count) }
    var d = Array(digits.prefix(point + 2)).map { Int($0.asciiValue! - 48) }
    let rest = digits.dropFirst(point + 2)
    if let first = rest.first, first >= "5" {
        var i = d.count - 1
        while i >= 0 { d[i] += 1; if d[i] == 10 { d[i] = 0; i -= 1 } else { break } }
        if i < 0 { d.insert(1, at: 0); point += 1 }
    }
    var intPart = d.prefix(point).map(String.init).joined()
    while intPart.count > 1 && intPart.hasPrefix("0") { intPart.removeFirst() }
    let frac = d.suffix(2).map(String.init).joined()
    return (negative ? "-" : "") + intPart + "." + frac
}

public func unitSuffix(_ unit: String) -> String {
    switch unit {
    case "", "count": return ""
    case "%": return "%"
    default: return " \(unit)"
    }
}

// MARK: - Locales, as java.util.Locale reads and names them

/// A locale tag as Java's `Locale.forLanguageTag` keeps it: language, script, region (the parts the name shows).
public struct JavaLocale: Equatable {
    public var language = ""
    public var script = ""
    public var region = ""
    public var variants: [String] = []
}

/// "en_GB" or "en-GB" as Java's Locale.forLanguageTag reads it: well-formed subtags up to the first that is not.
public func localeOf(_ tag: String) -> JavaLocale {
    var u = Array(tag.utf16)
    while let f = u.first, f <= 0x20 { u.removeFirst() }
    while let l = u.last, l <= 0x20 { u.removeLast() }
    let parts = String(decoding: u, as: UTF16.self).replacingOccurrences(of: "_", with: "-").components(separatedBy: "-")
    func alpha(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy { $0.isASCII && $0.isLetter } }
    func digit(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy { $0.isASCII && $0.isNumber } }
    func alnum(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }
    var l = JavaLocale()
    var i = 0
    guard i < parts.count, alpha(parts[i]), (2...8).contains(parts[i].count) else { return l }
    l.language = parts[i].lowercased(); i += 1
    // extlang: up to three 3-letter subtags after a 2-3 letter language (Java folds the first into the language).
    var ext = 0
    while l.language.count <= 3, i < parts.count, ext < 3, alpha(parts[i]), parts[i].count == 3 {
        if ext == 0 { l.language = parts[i].lowercased() }
        i += 1; ext += 1
    }
    if i < parts.count, alpha(parts[i]), parts[i].count == 4 {
        l.script = parts[i].prefix(1).uppercased() + parts[i].dropFirst().lowercased(); i += 1
    }
    if i < parts.count, (alpha(parts[i]) && parts[i].count == 2) || (digit(parts[i]) && parts[i].count == 3) {
        l.region = parts[i].uppercased(); i += 1
    }
    while i < parts.count, alnum(parts[i]), (5...8).contains(parts[i].count) || (parts[i].count == 4 && parts[i].first!.isNumber) {
        l.variants.append(parts[i]); i += 1
    }
    return l
}

/// Java's `Locale.getDisplayName()` in English: the language's name, then script, region and variants in brackets.
public func localeDisplayName(_ tag: String) -> String {
    let l = localeOf(tag)
    let en = Locale(identifier: "en_US")
    func name(_ code: String, _ f: (String) -> String?) -> String { code.isEmpty ? "" : (f(code) ?? code) }
    let language = name(l.language) { en.localizedString(forLanguageCode: $0) }
    // ICU gives the stand-alone script name ("Traditional Han"); Java's names in a locale take CLDR's short form.
    let shortScripts = ["Hans": "Simplified", "Hant": "Traditional"]
    let qualifiers = [name(l.script) { shortScripts[$0] ?? en.localizedString(forScriptCode: $0) }, name(l.region) { en.localizedString(forRegionCode: $0) }]
        .filter { !$0.isEmpty } + l.variants
    if language.isEmpty {
        guard let first = qualifiers.first else { return "" }
        let more = qualifiers.dropFirst()
        return more.isEmpty ? first : "\(first) (\(more.joined(separator: ", ")))"
    }
    return qualifiers.isEmpty ? language : "\(language) (\(qualifiers.joined(separator: ", ")))"
}

/// A locale the way the phone app writes it: language, underscore, country.
public func localeValue(language: String, country: String) -> String { country.isEmpty ? language : "\(language)_\(country)" }
