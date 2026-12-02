import Foundation

public enum HandsetRequest: Equatable {
    case call(String, String, Bool), text(String, String, String), recentCalls(Int, Bool)
    case findPhone(Bool), location, status, calendar(Int, Int)
}

public struct HandsetDone {
    public let text, subject: String
    public let failed, asked: Bool
    public init(_ text: String, failed: Bool = false, subject: String = "", asked: Bool = false) {
        self.text = text; self.failed = failed; self.subject = subject; self.asked = asked
    }
}

public struct HandsetLine {
    public let sender, text: String
    public let milliseconds: Int64
    public init(sender: String, text: String, milliseconds: Int64) {
        self.sender = sender; self.text = text; self.milliseconds = milliseconds
    }
}

public struct HandsetChat {
    public let key, sender, app: String
    public let group, canReply: Bool
    public let lines: [HandsetLine]
    public init(key: String, sender: String, app: String, group: Bool, canReply: Bool, lines: [HandsetLine]) {
        self.key = key; self.sender = sender; self.app = app
        self.group = group; self.canReply = canReply; self.lines = lines
    }
}

/// The platform owns permissions and side effects. Nil chats signals absent notification access.
public protocol HandsetHost {
    func perform(_ request: HandsetRequest) async -> HandsetDone
    func chats() -> [HandsetChat]?
    func reply(to chat: HandsetChat, text: String) -> String?
}

public struct HandsetOutcome {
    public let text: String, failed: Bool, action: DiaryAction?
    init(_ text: String, _ failed: Bool = false, _ action: DiaryAction? = nil) {
        self.text = text; self.failed = failed; self.action = action
    }
}

public struct HandsetTools {
    public static func catalogue() throws -> KJson {
        guard let url = Bundle.module.url(forResource: "HandsetCatalogue", withExtension: "json") else {
            throw ProtocolError.format("HandsetCatalogue.json missing")
        }
        return try KJson.parse(String(contentsOf: url, encoding: .utf8))
    }

    let host: HandsetHost
    let now: () -> Date
    let zone: TimeZone
    public init(host: HandsetHost, now: @escaping () -> Date = Date.init, zone: TimeZone = .current) {
        self.host = host; self.now = now; self.zone = zone
    }

    private func acted(_ done: HandsetDone, _ what: String, _ kind: String, _ requested: String) -> HandsetOutcome {
        if done.asked { return HandsetOutcome(done.text) }
        let whom = done.subject.isEmpty ? requested : done.subject
        return HandsetOutcome(done.text, done.failed, DiaryAction(server: "", what: "\(what) · \(whom)", ok: !done.failed, kind: kind, subject: whom))
    }

    public func run(_ name: String, input: KJson) async -> HandsetOutcome? {
        func string(_ key: String) -> String {
            guard let value = input[key] else { return "" }
            return kotlinTrim(value.content ?? mcpJsonText(value))
        }
        func number(_ key: String, _ fallback: Int) -> Int {
            // Android Number.intValue narrows integer literals. A numeric string goes through Double.intValue.
            if case .literal(let token) = input[key], let integer = Int64(token) {
                return Int(Int32(truncatingIfNeeded: integer))
            }
            guard let value = input[key]?.content, let number = kotlinToDouble(value) else { return fallback }
            if number.isNaN { return 0 }
            return Int(min(Double(Int32.max), max(Double(Int32.min), number)))
        }
        func bool(_ key: String) -> Bool { input[key]?.content?.lowercased() == "true" }
        let to = string("to"), message = string("text")
        let request: HandsetRequest
        switch name {
        case "call":
            let who = string("who")
            guard !who.isEmpty else { return HandsetOutcome("no one to call", true) }
            let done = await host.perform(.call(who, string("kind"), string("app").lowercased() == "whatsapp"))
            return acted(done, "Call", name, who)
        case "send_text":
            guard !to.isEmpty else { return HandsetOutcome("no one to text", true) }
            guard !message.isEmpty else { return HandsetOutcome("no message; ask the wearer what to say", true) }
            return acted(await host.perform(.text(to, string("kind"), message)), "Text", name, to)
        case "location": request = .location
        case "phone_status": request = .status
        case "calendar": request = .calendar(min(365,max(-7,number("from",0))), min(14,max(1,number("days",1))))
        case "recent_calls": request = .recentCalls(min(20,max(1,number("count",5))), bool("missed"))
        case "find_phone":
            let stop = bool("stop"), done = await host.perform(.findPhone(stop))
            let action = DiaryAction(server: "", what: "Ring the phone", ok: !done.failed, kind: name, subject: "")
            return HandsetOutcome(done.text, done.failed, stop ? nil : action)
        case "messages": return messages(string("from"))
        case "reply_message":
            guard !to.isEmpty else { return HandsetOutcome("no conversation named", true) }
            guard !message.isEmpty else { return HandsetOutcome("no reply; ask the wearer what to say", true) }
            return reply(to, string("app"), message)
        default: return nil
        }
        let done = await host.perform(request)
        return HandsetOutcome(done.text, done.failed)
    }

