import Foundation

/// Metadata and model discovery for the provider snapshot in core/assistant.
enum AssistantProviderMetadata {
    enum WebSearch: String {
        case claude = "CLAUDE", responses = "RESPONSES", gemini = "GEMINI", openRouter = "OPENROUTER", groq = "GROQ"
    }

    struct Preset {
        var title = "", api = "", keys = ""
        var search: WebSearch?
        var defaultModel = "", billing = "", limits = ""
        init(_ title: String = "", _ api: String = "", _ keys: String = "", _ search: WebSearch? = nil,
             model: String = "", billing: String = "", limits: String? = nil) {
            self.title = title
            self.api = api
            self.keys = keys
            self.search = search
            self.defaultModel = model
            self.billing = billing
            self.limits = limits ?? billing
        }
    }

    enum Provider: String, CaseIterable {
        case claude = "CLAUDE", chatGPT = "CHATGPT", openAI = "OPENAI", gemini = "GEMINI"
        case grok = "GROK", openRouter = "OPENROUTER", groq = "GROQ", compatible = "OPENAI_COMPATIBLE"

        var chat: Bool { self != .claude && self != .chatGPT }
        var preset: Preset {
            switch self {
            case .claude:
                return Preset("Claude", "https://api.anthropic.com/v1", "https://console.anthropic.com/settings/keys", .claude,
                              model: "claude-sonnet-5-5", billing: "https://console.anthropic.com/settings/billing",
                              limits: "https://console.anthropic.com/settings/limits")
            case .chatGPT:
                return Preset("ChatGPT", "https://api.openai.com/v1", "", .responses, billing: "https://chatgpt.com/settings/usage")
            case .openAI:
                return Preset("OpenAI", "https://api.openai.com/v1", "https://platform.openai.com/api-keys", .responses,
                              billing: "https://platform.openai.com/settings/organization/billing/overview",
                              limits: "https://platform.openai.com/settings/organization/limits")
            case .gemini:
                return Preset("Gemini", "https://generativelanguage.googleapis.com/v1beta/openai", "https://aistudio.google.com/apikey", .gemini,
                              billing: "https://aistudio.google.com/apikey", limits: "https://aistudio.google.com/rate-limit")
            case .grok:
                return Preset("Grok", "https://api.x.ai/v1", "https://console.x.ai", .responses, billing: "https://console.x.ai/team/default/billing")
            case .openRouter:
                return Preset("OpenRouter", "https://openrouter.ai/api/v1", "https://openrouter.ai/settings/keys", .openRouter,
                              billing: "https://openrouter.ai/settings/credits")
            case .groq:
                return Preset("Groq", "https://api.groq.com/openai/v1", "https://console.groq.com/keys", .groq,
                              billing: "https://console.groq.com/settings/billing")
            case .compatible: return Preset()
            }
        }
        static func at(_ url: String) -> Self? {
            let address = kotlinTrimEnd(kotlinTrim(url)) { $0 == 47 }
            return allCases.first { $0.chat && $0 != .compatible && address.caseInsensitiveCompare($0.preset.api) == .orderedSame }
        }
    }

    enum Refusal: String { case key = "KEY", credit = "CREDIT", limit = "LIMIT", model = "MODEL", plan = "PLAN" }
    struct ModelRefused: Error, CustomStringConvertible {
        let code: Int
        let detail: String
        let why: Refusal?
        var description: String { "the model answered \(code): \(detail)" }
    }
    static func refusal(_ code: Int, _ body: String) -> Refusal? {
        let t = body.lowercased()
        if code == 401 || (t.contains("api key") && ["invalid","not valid","incorrect"].contains(where: t.contains)) { return .key }
        if code == 402 || ["insufficient_quota","credit balance","insufficient credits","any credits"].contains(where: t.contains) { return .credit }
        if code == 429 { return .limit }
        if code == 404 && t.contains("model") { return .model }
        return nil
    }
    static func anthropicHeaders(_ key: String) -> [String:String] {
        ["x-api-key":key, "anthropic-version":"2023-06-01"]
    }
    static func bearerHeaders(_ key: String) -> [String:String] {
        kotlinIsBlank(key) ? [:] : ["Authorization":"Bearer " + key]
    }
    struct ModelInfo: Equatable {
        let id, name: String
        let created: Int64
    }
    struct ModelsError: Error, CustomStringConvertible {
        let refused: Bool
        let description: String
        let why: Refusal?
    }

    static func response(_ code: Int, body: String) throws -> KJson {
        let data = try? KJson.parse(body)
        if !(200..<300).contains(code) {
            let message = data?["error"]?["message"].map { $0.content ?? mcpJsonText($0) }
                ?? String(decoding: body.utf16.prefix(200), as: UTF16.self)
            throw ModelsError(refused: code == 401 || code == 403, description: message.isEmpty ? "HTTP \(code)" : message, why: refusal(code, body))
        }
        guard let data, data.object != nil else { throw KJson.ParseError.syntax("expected an object", at: 0) }
        return data
    }

