import Foundation

/// The app owns the claim key and the deadline for its response.
public struct AppClaim {
    public let app: String, key: Any
    public init(app: String, key: Any) { self.app = app; self.key = key }
}
public struct AppAnswer {
    public let text: String, listen: Bool
    public init(text: String, listen: Bool) { self.text = text; self.listen = listen }
}
public protocol AppVoices {
    func claim(_ question: String) -> AppClaim?
    func answer(_ claim: AppClaim, id: String, question: String, intent: String, budgetMs: Int64) async throws -> AppAnswer?
}
public struct AppTool {
    public let name, app, help: String
    public let schema: KJson
    public let run: (KJson) async throws -> (text: String, isError: Bool)
    public init(name: String, app: String, help: String, schema: KJson,
                run: @escaping (KJson) async throws -> (text: String, isError: Bool)) {
        self.name = name; self.app = app; self.help = help; self.schema = schema; self.run = run
    }
}
public protocol AppTools { func tools() -> [AppTool] }

public struct AssistantConversation: Equatable {
    public let key, sender, app: String
    public init(key: String, sender: String, app: String) { self.key = key; self.sender = sender; self.app = app }
}
public protocol AssistantMessaging {
    func lastAnnounced() -> AssistantConversation?
    func reply(to conversation: AssistantConversation, text: String) -> String?
    func chats() -> [HandsetChat]
}

public struct PhoneDone {
    public let app, playing, gaveUp: String
    public let failure: String?, opened, tapToOpen: Bool
    public init(app: String, failure: String? = nil, opened: Bool = false, tapToOpen: Bool = false,
                playing: String = "", gaveUp: String = "") {
        self.app = app; self.failure = failure; self.opened = opened; self.tapToOpen = tapToOpen
        self.playing = playing; self.gaveUp = gaveUp
    }
}
public struct NowPlaying {
    public let app, title, artist: String
    public let playing: Bool, unknown: String?
    public init(app: String = "", title: String = "", artist: String = "", playing: Bool = false, unknown: String? = nil) {
        self.app = app; self.title = title; self.artist = artist; self.playing = playing; self.unknown = unknown
    }
}
public enum MediaControl: String, CaseIterable {
    case pause, resume, next, previous, stop, restart
    var words: (what: String, done: String) {
        switch self {
        case .pause: return ("Pause", "the music is paused")
        case .resume: return ("Resume", "the music plays again")
        case .next: return ("Next track", "the next track plays")
        case .previous: return ("Previous track", "the previous track plays")
        case .stop: return ("Stop", "the music has stopped")
        case .restart: return ("Start over", "the track starts over")
        }
    }
    public func action(_ done: PhoneDone) -> DiaryAction {
        DiaryAction(server: done.app, what: words.what, ok: done.failure == nil, kind: rawValue, subject: "")
    }
}
public protocol AssistantPhone {
    func directions(_ destination: String, mode: String) async -> PhoneDone
    func play(_ query: String, app: String) async -> PhoneDone
    func control(_ action: MediaControl) async -> PhoneDone
    func nowPlaying() -> NowPlaying
}
public struct PhoneTools {
    public let phone: AssistantPhone
    public init(phone: AssistantPhone) { self.phone = phone }
    public static func catalogue() throws -> KJson {
        guard let url = Bundle.module.url(forResource: "AssistantAppsCatalogue", withExtension: "json") else {
            throw ProtocolError.format("AssistantAppsCatalogue.json missing")
        }
        return try KJson.parse(String(contentsOf: url, encoding: .utf8))
    }

    private func told(_ done: PhoneDone, _ action: DiaryAction, _ success: @autoclosure () -> String) -> HandsetOutcome {
        if let failure = done.failure {
            let why = [done.gaveUp, failure].filter { !$0.isEmpty }.joined(separator: "; ")
            return HandsetOutcome("It did not work: \(why).", true, action)
        }
        return HandsetOutcome(success(), false, action)
    }

    public func run(_ name: String, input: KJson) async -> HandsetOutcome? {
        func string(_ key: String) -> String {
            guard let v = input[key] else { return "" }
            return kotlinTrim(v.content ?? mcpJsonText(v))
        }
        switch name {
        case "directions":
            let to = string("destination")
            guard !to.isEmpty else { return HandsetOutcome("no destination", true) }
            let done = await phone.directions(to, mode: string("mode"))
            let app = done.app.isEmpty ? "the map app" : done.app
            let action = DiaryAction(server: done.app, what: "Directions · \(to)", ok: done.failure == nil && !done.tapToOpen, kind: name, subject: to)
            return told(done, action, done.tapToOpen ? "The route to \(to) waits in a notification on the phone; tapping it opens \(app)." :
                            "The route to \(to) is open in \(app) on the phone; the wearer starts it there.")
        case "play_media":
            let query = string("query"), done = await phone.play(query, app: string("app"))
            let why = done.gaveUp.isEmpty ? "" : ": \(done.gaveUp)"
            let message: String
            if done.tapToOpen {
                message = "Nothing is playing yet\(why). \(done.app) needs a tap: a notification on the phone opens it on the search."
            } else if done.opened {
                message = "Nothing is playing yet\(why). \(done.app) is open on the phone on the search; the wearer picks the song there."
            } else if !done.playing.isEmpty {
                message = "Playing in \(done.app): \(done.playing)."
            } else { message = "Playing in \(done.app)." }
            let action = DiaryAction(server: done.app, what: query.isEmpty ? "Play" : "Play · \(query)",
                                     ok: done.failure == nil && !done.opened && !done.tapToOpen, kind: name, subject: query)
            return told(done, action, message)
        case "media_control":
            guard let control = MediaControl(rawValue: string("action").lowercased()) else { return HandsetOutcome("unknown action", true) }
            let done = await phone.control(control)
            return told(done, control.action(done), "Done: \(control.words.done).")
        case "now_playing":
            let now = phone.nowPlaying()
            let line = (now.playing ? "Playing" : "Paused") + " in \(now.app): " + (now.title.isEmpty ? "an untitled item" : now.title)
            return HandsetOutcome(now.unknown ?? (line + (now.artist.isEmpty ? "" : " by \(now.artist)")))
        default: return nil
        }
    }
}