    private static let noListener = HandsetOutcome("Visor cannot see the phone's notifications. Tell the wearer to allow Notification access in Visor, Settings > Phone access.", true)

    private func plain(_ s: String) -> String {
        let marks: Set<Unicode.GeneralCategory> = [.spacingMark, .nonspacingMark, .enclosingMark]
        return String(String.UnicodeScalarView(kotlinTrim(s).decomposedStringWithCanonicalMapping.unicodeScalars
            .filter { !marks.contains($0.properties.generalCategory) })).lowercased()
    }
    private func matches(_ chat: HandsetChat, _ what: String) -> Bool {
        let term = plain(what)
        return term.isEmpty || ([chat.sender,chat.app] + chat.lines.map(\.sender)).contains { plain($0).contains(term) }
    }
    private func clock(_ ms: Int64) -> String {
        let at = Date(timeIntervalSince1970: Double(ms) / 1000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = calendar.isDate(at, inSameDayAs: now()) ? "HH:mm" : "EEE d MMM HH:mm"
        return formatter.string(from: at)
    }
    private func messages(_ from: String) -> HandsetOutcome {
        guard let chats = host.chats() else { return Self.noListener }
        let found = chats.filter { matches($0, from) }
        if found.isEmpty {
            let suffix = from.isEmpty ? "" : " from \(from)"
            return HandsetOutcome("No messages\(suffix) in the phone's notifications.")
        }
        return HandsetOutcome(found.map { chat in
            let lines = chat.lines.map { "\(clock($0.milliseconds)) \($0.sender.isEmpty ? "the wearer" : $0.sender): \($0.text)" }
            return "[\(chat.app)] \(chat.sender)\(chat.group ? " (group)" : "")\(chat.canReply ? "" : " (no reply from here)"): " + lines.joined(separator: " / ")
        }.joined(separator: "\n"))
    }
    private func reply(_ to: String, _ app: String, _ message: String) -> HandsetOutcome {
        guard let chats = host.chats() else { return Self.noListener }
        let appTerm = plain(app)
        let found = chats.filter { matches($0, to) && (appTerm.isEmpty || plain($0.app).contains(appTerm)) }
        let exact = found.filter { plain($0.sender) == plain(to) }
        guard let chat = found.count == 1 ? found.first : exact.count == 1 ? exact.first : nil else {
            if found.isEmpty { return HandsetOutcome("No conversation with \(to) in the phone's notifications. For a text message, use send_text.") }
            let options = found.map { "\($0.sender) on \($0.app)" }.joined(separator: "; ")
            return HandsetOutcome("Several conversations match: \(options). Ask the wearer which one.")
        }
        guard chat.canReply else { return HandsetOutcome("\(chat.app) takes no reply from its notification.", true) }
        let why = host.reply(to: chat, text: message)
        let text = why.map { "The reply to \(chat.sender) did not go: \($0)." } ?? "Sent to \(chat.sender) on \(chat.app): \"\(message)\"."
        let act = DiaryAction(server: "", what: "Reply · \(chat.sender)", ok: why == nil, kind: "reply_message", subject: chat.sender)
        return HandsetOutcome(text, why != nil, act)
    }
}
