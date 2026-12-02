import Foundation

// Port of BloksClient.kt: Meta AI's Bloks GraphQL queries (screen, action, component), signed with the
// app's logged-out token.

/// java.net.URLEncoder.encode(s, "UTF-8"): [A-Za-z0-9.*_-] kept, space to '+', every other UTF-8 byte as %XX
/// (upper case). A lone surrogate encodes as '?' (the encoder's replacement), so "%3F".
func javaUrlEncode(_ s: String) -> String {
    var out = ""
    var bytes: [UInt8] = []
    let units = Array(s.utf16)
    var i = 0
    func flush() {
        for b in bytes { out += "%" + String(format: "%02X", b) }
        bytes.removeAll()
    }
    while i < units.count {
        let u = units[i]
        if (u >= 0x61 && u <= 0x7A) || (u >= 0x41 && u <= 0x5A) || (u >= 0x30 && u <= 0x39) || u == 0x2E || u == 0x2D || u == 0x2A || u == 0x5F {
            flush(); out.unicodeScalars.append(Unicode.Scalar(u)!); i += 1
        } else if u == 0x20 {
            flush(); out += "+"; i += 1
        } else {
            let scalar: Unicode.Scalar
            if UTF16.isLeadSurrogate(u), i + 1 < units.count, UTF16.isTrailSurrogate(units[i + 1]) {
                scalar = Unicode.Scalar(0x10000 + ((UInt32(u) - 0xD800) << 10) + (UInt32(units[i + 1]) - 0xDC00))!
                i += 2
            } else if UTF16.isLeadSurrogate(u) || UTF16.isTrailSurrogate(u) {
                scalar = "?"; i += 1
            } else {
                scalar = Unicode.Scalar(u)!; i += 1
            }
            bytes += Array(String(scalar).utf8)
        }
    }
    flush()
    return out
}

/// kotlinx.serialization JsonElement.toString(): no spaces; strings quoted with `"` `\\` and control characters escaped.
indirect enum KxJson {
    case string(String), int(Int64), float(Float), bool(Bool), null
    case object([(String, KxJson)])

    var text: String {
        switch self {
        case .string(let s): return KxJson.quote(s)
        case .int(let i): return String(i)
        case .float(let f): return javaFloatToString(f)
        case .bool(let b): return b ? "true" : "false"
        case .null: return "null"
        case .object(let kv): return "{" + kv.map { KxJson.quote($0.0) + ":" + $0.1.text }.joined(separator: ",") + "}"
        }
    }

    /// kotlinx printQuoted: \" \\ \b \t \n \f \r, other controls as \u00XX (lower-case hex); everything else as is.
    static func quote(_ s: String) -> String {
        var out: [UInt16] = [0x22]
        for u in s.utf16 {
            switch u {
            case 0x22: out += [0x5C, 0x22]
            case 0x5C: out += [0x5C, 0x5C]
            case 0x08: out += [0x5C, 0x62]
            case 0x09: out += [0x5C, 0x74]
            case 0x0A: out += [0x5C, 0x6E]
            case 0x0C: out += [0x5C, 0x66]
            case 0x0D: out += [0x5C, 0x72]
            case 0..<0x20: out += Array(String(format: "\\u%04x", u).utf16)
            default: out.append(u)
            }
        }
        out.append(0x22)
        return String(decoding: out, as: UTF16.self)
    }
}

/// Java Float.toString via the JDK 19+ shortest-digit rules, which javaDoubleToString implements for doubles:
/// the shortest float digits, formatted the same way. (Checked against the session vectors' pixel_ratio, 3.0.)
func javaFloatToString(_ f: Float) -> String {
    // Swift's Float description gives the shortest digits that round-trip a Float; reformat like Double.toString.
    if f.isNaN { return "NaN" }
    if f.isInfinite { return f < 0 ? "-Infinity" : "Infinity" }
    return javaDoubleToString(Double(f.description)!)
}

extension Bloks {
    public final class BloksClient {
        private enum Kind {
            case screen, action, component
            var doc: String {
                switch self {
                case .screen: return "6165507603411378493763367459"
                case .action: return "25388939413601934797287790300"
                case .component: return "26656874278801481548161588323"
                }
            }
            var queryName: String {
                switch self {
                case .screen: return "FrlBloksAppRootQuery"
                case .action: return "FrlBloksAsyncActionQuery"
                case .component: return "FrlBloksAsyncComponentQuery"
                }
            }
        }

        private static let ENDPOINT = "https://meta.graph.meta.com/graphql"
        /// The pixel ratio the screen query declares; px sizes in its answers are at this scale.
        static let PIXEL_RATIO: Float = 3
        // The Bloks runtime version of Meta AI 294; the server shapes its scripts to it.
        private static let VERSIONING_ID = "563d6e0947a986c84a526eed86f47bc9f456d52f386d4757475b045e577e0541"

        private let token: String
        private let locale: String
        private let androidRelease: String
        private let apiLevel: Int32
        private let http: HttpPost

        public init(token: String, locale: String, androidRelease: String, apiLevel: Int32, http: any HttpPost = URLSessionHttpPost.shared) {
            self.token = token; self.locale = locale; self.androidRelease = androidRelease; self.apiLevel = apiLevel; self.http = http
        }

        public convenience init(locale: String, androidRelease: String, apiLevel: Int32,
                                credentials: MetaAppCredentials = .init(), http: any HttpPost = URLSessionHttpPost.shared) {
            self.init(token: credentials.frl, locale: locale, androidRelease: androidRelease, apiLevel: apiLevel, http: http)
        }

