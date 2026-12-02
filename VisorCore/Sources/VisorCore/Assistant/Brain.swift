import Foundation

public enum VisorCameraCommand: String {
    case takePhoto = "take_photo", recordVideo = "record_video"
    case recordHyperlapse = "record_hyperlapse", stopRecording = "stop_recording"
}

public enum AssistantBrain {
    public static func cameraKeyword(_ question: String, language: String) -> VisorCameraCommand? {
        guard language == "en" || language == "vi" else { return nil }
        let lower = question.precomposedStringWithCanonicalMapping.lowercased()
        let trimmed = kotlinTrim(kotlinTrimEnd(kotlinTrim(lower)) { $0 == 46 || $0 == 33 })
        let spaced = spaces.replaceAll(trimmed, " ")
        switch wakePrefix.replaceAll(spaced, "") {
        case "chụp", "chụp ảnh", "chụp hình", "take photo", "take a photo", "take picture", "take a picture": return .takePhoto
        case "quay video", "quay phim", "bắt đầu quay video", "bắt đầu quay phim", "record video", "record a video", "start recording", "start recording video": return .recordVideo
        case "quay hyperlapse", "bắt đầu quay hyperlapse", "record hyperlapse", "start hyperlapse", "start recording hyperlapse": return .recordHyperlapse
        case "dừng quay", "dừng quay video", "dừng quay phim", "dừng quay hyperlapse", "stop recording", "stop recording video", "stop recording hyperlapse", "stop hyperlapse": return .stopRecording
        default: return nil
        }
    }

    public static func spoken(_ text: String) -> String {
        let cited = citation.replaceAll(text, "")
        let linked = link.replaceAll(cited, "$1")
        let plain = address.replaceAll(linked, "")
        return punctuation.replaceAll(gaps.replaceAll(plain, " "), "$1")
    }

    public struct Exchange {
        public var question: String
        public var answer: String
        public var actions: [DiaryAction]
        public init(question: String, answer: String, actions: [DiaryAction] = []) {
            self.question = question; self.answer = answer; self.actions = actions
        }
        var told: String {
            guard !actions.isEmpty else { return answer }
            let notes = actions.map { action in
                (action.server.isEmpty ? "Phone" : action.server) + " · " + action.what + ", " + (action.ok ? "done" : "failed")
            }
            return answer + " [Visor: " + notes.joined(separator: "; ") + "]"
        }
    }
    public struct Request {
        public let question: String
        public let history: [Exchange]
        public let tokens: Int
        public let search: Bool
    }
    /// Set toolsRan when a tool has executed. A retry after that could repeat the side effect.
    public struct Failure: Error {
        public let message: String
        public let toolsRan: Bool
        public init(_ message: String, toolsRan: Bool = false) { self.message = message; self.toolsRan = toolsRan }
    }
    public static func modelAnswer(question: String, past: [Exchange], phone: Bool, search: Bool,
                                   ask: (Request) async throws -> String,
                                   markCannotSearch: () -> Void) async throws -> String {
        func request(_ withSearch: Bool) -> Request {
            Request(question: question, history: Array(past.suffix(12)), tokens: phone ? 900 : 400, search: withSearch)
        }
        let reply: String
        do {
            reply = try await ask(request(search))
        } catch let error as Failure {
            guard search, !error.toolsRan, [400,404,422].contains(where: {
                error.message.hasPrefix("the model answered \($0):")
            }) else { throw error }
            reply = try await ask(request(false))
            markCannotSearch()
        }
        let text = kotlinTrim(note.replaceAll(search ? spoken(reply) : reply, ""))
        guard !text.isEmpty else { throw Failure("the model gave an empty answer") }
        return text
    }

    private static let spaces = try! javaRegex(#"[\s\p{Z}]+"#)
    private static let wakePrefix = try! javaRegex("^hey meta(?:, ?| )")
    private static let citation = try! javaRegex(#"\s*\(\s*\[[^\]]*\]\([^)]*\)\s*\)|\s*\[\[?\d+\]?\]\([^)]*\)"#)
    private static let link = try! javaRegex(#"\[([^\]]+)\]\(https?://[^)]*\)"#)
    private static let address = try! javaRegex(#"\s*\(?https?://[^\s)]+\)?"#)
    private static let gaps = try! javaRegex(#"[ \t]{2,}"#)
    private static let punctuation = try! javaRegex(#" +([.,;:!?])"#)
    private static let note = try! javaRegex(#"\s*\[Visor:[^\]]*\]"#)
}

