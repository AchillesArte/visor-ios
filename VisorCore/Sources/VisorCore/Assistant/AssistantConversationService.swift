import Foundation

/// Diary-backed typed questions. Launch, time, model, language and image reads are replaceable for offline replay.
public actor AssistantConversationService {
    public struct Request {
        public let question: String, language: String, phone: Bool, note: String
        public let past: [AssistantBrain.Exchange], image: Data?
    }
    public struct Timeout: Error { public init() {} }
    public typealias Answer = (Request) async throws -> BrainSession.Reply
    public typealias Budget = (Int64, @escaping () async throws -> BrainSession.Reply) async throws -> BrainSession.Reply
    public typealias Launch = (@escaping () async -> Void) -> Void

    public private(set) var diary: Diary
    private let now: () -> Int64, id: () -> String, day: (Int64) -> String
    private let memoryMinutes: () -> Int64, hasModel: () -> Bool
    private let language: (Bool) -> String, detailed: () -> Bool
    private let loadImage: (String) throws -> Data?, answer: Answer
    private let dayLines: (String,String) async throws -> String
    private let launch: Launch, budget: Budget, log: (String) -> Void, changed: (Diary) -> Void
    private var writing = Set<String>(), failed: [String:Int64] = [:]

    public init(diary: Diary, memoryMinutes: @escaping () -> Int64, hasModel: @escaping () -> Bool,
                language: @escaping (Bool) -> String, detailed: @escaping () -> Bool = { false },
                now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                id: @escaping () -> String = { UUID().uuidString.lowercased() },
                day: @escaping (Int64) -> String = Diary.localDay,
                loadImage: @escaping (String) throws -> Data? = { try Data(contentsOf:URL(fileURLWithPath:$0)) },
                launch: @escaping Launch = { job in Task { await job() } },
                budget: @escaping Budget = AssistantConversationService.withDeadline,
                log: @escaping (String) -> Void = { _ in }, changed: @escaping (Diary) -> Void = { _ in },
                answer: @escaping Answer, dayLines: @escaping (String,String) async throws -> String) {
        self.diary = diary; self.memoryMinutes = memoryMinutes; self.hasModel = hasModel
        self.language = language; self.detailed = detailed; self.now = now; self.id = id; self.day = day
        self.loadImage = loadImage; self.launch = launch; self.budget = budget; self.log = log
        self.changed = changed; self.answer = answer; self.dayLines = dayLines
    }
    public static func withDeadline(_ ms: Int64, operation: @escaping () async throws -> BrainSession.Reply) async throws -> BrainSession.Reply {
        try await withThrowingTaskGroup(of: BrainSession.Reply.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds:UInt64(ms) * 1_000_000)
                throw Timeout()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
    private var window: Int64 { memoryMinutes() &* 60_000 }
    public func openConversation() -> String? { diary.openConversation(at:now(),windowMs:window) }
    public func record(_ original: TurnRecord, fresh: Bool = false) {
        var t = original
        if t.conversation.isEmpty { t.conversation = diary.conversationAt(t.at,windowMs:fresh ? min(window,120_000) : window) }
        diary.record(t); changed(diary)
    }
    public func askFromPhone(_ question: String, conversation: String? = nil) -> String {
        let key = id()
        var t = TurnRecord(interactionId:key,at:now(),question:kotlinTrim(question))
        t.source = .phone; t.conversation = conversation ?? ""
        record(t); scheduleAnswer(key)
        return key
    }
    public func askAgain(_ key: String) {
        guard diary.turn(key) != nil else { return }
        diary.update(key) { t in
            t.answer = ""; t.problem = ""; t.remembered = []; t.actions = []; t.modelMs = 0
        }
        changed(diary); scheduleAnswer(key)
    }
    public func pastOf(_ key: String) -> [AssistantBrain.Exchange] {
        guard let t = diary.turn(key) else { return [] }
        return diary.past(t.conversation,before:key).map { old in
            let onlyActed = !old.actions.isEmpty && old.answer.utf8.elementsEqual(old.actions.map(\.what).joined(separator:", ").utf8)
            return .init(question:old.question,answer:onlyActed ? "" : old.answer,actions:old.actions)
        }
    }
    private func scheduleAnswer(_ key: String) {
        launch { await self.answerHere(key) }
    }
    private func answerHere(_ key: String) async {
        guard let turn = diary.turn(key) else { return }
        let start = now(), phone = turn.source == .phone
        let note = turn.source == .liveAI ? "This is Live AI: a continuous conversation while the wearer shows you what they see. The image is the camera's view right now." +
            (detailed() ? " The wearer asked for detailed answers: explain fully, with the details you can see, still in speech." : " Answer briefly and naturally; speak only about what matters to the question.") : ""
        let request = Request(question:turn.question,language:language(phone),phone:phone,note:note,past:pastOf(key),
                              image:turn.image.isEmpty ? nil : try? loadImage(turn.image))
        do {
            let reply = try await budget(60_000) { [answer] in try await answer(request) }
            let elapsed = now() &- start
            diary.update(key) { t in
                t.answer = reply.text; t.problem = ""; t.remembered = reply.remembered
                t.actions = reply.actions; t.modelMs = elapsed
            }
        } catch {
            let why = error is Timeout ? "no answer in 60 s" : Self.why(error)
            log("The model did not answer in the app: " + why)
            let elapsed = now() &- start
            diary.update(key) { t in t.problem = why; t.modelMs = elapsed }
        }
        changed(diary)
    }
    private static func why(_ e: Error) -> String { (e as? AssistantBrain.Failure)?.message ?? e.localizedDescription }

    public func writeLines(_ date: String) {
        let turns = diary.turns.filter { day($0.at) == date && !kotlinIsBlank($0.answer) && ($0.problem.isEmpty || $0.problem == "too late for the glasses") }
        guard let last = turns.map(\.at).max() else { return }
        if let existing = diary.lines[date], existing.writtenAt > last { return }
        guard now() &- last >= window, failed[date] != last, hasModel(), writing.insert(date).inserted else { return }
        let text = turns.map { t in
            let how: String
            switch t.source {
            case .phone: how = " (written in the app)"
            case .liveAI: how = " (during Live AI, showing the camera)"
            case .glasses: how = t.image.isEmpty ? "" : " (with a photo of what they were looking at)"
            }
            return "Q\(how): \(t.question)\nA: \(t.answer)"
        }.joined(separator:"\n\n")
        launch { await self.write(date,text,last) }
    }
    private func write(_ date: String, _ text: String, _ last: Int64) async {
        defer { writing.remove(date) }
        do {
            let result = try await dayLines(text,language(true))
            diary.setLines(date:date,text:result); failed.removeValue(forKey:date); changed(diary)
        } catch {
            failed[date] = last; log("The day's lines for \(date) were not written: " + Self.why(error))
        }
    }
}

