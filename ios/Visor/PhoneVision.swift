import Foundation
import VisorCore

enum PhoneVisionIntent: Sendable {
    case currentView, recentOrCapture, recentOnly

    static func needsDetail(_ question: String) -> Bool {
        question.range(of: #"(?i)\b(?:read|translate|text|price|how much|label|sign|numbers?|letters?|small print)\b"#,
                       options: .regularExpression) != nil
    }

    static func classify(_ question: String) -> Self? {
        let words = question.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "what's", with: "what is")
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        func matches(_ pattern: String) -> Bool {
            words.range(of: pattern, options: .regularExpression) != nil
        }
        // Calendar references and named translation inputs do not refer to the camera.
        if matches(#"\b(?:this|that) (?:week|month|year|season|morning|evening|afternoon)\b"#)
            || matches(#"\btranslate (?:the word|the phrase|the sentence)\b"#) { return nil }
        if matches(#"\b(?:take|capture) (?:a|another|a new) (?:photo|picture)\b"#) { return .currentView }
        if matches(#"\b(?:the|this|that|my|last|recent) (?:photo|picture|image)\b"#) {
            return .recentOnly
        }
        if matches(#"\b(?:what am i (?:looking at|seeing|holding)|what (?:can|do) you see|(?:what is|describe) (?:in front of me|around me))\b"#) {
            return words.hasSuffix(" now") ? .currentView : .recentOrCapture
        }
        if matches(#"\b(?:look at|read|translate|identify|describe) (?:the|a) (?:label|sign|menu|price|bird|plant|object|building|writing|text|small print)\b"#) {
            return .recentOrCapture
        }
        if matches(#"\b(?:tell me about|can you see|what kind of [a-z]+ is|what type of [a-z]+ is) (?:this|that|these|those)\b"#) {
            return .recentOrCapture
        }
        if matches(#"\b(?:look at|read|translate|identify|describe|explain) (?:this|that|these|those)\b"#)
            || matches(#"\b(?:what (?:is|are)|how much (?:is|are)|what colou?r (?:is|are)) (?:this|that|these|those)\b"#)
            || matches(#"\bwhat does (?:this|that)\b.*\bsay\b"#) {
            return .recentOrCapture
        }
        return nil
    }
}

@MainActor
final class PhoneVision {
    weak var media: MediaModel?
    weak var connection: GlassesConnection?

    func answer(_ question: String) async throws -> String? {
        guard let intent = PhoneVisionIntent.classify(question) else { return nil }
        if intent == .recentOnly {
            return "For a new photo, ask what am I looking at, or say read this."
        }
        guard let connection, let media, connection.state.link == .ready else {
            return "Connect the glasses so I can take a photo."
        }
        let jpeg: Data
        do { jpeg = try await media.photoForQuestion(connection) }
        catch is CancellationError { throw CancellationError() }
        catch { return "I could not get a new photo. " + error.localizedDescription }
        try Task.checkCancellation()
        guard self.connection === connection, connection.state.link == .ready, !jpeg.isEmpty else {
            return "I could not verify the new photo."
        }
        return try await ChatGptSession.shared.ask(question, imageJPEG: jpeg)
    }
}
