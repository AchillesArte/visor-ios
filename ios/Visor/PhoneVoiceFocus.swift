import Foundation
import VisorCore

final class PhoneVoiceFocus: Responder {
    var hearing: Hearing?

    func respond(_ message: DataXMessage, _ connection: DataXConnection) async throws {
        try await hearing?.respond(message, connection)
    }

    func closed(_ channelId: Int, _ connection: DataXConnection) async throws {
        try await hearing?.closed(channelId, connection)
    }

    func answer(_ words: String) async throws -> String? {
        let command = words.lowercased().split(whereSeparator: { !$0.isLetter }).joined(separator: " ")
        let start: Bool
        switch command {
        case "start conversation focus", "conversation focus on", "turn on conversation focus": start = true
        case "stop conversation focus", "conversation focus off", "turn off conversation focus": start = false
        default: return nil
        }
        guard let hearing else { return "Connect the glasses first." }
        let current = await hearing.state
        if start && current.mode == .focus && current.run == .on { return "Conversation focus is on." }
        if !start && current.run == .off { return "Conversation focus is off." }
        if !start && current.mode != .focus { return "The glasses have not reported an active focus session." }
        let report = await hearing.reportNumber
        if start { try await hearing.start() } else { try await hearing.stop() }
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            guard await hearing.reportNumber > report else { continue }
            let state = await hearing.state
            if let refusal = state.refusal { return "The glasses declined. " + String(describing: refusal).replacingOccurrences(of: "_", with: " ") }
            if start && state.mode == .focus && state.run == .on { return "Conversation focus is on." }
            if !start && state.run == .off { return "Conversation focus is off." }
        }
        return "The glasses have not confirmed the change."
    }
}