    /// Network and signed-in plan retrieval are supplied by the host. Sorting keeps the server's order for equal dates.
    static func listModels(_ provider: Provider, api: String, key: String,
                           page: (String,[String:String]) throws -> KJson, plan: (() throws -> [ModelInfo])? = nil) throws -> [ModelInfo] {
        var models: [ModelInfo] = []
        switch provider {
        case .chatGPT:
            guard let plan else { throw ModelsError(refused: false, description: "no ChatGPT sign-in", why: nil) }
            models = try plan()
        case .claude:
            var cursor: String?
            repeat {
                let base = provider.preset.api + "/models?limit=1000"
                let result = try page(base + (cursor.map { "&after_id=" + javaUrlEncode($0) } ?? ""), anthropicHeaders(key))
                models += try decode(result, anthropic: true)
                let next = result["last_id"]?.content ?? ""
                cursor = result["has_more"]?.content?.lowercased() == "true" && !next.isEmpty ? next : nil
            } while cursor != nil
        default:
            let result = try page(kotlinTrimEnd(api) { $0 == 47 } + "/models", bearerHeaders(key))
            models = try decode(result, anthropic: false)
        }
        return models.sorted { $0.created > $1.created }
    }

    private static func decode(_ result: KJson, anthropic: Bool) throws -> [ModelInfo] {
        try (result["data"]?.array ?? []).compactMap { item in
            guard item.object != nil else { return nil }
            guard let value = item["id"] else { throw ModelsError(refused: false, description: "No value for id", why: nil) }
            let id = value.content ?? mcpJsonText(value)
            if anthropic {
                let name = item["display_name"]?.content ?? ""
                return ModelInfo(id: id, name: name.isEmpty ? id : name, created: epochSecond(item["created_at"]?.content ?? ""))
            }
            let valueText = item["created"]?.content ?? ""
            let epoch = Int64(valueText) ?? Double(valueText).map(javaD2L) ?? 0
            return ModelInfo(id: id, name: id, created: epoch)
        }
    }

    // Instant.parse accepts leap seconds at 23:59 and midnight written as 24:00:00.
    private static let instant = try! NSRegularExpression(
        pattern: #"^([0-9]{4}|\+[0-9]{5,10}|-[0-9]{4,10})-([0-9]{2})-([0-9]{2})[Tt]([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]{0,9}))?([Zz]|[+-][0-9]{2}:[0-9]{2}(?::[0-9]{2})?)\z"#)

    static func epochSecond(_ text: String) -> Int64 {
        let s = text as NSString
        guard let match = instant.firstMatch(in: text, range: NSRange(location: 0,length: s.length)) else { return 0 }
        func field(_ n: Int) -> String {
            let r = match.range(at: n)
            return r.location == NSNotFound ? "" : s.substring(with: r)
        }
        func number(_ n: Int) -> Int64 { Int64(field(n)) ?? 0 }
        let year = number(1), month = number(2), day = number(3)
        let hour = number(4), minute = number(5), second = number(6)
        guard abs(year) <= 1_000_000_001, !(year == 0 && field(1).hasPrefix("-")), (1...12).contains(month) else { return 0 }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let monthLengths = [31,leap ? 29 : 28,31,30,31,30,31,31,30,31,30,31]
        guard (1...monthLengths[Int(month-1)]).contains(Int(day)), minute < 60, hour <= 24,
              second < 60 || (hour == 23 && minute == 59 && second == 60),
              hour < 24 || (minute == 0 && second == 0 && field(7).allSatisfy { $0 == "0" }) else { return 0 }
        let zone = field(8)
        var offset: Int64 = 0
        if zone.uppercased() != "Z" {
            let values = zone.dropFirst().split(separator: ":").compactMap { Int64($0) }
            let h = values[0], m = values[1], sec = values.count == 3 ? values[2] : 0
            guard h <= 18, m < 60, sec < 60, h < 18 || (m == 0 && sec == 0) else { return 0 }
            offset = (h * 3600 + m * 60 + sec) * (zone.first == "-" ? -1 : 1)
        }
        // Gregorian days since 1970-01-01, using a March-based calendar.
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let shifted = month + (month > 2 ? -3 : 9)
        let doy = (153 * shifted + 2) / 5 + day - 1
        let days = era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
        let epoch = days * 86400 + hour * 3600 + minute * 60 + min(second,59) - offset
        return (-31557014167219200...31556889864403199).contains(epoch) ? epoch : 0
    }
}
