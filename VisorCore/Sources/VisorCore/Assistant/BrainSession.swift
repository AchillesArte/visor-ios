import Foundation

/// One answering engine with injectable settings, clock/language strings, storage and transport.
public final class BrainSession {
    public enum Provider { case claude, chatGPT, other }
    public enum Search { case claude, responses, gemini, openRouter, groq }
    public struct Config {
        public var provider: Provider, model: String, api: String, answerModel: String
        public var hasModel = true, webSearch = false, vision = true, instructions = "", linesModel = ""
        public var search: Search?
        public init(_ provider: Provider, model: String, api: String, answerModel: String) {
            self.provider = provider; self.model = model; self.api = api; self.answerModel = answerModel
        }
    }
    public struct Binding {
        public var tool: BrainProvider.Tool
        /// The tool's own action label and result can differ from its exposed API name.
        public var perform: (KJson, Data?) async throws -> (BrainProvider.Output, DiaryAction?)
        public init(_ tool: BrainProvider.Tool, perform: @escaping (KJson,Data?) async throws -> (BrainProvider.Output,DiaryAction?)) {
            self.tool = tool; self.perform = perform
        }
    }
    public struct Context {
        public var phone = false, canEnd = false, memoryTools = true, note = "", language = "en", languageName = "English"
        public var dateText: String
        public var phonePrompt = "", handsetPrompt = "", serverPrompt = ""
        public var phoneTools: [Binding] = [], handsetTools: [Binding] = [], servers: [Binding] = [], glasses: [Binding] = [], apps: [Binding] = []
        public var memories: [DiaryMemory] = []
        public var remember: (String) -> Void, forget: (String) -> Bool
        public var capture: (() async throws -> Data?)?
        public var camera: ((VisorCameraCommand) async throws -> Bool)?
        public init(dateText: String, remember: @escaping (String) -> Void, forget: @escaping (String) -> Bool) {
            self.dateText = dateText; self.remember = remember; self.forget = forget
        }
    }
    public struct Reply {
        public var text: String
        public var actions: [DiaryAction] = [], remembered: [String] = []
        public var ends = false
        public init(text: String, actions: [DiaryAction] = [], remembered: [String] = [], ends: Bool = false) {
            self.text = text; self.actions = actions; self.remembered = remembered; self.ends = ends
        }
    }
    private let provider = BrainProvider()
    public init() {}
    private static func noInput() -> KJson { .object(KMap([("type",.string("object")),("properties",.object(KMap()))])) }
    private static func schema(_ field: String, _ help: String) -> KJson {
        let type = KJson.object(KMap([("type",.string("string")),("description",.string(help))]))
        return .object(KMap([("type",.string("object")),("properties",.object(KMap([(field,type)]))),("required",.array([.string(field)]))]))
    }
    private static func specs(_ ctx: Context, _ config: Config) -> ([BrainProvider.Tool],[String:Binding]) {
        var list: [BrainProvider.Tool] = []
        if ctx.memoryTools {
            list.append(.init("remember",BrainText.rememberHelp,schema("fact",BrainText.factHelp)))
            list.append(.init("forget",BrainText.forgetHelp,schema("id","The fact's id.")))
        }
        if ctx.canEnd { list.append(.init("end_conversation",BrainText.endHelp,noInput())) }
        if ctx.capture != nil { list.append(.init("look_at_view",BrainText.photoHelp,noInput())) }
        if ctx.camera != nil {
            for c in VisorCameraCommand.allCommands where config.vision || c == .stopRecording {
                list.append(.init(c.rawValue,c.help,noInput()))
            }
        }
        var dispatch = [String:Binding]()
        for binding in ctx.phoneTools + ctx.handsetTools + ctx.servers + ctx.glasses {
            list.append(binding.tool)
        }
        for binding in ctx.phoneTools + ctx.handsetTools + ctx.glasses + ctx.servers where dispatch[binding.tool.name] == nil {
            dispatch[binding.tool.name] = binding
        }
        var used = Set(list.map(\.name))
        for binding in ctx.apps {
            var name = binding.tool.name
            while !used.insert(name).inserted { name += "_" }
            list.append(.init(name,binding.tool.help,binding.tool.schema)); dispatch[name] = binding
        }
        return (list,dispatch)
    }
    private static func memoryPrompt(_ memories: [DiaryMemory]) -> String {
        BrainText.memory + (memories.isEmpty ? " You remember nothing about the wearer yet." :
            " What you remember about the wearer, with each fact's id: " + memories.map { "[\($0.id)] \($0.text)" }.joined(separator:" "))
    }
    private static func style(_ c: Config, _ search: Bool) -> BrainProvider.Style {
        switch c.provider { case .claude: return .claude; case .chatGPT: return .responses; default: break }
        if search && c.search == .responses { return .responses }
        if search && c.search == .gemini { return .gemini }
        return .chat
    }
    public func answer(_ question: String, config c: Config, context ctx: Context,
                       past: [AssistantBrain.Exchange] = [], image: Data? = nil, cannotSearch: Bool = false,
                       markCannotSearch: () -> Void, exchange: BrainProvider.Exchange) async throws -> Reply {
        let (specs,bindings) = Self.specs(ctx,c)
        var reply = Reply(text:""), photo = image, cameraRequested = false, toolsRan = false
        func run(_ name: String, _ input: KJson) async throws -> BrainProvider.Output {
            toolsRan = true
            let cmd = VisorCameraCommand(rawValue:name)
            if name == "look_at_view" || cmd != nil {
                let out: BrainProvider.Output
                if cameraRequested { out = .init("a camera request was already made for this question; use that result",failed:true) }
                else {
                    cameraRequested = true
                    do {
                        if let cmd {
                            guard let perform = ctx.camera else { throw AssistantBrain.Failure("camera commands are not available for this question") }
                            out = try await perform(cmd) ? .init("the glasses confirmed \(cmd.confirmed); do not describe the scene") :
                                .init("the glasses did not confirm \(cmd.title); do not report success",failed:true)
                        } else {
                            guard let capture = ctx.capture else { throw AssistantBrain.Failure("the glasses camera is not available for this question") }
                            photo = try await capture()
                            out = photo == nil ? .init("no photo arrived from the glasses; do not guess what the wearer sees",failed:true) :
                                .init("the glasses photo is attached",photo:photo)
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch { out = .init((error as? AssistantBrain.Failure)?.message ?? error.localizedDescription,failed:true) }
                }
                if let cmd { reply.actions.append(.init(server:"Glasses",what:cmd.title,ok:!out.failed,kind:name,subject:"")) }
                return out
            }
            if ctx.canEnd && name == "end_conversation" { reply.ends = true; return .init("the glasses stop listening after your answer") }
            if ctx.memoryTools && name == "remember" {
                let fact = kotlinTrim(input["fact"]?.content ?? "")
                guard !fact.isEmpty else { return .init("nothing to remember",failed:true) }
                ctx.remember(fact); reply.remembered.append(fact); return .init("kept")
            }
            if ctx.memoryTools && name == "forget" { return ctx.forget(input["id"]?.content ?? "") ? .init("forgotten") : .init("no such fact",failed:true) }
            guard let binding = bindings[name] else { return .init("unknown tool",failed:true) }
            let (out,action) = try await binding.perform(input,photo)
            if let action { reply.actions.append(action) }
            return out
        }
        if !ctx.phone && ctx.camera != nil, let cmd = AssistantBrain.cameraKeyword(question,language:ctx.language), c.vision || cmd == .stopRecording {
            let out = try await run(cmd.rawValue,.object(KMap()))
            if out.failed {
                if out.text == "turn on Voice photos in Meta AI settings before taking photos" {
                    reply.text = ctx.language == "vi" ? "Hãy bật Voice photos trong cài đặt Meta AI để chụp ảnh." : "Turn on Voice photos in Meta AI settings to take photos."
                } else { reply.text = ctx.language == "vi" ? "Kính chưa xác nhận lệnh camera." : "The glasses did not confirm the camera command." }
            }
            return reply
        }
        guard c.hasModel else { throw AssistantBrain.Failure("no API key is set") }
        var prompt = (ctx.phone ? BrainText.phone : BrainText.glasses) + " It is \(ctx.dateText)."
        if !ctx.phone { prompt += " The glasses are set to \(ctx.languageName)." }
        if ctx.memoryTools { prompt += Self.memoryPrompt(ctx.memories) }
        prompt += ctx.phonePrompt + ctx.handsetPrompt
        if ctx.canEnd { prompt += BrainText.endPrompt }
        prompt += ctx.serverPrompt
        if (image != nil || ctx.capture != nil) && !ctx.servers.isEmpty { prompt += BrainText.photoPrompt }
        if !kotlinIsBlank(ctx.note) { prompt += " " + ctx.note }
        if !kotlinIsBlank(c.instructions) { prompt += " " + c.instructions }
        let search = c.webSearch && c.search != nil && !cannotSearch
        reply.text = try await AssistantBrain.modelAnswer(question:question,past:past,phone:ctx.phone,search:search) { req in
            var turn = BrainProvider.Turn(Self.style(c,req.search),model:c.answerModel,system:prompt,question:question)
            turn.api = c.api; turn.plan = c.provider == .chatGPT; turn.history = req.history
            turn.tokens = req.tokens; turn.image = image; turn.search = req.search; turn.tools = specs
            turn.externalTools = !ctx.servers.isEmpty; turn.camera = ctx.camera != nil; turn.capture = ctx.capture != nil
            if req.search && (c.search == .openRouter || c.search == .groq) {
                turn.searchTool = .object(KMap([("type",.string(c.search == .groq ? "browser_search" : "openrouter:web_search"))]))
            }
            do { return try await provider.answer(turn,exchange:exchange,runTool:run) }
            catch let e as AssistantBrain.Failure { throw AssistantBrain.Failure(e.message,toolsRan:toolsRan || e.toolsRan) }
        } markCannotSearch: { markCannotSearch() }
        return reply
    }

    public func phrase(_ what: String, config: Config, language: String, exchange: BrainProvider.Exchange) async throws -> String {
        try await write(config, config.model, "You write one short sentence that smart glasses speak to their wearer, in \(language). Answer with that sentence only.", what, 200, exchange)
    }
    public func dayLines(_ exchanges: String, config: Config, language: String, exchange: BrainProvider.Exchange) async throws -> String {
        let system = "You keep the diary of a person who wears smart glasses with a voice assistant. From the day's exchanges with the assistant, write the day's entry: one to three short sentences in \(language), in the second person (\"You asked about...\"), dry and precise, naming the actual subjects, places and things looked at, in the order they came. No times, no greeting, no judgement, no markdown. Answer with the entry only."
        return try await write(config,kotlinIsBlank(config.linesModel) ? config.model : config.linesModel,system,exchanges,300,exchange)
    }
    private func write(_ c: Config, _ model: String, _ system: String, _ text: String, _ tokens: Int, _ exchange: BrainProvider.Exchange) async throws -> String {
        guard c.hasModel else { throw AssistantBrain.Failure("no API key is set") }
        let chosen = kotlinIsBlank(model) && c.provider == .claude ? "claude-sonnet-5-5" :
            (kotlinIsBlank(model) && c.provider == .chatGPT ? c.answerModel : model)
        var t = BrainProvider.Turn(Self.style(c,false),model:chosen,system:system,question:text)
        t.toolsEnabled = false; t.api = c.api; t.plan = c.provider == .chatGPT; t.tokens = tokens
        let result = kotlinTrim(try await provider.answer(t,exchange:exchange) { _,_ in throw AssistantBrain.Failure("unexpected tool") })
        guard !result.isEmpty else { throw AssistantBrain.Failure("the model gave an empty answer") }
        return result
    }
}


// Prompt and tool labels from Brain.kt.
private enum BrainText {
    static let glasses = "You are the voice assistant in a pair of Meta smart glasses, run by the wearer's own app, Visor. Everything you write is spoken aloud through the glasses' speakers, so answer in one to three short, natural sentences unless asked for more. No lists, markdown, emoji, URLs or citations. Reply in the language the wearer speaks. When an image is attached, it is what the wearer is looking at through the glasses' camera right now."
    static let phone = "You are the assistant of a person who wears Meta smart glasses, run by their own app, Visor. Right now they are writing to you in the app on their phone, often to continue what they asked the glasses; your answer is shown there as text, not spoken. Be direct and brief: a few short paragraphs at most, plain text without markdown or emoji. Reply in the language they write in."
    static let endPrompt = " After each answer the glasses keep listening. When the wearer thanks you, says goodbye, says they need nothing more or turns down what you offered, call end_conversation and answer in a few words."
    static let photoPrompt = " When a glasses photo is available, hand it to a tool by writing \"visor:photo\" as that argument's value for the JPEG as base64, or \"visor:photo-url\" for it as a data URL; Visor puts the photo there."
    static let rememberHelp = "Keep a lasting fact about the wearer for later conversations."
    static let forgetHelp = "Drop a fact you remember that is wrong or outdated, or that the wearer asks you to forget."
    static let endHelp = "After each answer the glasses keep listening for another question. Call this when the wearer is done: they say no, that's all, thanks, stop or goodbye, or they turn down what you offered. The glasses then stop listening after this answer. Still answer, in a few words."
    static let factHelp = "One short sentence addressed to the wearer, in their language, e.g. \"Your sister is called Giulia.\""
    static let photoHelp = "Look at what the wearer sees through the glasses. Use it when their question needs the current view, such as identifying something, reading text or describing their surroundings. Do not use it for general knowledge or a request just to take a photo. The result includes the image; answer from it. For a photo to keep, use take_photo instead. At most one camera request per question."
    static let memory = " You can keep lasting facts about the wearer with the remember tool, and drop wrong or outdated ones with forget. When the wearer mentions something that would help in later conversations (people and their names, where they live or work, preferences, plans, what they own), end your answer by asking whether to remember it, as in \"Should I remember that you work at the hospital?\". Call remember only once they say yes, or when they ask you to remember something, and then say in a few words that it is in your memories. Forget when they ask you to, saying so. Never keep the moment's small talk, and always give your answer too."
}

private extension VisorCameraCommand {
    static let allCommands: [Self] = [.takePhoto, .recordVideo, .recordHyperlapse, .stopRecording]
    var title: String {
        switch self {
        case .takePhoto: return "Take photo"
        case .recordVideo: return "Record video"
        case .recordHyperlapse: return "Record hyperlapse"
        case .stopRecording: return "Stop recording"
        }
    }
    var help: String {
        switch self {
        case .takePhoto: return "Take a normal photo to keep on the glasses, without analyzing the scene. No image is returned. Report failure rather than substituting look_at_view. At most one camera request per question."
        case .recordVideo: return "Start recording a normal video on the glasses. Use for requests to record or film a video. The video stays on the glasses, not in image analysis. At most one camera request per question."
        case .recordHyperlapse: return "Start recording a hyperlapse on the glasses, only when the wearer asks for hyperlapse. The video stays on the glasses. At most one camera request per question."
        case .stopRecording: return "Stop recording video or hyperlapse on the glasses. This does not stop music or end the conversation. It is available even when camera use is off. At most one camera request per question."
        }
    }
    var confirmed: String {
        switch self {
        case .takePhoto: return "photo capture started"
        case .recordVideo: return "video recording started"
        case .recordHyperlapse: return "hyperlapse recording started"
        case .stopRecording: return "video recording is stopped"
        }
    }
}
