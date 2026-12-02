import Foundation

/// Provider request and response bodies. The host supplies both exchanges and tool results.
public final class BrainProvider {
    public enum Style: String { case claude, chat, responses, gemini }
    public struct Tool {
        public let name: String, help: String, schema: KJson
        public init(_ name: String, _ help: String, _ schema: KJson) {
            self.name = name; self.help = help; self.schema = schema
        }
        /// Brain.ExposedTool.help() gives remote tools a server label and limits their description to 1,024 UTF-16 units.
        public init(name: String, server: String, title: String, description: String, schema: KJson) {
            let text = "[" + server + "] " + (title.isEmpty ? "" : title + ". ") + description
            self.init(name, String(decoding:text.utf16.prefix(1024),as:UTF16.self), schema)
        }
    }
    public struct Turn {
        public var style: Style, model: String, system: String, question: String
        public var history: [AssistantBrain.Exchange] = []
        public var image: Data?, tokens = 400, search = false, plan = false
        public var api = "", searchTool: KJson?, tools: [Tool] = []
        public var toolsEnabled = true, externalTools = false, camera = false, capture = false
        public init(_ style: Style, model: String, system: String, question: String) {
            self.style = style; self.model = model; self.system = system; self.question = question
        }
    }
    public struct Output {
        public let text: String, failed: Bool, photo: Data?
        public init(_ text: String, failed: Bool = false, photo: Data? = nil) {
            self.text = text; self.failed = failed; self.photo = photo
        }
    }
    public typealias Exchange = (KJson) async throws -> KJson
    public typealias RunTool = (String, KJson) async throws -> Output
    private typealias J = KJson
    private typealias Failure = AssistantBrain.Failure
    private struct Fields { var reasoningOff: Bool, completion: Bool, thinks = false }
    private let lock = NSLock()
    private var refused: Set<String> = []
    private var fields: [String: Fields] = [:]
    private static let thinking = try! javaRegex("(?s)<think>.*?</think>")
    public init() {}

