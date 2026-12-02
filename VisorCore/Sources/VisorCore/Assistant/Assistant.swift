import Foundation

/// Dispatch decisions from Assistant.dispatch. Callers supply effects for the handset, glasses and model.
public enum AssistantDispatch {
    public enum Route: Equatable {
        case cancelReply, sendReply(String), requestReply(String)
        case device, media(String), app, answer
    }

    public protocol TurnHandler {
        func cancelReply() async throws
        func sendReply(_ text: String) async throws
        func requestReply(_ text: String) async throws
        func handOver() async throws -> Bool
        func mediaControl(_ control: String) async throws
        func appAnswer() async throws
        func answer() async throws
    }

    public static func dispatch(_ route: Route, to handler: TurnHandler) async throws {
        switch route {
        case .cancelReply: try await handler.cancelReply()
        case .sendReply(let text): try await handler.sendReply(text)
        case .requestReply(let text): try await handler.requestReply(text)
        case .device:
            if try await !handler.handOver() { try await handler.answer() }
        case .media(let control): try await handler.mediaControl(control)
        case .app: try await handler.appAnswer()
        case .answer: try await handler.answer()
        }
    }

    public static func route(intent: String, transcript: String, content: String, now: Int64,
                             waitingUntil: Int64?, display: Bool, partner: Bool, claimApp: () -> Bool) -> Route {
        if let until = waitingUntil, now < until {
            if cancel.contains(intent) { return .cancelReply }
            return .sendReply(content.isEmpty ? transcript : content)
        }
        if intent == "IN:REPLY_MESSAGE" { return .requestReply(content) }
        if display && device.contains(intent) { return .device }
        if let control = media[intent] { return .media(control) }
        return !partner && claimApp() ? .app : .answer
    }

    public static func withoutWakeWord(_ text: String) -> String {
        kotlinTrim(wake.replaceAll(kotlinTrim(text), ""))
    }
    private static let wake = try! javaRegex(#"(?i)^((hey|hi|ehi|ei|ok|okay)?[ ,]*(meta|mata|metta|matta|meda)|(хей|хэй|хай|эй)([ ,]+(мета|мэта|метта|мэтта|это|вета))?|мета|мэта|метта|мэтта|вета|всем[ ,]+это)[ ,.!?]+"#)
    private static let cancel: Set<String> = ["IN:CANCEL", "IN:NEVER_MIND", "IN:STOP", "IN:NEGATE_INTENT", "IN:CANCEL_MESSAGE"]
    private static let device: Set<String> = [
        "IN:SET_VOLUME","IN:INCREASE_VOLUME","IN:DECREASE_VOLUME","IN:MUTE_VOLUME","IN:UNMUTE_VOLUME",
        "IN:SET_BRIGHTNESS","IN:INCREASE_BRIGHTNESS","IN:DECREASE_BRIGHTNESS","IN:MAXIMIZE_BRIGHTNESS"
    ]
    private static let media = [
        "IN:PAUSE_MUSIC":"PAUSE", "IN:PAUSE_MEDIA":"PAUSE", "IN:PAUSE_PODCAST":"PAUSE", "IN:PAUSE_AUDIOBOOK":"PAUSE",
        "IN:RESUME_MUSIC":"RESUME", "IN:RESUME_MEDIA":"RESUME", "IN:RESUME_PODCAST":"RESUME",
        "IN:STOP_MUSIC":"STOP", "IN:STOP_MEDIA":"STOP", "IN:STOP_PODCAST":"STOP", "IN:STOP_AUDIOBOOK":"STOP",
        "IN:SKIP_TRACK_MUSIC":"NEXT", "IN:PLAY_NEXT_SONG":"NEXT",
        "IN:PREVIOUS_TRACK_MUSIC":"PREVIOUS", "IN:PLAY_PREVIOUS_SONG":"PREVIOUS",
        "IN:REPLAY_MUSIC":"RESTART", "IN:START_OVER_MEDIA":"RESTART"
    ]
}