        private var userAgent: String {
            "Dalvik/2.1.0 (Linux; U; Android \(androidRelease)) [FBAN/Stella;FBAV/294.1.0.25.165;FBSN/Android;FBSV/\(androidRelease);FBLC/en_US]"
        }

        public func screen(_ appId: String, _ params: String) throws -> Payload { try Payload.parse(try query(.screen, appId, params)) }

        public func action(_ appId: String, _ params: String) throws -> Payload { try Payload.parse(try query(.action, appId, params)) }

        /// An async component query (screen.Open, component_queries): its first component's payload.
        public func component(_ appId: String, _ params: String) throws -> Payload {
            // Kotlin: `.jsonObject` / `.jsonArray` / `.jsonPrimitive` throw IllegalArgumentException on a wrong kind;
            // `?.` chains give null for a missing key, which becomes the BloksException.
            let bundle = try KxAccess.object(try KJson.parse(try query(.component, appId, params)))
            guard let responses = try bundle["component_query_responses"].map(KxAccess.array), let first = responses.first
            else { throw Failure("\(appId) answered no component_query_responses") }
            let response = try KxAccess.object(first)
            guard let inner = try response["payload"].map(KxAccess.content)
            else { throw Failure("\(appId) answered no component payload") }
            let innerObj = try KxAccess.object(try KJson.parse(inner))
            guard let comps = try innerObj["components"].map(KxAccess.array), let c0 = comps.first,
                  let payload = try KxAccess.object(c0)["payload"].map(KxAccess.object)
            else { throw Failure("\(appId) answered no components") }
            return try Payload.of(payload)
        }

        private func query(_ kind: Kind, _ appId: String, _ params: String) throws -> String {
            if token.isEmpty { throw Failure("This build has no Meta app token. Set VISOR_META_FRL_TOKEN in the environment.") }
            var ctx: [(String, KxJson)] = [
                ("is_flipper_enabled", .bool(false)),
                ("debug_tooling_metadata_token", .null),
                ("android_device_performance_class", .null),
                ("android_os_api_level", .int(Int64(apiLevel))),
                ("gpu_memory_mb", .int(4096)),
            ]
            if kind == .screen { ctx.append(("pixel_ratio", .float(Self.PIXEL_RATIO))) }
            let variables = KxJson.object([
                ("params", .object([("app_id", .string(appId)), ("bloks_versioning_id", .string(Self.VERSIONING_ID)), ("params", .string(params))])),
                ("bk_context", .object(ctx)),
            ])
            let name = "\(kind.queryName)-\(appId)"
            let body = [
                ("method", "post"), ("format", "json"), ("server_timestamps", "true"), ("locale", locale),
                ("fb_api_req_friendly_name", name), ("client_doc_id", kind.doc), ("variables", variables.text),
            ].map { "\($0.0)=\(javaUrlEncode($0.1))" }.joined(separator: "&")
            var headers = KMap<String>()
            headers["Authorization"] = "OAuth \(token)"
            headers["Content-Type"] = "application/x-www-form-urlencoded"
            headers["User-Agent"] = userAgent
            headers["X-FB-Friendly-Name"] = name
            let reply = try http.post(url: "\(Self.ENDPOINT)?locale=\(javaUrlEncode(locale))", headers: headers, body: Array(body.utf8))
            let text = kotlinDecodeToString(reply.body)
            let head = String(decoding: Array(text.utf16.prefix(300)), as: UTF16.self)
            if reply.status != 200 { throw Failure("\(kind.queryName) for \(appId) answered HTTP \(reply.status): \(head)") }
            guard let data = try KxAccess.object(try KJson.parse(text))["data"].flatMap({ $0.object })
            else { throw Failure("\(kind.queryName) for \(appId) answered without data: \(head)") }
            let bundle: KJson?
            switch kind {
            case .component: bundle = try data["bloks_component_query"].map(KxAccess.object)?["bloks_bundle_component_query"]
            case .screen: bundle = try data["bloks_app"].map(KxAccess.object)?["bloks_bundle"].map(KxAccess.object)?["bloks_bundle_tree"]
            case .action:
                bundle = try data["bloks_action"].map(KxAccess.object)?["action"].map(KxAccess.object)?["action_bundle"]
                    .map(KxAccess.object)?["bloks_bundle_action"]
            }
            guard let b = bundle, let content = b.content
            else { throw Failure("\(kind.queryName) for \(appId) answered no bundle: \(head)") }
            return content
        }
    }
}

/// kotlinx `.jsonObject` / `.jsonArray` / `.jsonPrimitive.content`: IllegalArgumentException on the wrong kind.
enum KxAccess {
    static func cls(_ j: KJson) -> String {
        switch j {
        case .null: return "kotlinx.serialization.json.JsonNull"
        case .string, .literal: return "kotlinx.serialization.json.JsonLiteral"
        case .array: return "kotlinx.serialization.json.JsonArray"
        case .object: return "kotlinx.serialization.json.JsonObject"
        }
    }
    static func wrong(_ j: KJson, _ kind: String) -> JvmException {
        JvmException(cls: "IllegalArgumentException", message: "Element class \(cls(j)) is not a \(kind)")
    }
    static func object(_ j: KJson) throws -> KMap<KJson> { guard let o = j.object else { throw wrong(j, "JsonObject") }; return o }
    static func array(_ j: KJson) throws -> [KJson] { guard let a = j.array else { throw wrong(j, "JsonArray") }; return a }
    static func content(_ j: KJson) throws -> String { guard let c = j.content else { throw wrong(j, "JsonPrimitive") }; return c }
}