    private func isRefused(_ key: String) -> Bool { lock.withLock { refused.contains(key) } }
    private func refuse(_ key: String) { _ = lock.withLock { refused.insert(key) } }
    private static func required(_ o: J, _ key: String) throws -> String {
        guard let text = o[key]?.contentOrNull else { throw Failure("missing \(key)") }
        return text
    }
    private static func obj(_ values: (String, J?)...) -> J {
        .object(KMap(values.compactMap { key, value in value.map { (key, $0) } }))
    }
    private static func set(_ o: J, _ key: String, _ v: J?) -> J {
        var m = o.object ?? KMap(); m[key] = v; return .object(m)
    }
    private static func role(_ name: String, _ content: J, key: String = "content") -> J {
        obj(("role", .string(name)), (key, content))
    }
    private static func block(_ type: String, _ value: String, key: String = "text") -> J {
        obj(("type", .string(type)), (key, .string(value)))
    }
    private static func image(_ photo: Data, _ style: Style) -> J {
        let base64 = photo.base64EncodedString(), uri = "data:image/jpeg;base64," + base64
        switch style {
        case .chat: return obj(("type", .string("image_url")), ("image_url", obj(("url", .string(uri)))))
        case .claude: return obj(("type", .string("image")), ("source", obj(("type", .string("base64")), ("media_type", .string("image/jpeg")), ("data", .string(base64)))))
        case .responses: return block("input_image", uri, key: "image_url")
        case .gemini: return obj(("inlineData", obj(("mimeType", .string("image/jpeg")), ("data", .string(base64)))))
        }
    }
    private static func input(_ text: String, _ photo: Data?, _ style: Style) -> J {
        let pic = photo.map { [image($0, style)] } ?? []
        switch style {
        case .claude: return .array(pic + [block("text", text)])
        case .chat: return photo == nil ? .string(text) : .array([block("text", text)] + pic)
        case .responses: return .array([block("input_text", text)] + pic)
        case .gemini: return .array(pic + [obj(("text", .string(text)))])
        }
    }
    private static func stringify(_ j: J) -> String {
        switch j { case .array, .object: return mcpJsonText(j); default: return j.content ?? "" }
    }
    public static func geminiSchema(_ schema: KJson, top: Bool = true) -> KJson? {
        let allowed: Set<String> = ["format","description","nullable","enum","properties","required","items","anyOf",
                                     "minimum","maximum","minItems","maxItems","minLength","maxLength","pattern"]
        var m = KMap<J>()
        if let kinds = schema["type"]?.array?.map(stringify) {
            m["type"] = kinds.first(where: { $0 != "null" }).map(J.string)
            if kinds.contains("null") { m["nullable"] = .literal("true") }
        } else if case .string(let type) = schema["type"] { m["type"] = .string(type) }
        if let constant = schema["const"] { m["enum"] = .array([.string(stringify(constant))]) }
        for (key, value) in schema.object?.entries ?? [] where allowed.contains(key) {
            switch key {
            case "properties":
                var props = KMap<J>()
                for (name, item) in value.object?.entries ?? [] where item.object != nil {
                    props[name] = geminiSchema(item, top: false)
                }
                if !props.isEmpty { m[key] = .object(props) }
            case "items":
                if value.object != nil { m[key] = geminiSchema(value, top: false) }
            case "anyOf":
                let items = (value.array ?? []).filter { $0.object != nil }.compactMap { geminiSchema($0, top: false) }
                if !items.isEmpty { m[key] = .array(items) }
            case "enum":
                if let items = value.array { m[key] = .array(items.map { .string(stringify($0)) }) }
            default: m[key] = value
            }
        }
        let props = m["properties"]?.object
        if let items = m["required"]?.array {
            let kept = items.map(stringify).filter { props?[$0] != nil }
            m["required"] = kept.isEmpty ? nil : .array(kept.map(J.string))
        }
        if props == nil && top { return nil }
        if props == nil && m["type"]?.content == "object" { m["required"] = nil }
        return .object(m)
    }
    private static func tools(_ t: Turn, flat: Bool) -> [J] {
        var tools = [J]()
        switch t.style {
        case .claude:
            if t.search { tools.append(obj(("type", .string("web_search_20250305")), ("name", .string("web_search")), ("max_uses", .literal("2")))) }
        case .chat: if let search = t.searchTool { tools.append(search) }
        case .responses: if t.search { tools.append(obj(("type", .string("web_search")))) }
        case .gemini: tools.append(obj(("googleSearch", obj())))
        }
        var functions = [J]()
        for tool in t.tools where t.toolsEnabled {
            let name = J.string(tool.name), help = J.string(tool.help), schema = tool.schema
            switch t.style {
            case .claude: functions.append(obj(("name",name), ("description",help), ("input_schema",schema)))
            case .chat:
                let function = obj(("name",name), ("description",help), ("parameters",set(schema,"$schema",nil)))
                functions.append(obj(("type",.string("function")), ("function",function)))
            case .responses: functions.append(obj(("type",.string("function")), ("name",name), ("description",help), ("parameters",set(schema,"$schema",nil))))
            case .gemini: functions.append(obj(("name",name), ("description",help), ("parameters",geminiSchema(schema))))
            }
        }
        if !functions.isEmpty {
            if t.style == .gemini { tools.append(obj(("functionDeclarations",.array(functions)))) }
            else if t.style == .responses && t.plan && !flat {
                tools.append(obj(("type",.string("namespace")), ("name",.string("visor")),
                                 ("description",.string("Visor's tools on the glasses and the phone.")), ("tools",.array(functions))))
            } else { tools += functions }
        }
        return tools
    }

    private static func messages(_ t: Turn) -> [J] {
        var messages = [J]()
        if t.style == .chat { messages.append(role("system",.string(t.system))) }
        for e in t.history {
            if t.style == .gemini {
                messages.append(role("user", input(e.question,nil,.gemini),key:"parts"))
                messages.append(role("model",input(e.told,nil,.gemini),key:"parts"))
            } else {
                messages.append(role("user",.string(e.question))); messages.append(role("assistant",.string(e.told)))
            }
        }
        messages.append(role("user",input(t.question,t.image,t.style), key: t.style == .gemini ? "parts" : "content"))
        return messages
    }
    private static func request(_ t: Turn, _ messages: [J], _ tools: [J]) -> J {
        let model = J.string(t.model), system = J.string(t.system), thread = J.array(messages)
        let toolList = tools.isEmpty ? nil : J.array(tools)
        let budget = J.literal(String(t.tokens + 4000))
        switch t.style {
        case .claude: return obj(("model",model), ("max_tokens",budget), ("system",system), ("messages",thread), ("tools",toolList))
        case .chat: return obj(("model",model), ("messages",thread), ("max_tokens",.literal(String(t.tokens))), ("tools",toolList))
        case .responses:
            return obj(("model",model), ("instructions",system), ("input",thread), ("store",.literal("false")),
                       ("tools",toolList), ("max_output_tokens",t.plan ? nil : budget))
        case .gemini:
            let config = obj(("includeServerSideToolInvocations", .literal("true")),
                             ("functionCallingConfig",obj(("mode",.string("VALIDATED")))))
            return obj(("systemInstruction",obj(("parts",.array([obj(("text",system))])))), ("contents",thread),
                       ("tools",toolList), ("generationConfig",obj(("maxOutputTokens",budget))),
                       ("toolConfig",tools.count > 1 ? config : nil))
        }
    }
    private static func args(_ j: J?) -> J {
        guard let text = j?.contentOrNull, let parsed = try? J.parse(text), parsed.object != nil else { return obj() }
        return parsed
    }
    private static func objects(_ j: J?) -> [J] { (j?.array ?? []).filter { $0.object != nil } }

    /// Implements send/shaped/thoughtOnly, respond/reasoned and Gemini thinking-level negotiation.
    private func submit(_ t: Turn, _ body: J, _ exchange: Exchange) async throws -> J {
        let chatURL = t.api.replacingOccurrences(of: "/+$", with: "", options: .regularExpression) + "/chat/completions"
        if t.style == .chat {
            let key = chatURL + " " + t.model
            let known = lock.withLock { fields[key] }
            var f = known ?? Fields(reasoningOff: true, completion: chatURL.contains("api.openai.com"))
            while true {
                var b = body
                if f.reasoningOff { b = Self.set(b,"reasoning_effort",.string("none")) }
                if f.thinks { b = Self.set(b,"max_tokens",.literal(String(t.tokens + 4000))) }
                if f.completion { let tokens = b["max_tokens"]; b = Self.set(Self.set(b,"max_tokens",nil),"max_completion_tokens",tokens) }
                do {
                    let answer = try await exchange(b)
                    let choice = answer["choices"]?.array?.first, msg = choice?["message"]
                    let text = Self.thinking.replaceAll(msg?["content"]?.contentOrNull ?? "", "")
                    if known == nil && !f.reasoningOff && !f.thinks && choice?["finish_reason"]?.content == "length" && kotlinIsBlank(text) && msg?["tool_calls"]?.array == nil {
                        f.thinks = true; continue
                    }
                    lock.withLock { fields[key] = f }; return answer
                } catch let e as Failure {
                    if known == nil && f.reasoningOff && (e.message.contains("reasoning") || e.message.contains("answered 400:")) { f.reasoningOff = false }
                    else if known == nil && !f.completion && e.message.contains("max_completion_tokens") { f.completion = true }
                    else { throw e }
                }
            }
        }
        if t.style == .claude { return try await exchange(body) }
        let id = t.model.hasPrefix("models/") ? String(t.model.dropFirst(7)) : t.model
        let key = t.style == .responses ? (t.plan ? "plan" : t.api.trimmingTrailingSlash + "/responses") + " " + t.model : "gemini " + id
        if isRefused(key) || (t.style == .gemini && id.hasPrefix("gemini-2")) { return try await exchange(body) }
        let preferred: J
        if t.style == .responses {
            preferred = Self.set(Self.set(body,"reasoning",Self.obj(("effort",.string("low")))), "include",.array([.string("reasoning.encrypted_content")]))
        } else {
            preferred = Self.set(body,"generationConfig",Self.set(body["generationConfig"]!, "thinkingConfig",Self.obj(("thinkingLevel",.string("low")))))
        }
        do { return try await exchange(preferred) }
        catch let e as Failure {
            guard ["reasoning","encrypted","include","thinking"].contains(where: { e.message.lowercased().contains($0) }) else { throw e }
            refuse(key); return try await exchange(body)
        }
    }
    public func answer(_ t: Turn, exchange: Exchange, runTool: RunTool) async throws -> String {
        var messages = Self.messages(t), tools = Self.tools(t, flat: isRefused("plan flat tools")), said = ""
        for _ in 0..<6 {
            let answer: J
            do { answer = try await submit(t,Self.request(t,messages,tools),exchange) }
            catch let e as Failure {
                if t.style == .responses && t.plan && !isRefused("plan flat tools") && !t.tools.isEmpty && t.toolsEnabled && e.message.lowercased().contains("namespace") {
                    refuse("plan flat tools"); tools = Self.tools(t,flat:true)
                } else if t.style == .chat && t.searchTool == nil && !tools.isEmpty && !t.externalTools &&
                            ["tool","function"].contains(where: { e.message.lowercased().contains($0) }) {
                    tools = []
                    if t.capture { messages.append(Self.role("system",.string("This model cannot see what the wearer sees. If the question needs it, say so briefly."))) }
                    if t.camera { messages.append(Self.role("system",.string("Camera commands are unavailable for this answer. If the wearer asked for a camera action, explain that this model cannot use camera tools. Otherwise answer normally. Do not claim a camera action succeeded."))) }
                } else { throw e }
                answer = try await submit(t,Self.request(t,messages,tools),exchange)
            }
            let step = try Self.read(t.style,answer)
            if !kotlinIsBlank(step.text) { said = step.text }
            let blank = t.style == .chat ? kotlinIsBlank(step.text) : kotlinIsBlank(said)
            if blank && step.exhausted && (t.style == .claude || t.style == .chat || step.calls.isEmpty) {
                throw Failure("the model used its whole answer thinking")
            }
            if step.calls.isEmpty || !t.toolsEnabled { return said }
            if t.style == .chat && tools.isEmpty { throw Failure("the model requested a tool after tools were disabled") }
            messages += step.history
            var results = [J](), photo: Data?
            for call in step.calls {
                let f = t.style == .chat ? call["function"] ?? Self.obj() : call
                var name = try Self.required(f,"name")
                if t.style == .responses {
                    if name.hasPrefix("visor.") { name.removeFirst(6) }
                    if name.hasPrefix("visor__") { name.removeFirst(7) }
                }
                let arguments = t.style == .chat || t.style == .responses ? Self.args(f["arguments"]) :
                    (f[t.style == .claude ? "input" : "args"]?.object.map(J.object) ?? Self.obj())
                let out = try await runTool(name,arguments)
                if name == "look_at_view" && !out.failed { photo = out.photo }
                switch t.style {
                case .claude:
                    var value = J.string(out.text)
                    if name == "look_at_view" && !out.failed {
                        guard let photo else { throw Failure("missing tool photo") }
                        value = .array([Self.block("text",out.text),Self.image(photo,.claude)])
                    }
                    results.append(Self.obj(("type",.string("tool_result")), ("tool_use_id",.string(try Self.required(call,"id"))),
                                            ("content",value), ("is_error",out.failed ? .literal("true") : nil)))
                case .chat:
                    messages.append(Self.obj(("role",.string("tool")), ("tool_call_id",.string(try Self.required(call,"id"))), ("content",.string(out.text))))
                case .responses:
                    messages.append(Self.obj(("type",.string("function_call_output")), ("call_id",.string(try Self.required(call,"call_id"))), ("output",.string(out.text))))
                case .gemini:
                    let id = call["id"]?.contentOrNull ?? ""
                    let response = Self.obj(("name",.string(name)), ("response",Self.obj((out.failed ? "error" : "result",.string(out.text)))), ("id",id.isEmpty ? nil : .string(id)))
                    results.append(Self.obj(("functionResponse",response)))
                }
            }
            if t.style == .gemini, let photo { results.append(Self.image(photo,.gemini)) }
            if t.style == .gemini || t.style == .claude {
                messages.append(Self.role("user",.array(results), key:t.style == .gemini ? "parts" : "content"))
            } else if let photo {
                messages.append(Self.role("user",Self.input("The current view from the glasses.",photo,t.style)))
            }
        }
        return said
    }
    private struct Step { let text: String, exhausted: Bool, calls: [J], history: [J] }
    private static func read(_ style: Style, _ answer: J) throws -> Step {
        switch style {
        case .claude:
            guard let blocks = answer["content"], blocks.array != nil else { throw Failure("missing content") }
            let items = objects(blocks), reason = answer["stop_reason"]?.content
            return Step(text:try items.filter { $0["type"]?.content == "text" }.map { try required($0,"text") }.joined(),
                        exhausted:reason == "max_tokens",calls:reason == "tool_use" ? items.filter { $0["type"]?.content == "tool_use" } : [],
                        history:[role("assistant",blocks)])
        case .chat:
            guard let choice = answer["choices"]?.array?.first, let m = choice["message"], m.object != nil else { throw Failure("missing message") }
            return Step(text:thinking.replaceAll(m["content"]?.contentOrNull ?? "",""),exhausted:choice["finish_reason"]?.content == "length",
                        calls:objects(m["tool_calls"]),history:[m])
        case .responses:
            let items = objects(answer["output"])
            let text = items.filter { $0["type"]?.content == "message" }.flatMap { objects($0["content"]) }
                .filter { $0["type"]?.content == "output_text" }.map { $0["text"]?.content ?? "" }.joined()
            return Step(text:thinking.replaceAll(text,""),exhausted:answer["status"]?.content == "incomplete",
                        calls:items.filter { $0["type"]?.content == "function_call" },history:items)
        case .gemini:
            guard let candidate = answer["candidates"]?.array?.first, candidate.object != nil else {
                let reason = answer["promptFeedback"]?.object.map { " (" + ($0["blockReason"]?.content ?? "") + ")" } ?? ""
                throw Failure("the model gave no answer" + reason)
            }
            let content = candidate["content"]?.object.map(J.object) ?? role("model",.array([]),key:"parts")
            let parts = objects(content["parts"])
            let text = try parts.filter { $0["text"] != nil && $0["thought"]?.content?.lowercased() != "true" }.map { try required($0,"text") }.joined()
            return Step(text:text,exhausted:candidate["finishReason"]?.content == "MAX_TOKENS",
                        calls:parts.compactMap { $0["functionCall"]?.object.map(J.object) },history:[content])
        }
    }
}
private extension String {
    var trimmingTrailingSlash: String { String(reversed().drop(while: { $0 == "/" }).reversed()) }
}

