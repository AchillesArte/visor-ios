import Foundation

struct GlassesTool {
    let short, full, help: String
    let schema: KJson
    let generic: Bool
}
struct GlassesToolDescription {
    let help: String
    let schema: KJson
}
struct GlassesToolResult: Equatable {
    let text: String
    let isError: Bool
}

struct GlassesToolbox {
    typealias Call = (String, KJson) async throws -> GlassesToolResult
    typealias Describe = ([String]) async throws -> [String: GlassesToolDescription]
    let tools: [GlassesTool]
    let call: Call
    private let describe: Describe?

    private init(tools: [GlassesTool], call: @escaping Call, describe: Describe?) {
        self.tools = tools
        self.call = call
        self.describe = describe
    }

    init?(advertised: [String], call: @escaping Call, describe: Describe? = nil) {
        guard !advertised.isEmpty else { return nil }
        var tools: [GlassesTool] = []
        var seen = Set<Data>()
        for full in advertised where seen.insert(Data(full.utf8)).inserted {
            let method = Self.method(full)
            let clean = method.unicodeScalars.prefix(50).map { char -> String in
                switch char.value {
                case 48...57, 65...90, 97...122, 45, 95: return String(char)
                default: return "_"
                }
            }.joined()
            let base = "glasses_" + clean
            let short = tools.contains { $0.short == base } ? "\(base)_\(tools.count)" : base
            let known = Self.known[method]
            tools.append(GlassesTool(short: short, full: full,
                help: known?.help ?? "The glasses' own tool \(method). Pass the arguments it takes.",
                schema: known?.schema ?? Self.emptySchema, generic: known == nil))
        }
        self.init(tools: tools, call: call, describe: describe)
    }

    func described() async -> GlassesToolbox {
        let unknown = tools.filter(\.generic).map(\.full)
        guard !unknown.isEmpty, let describe, let found = try? await describe(unknown), !found.isEmpty else { return self }
        let newTools = tools.map { tool in
            guard let detail = found[tool.full] else { return tool }
            return GlassesTool(short: tool.short, full: tool.full, help: detail.help, schema: detail.schema, generic: false)
        }
        return GlassesToolbox(tools: newTools, call: call, describe: nil)
    }

    private static func method(_ full: String) -> String {
        full.lastIndex(of: ".").map { String(full[full.index(after: $0)...]) } ?? full
    }

    private static func text(_ value: KJson?) -> String {
        guard let value else { return "" }
        return value.content ?? mcpJsonText(value)
    }

    private static let emptySchema = KJson.object(KMap([("type", .string("object"))]))

    static func descriptions(_ json: String) -> [String: GlassesToolDescription] {
        let list = (try? KJson.parse(json))?["result"]?["tools"]?.array ?? []
        var descriptions: [String: GlassesToolDescription] = [:]
        for tool in list {
            let name = text(tool["name"])
            guard !name.isEmpty else { continue }
            let help = [text(tool["description"]), text(tool["title"])].first { !$0.isEmpty } ?? "The glasses' tool \(name)."
            let schema = tool["inputSchema"]?.object.map(KJson.object) ?? emptySchema
            let entry = GlassesToolDescription(help: help, schema: schema)
            descriptions[name] = entry
            let alias = method(name)
            if descriptions[alias] == nil { descriptions[alias] = entry }
        }
        return descriptions
    }

    static func result(_ json: String) -> GlassesToolResult {
        guard let reply = try? KJson.parse(json), reply.object != nil else {
            return GlassesToolResult(text: "unreadable answer from the glasses", isError: true)
        }
        if let error = reply["error"]?.object {
            let message = text(error["message"])
            return GlassesToolResult(text: message.isEmpty ? "failed" : message, isError: true)
        }
        guard let result = reply["result"]?.object else {
            return GlassesToolResult(text: "no result from the glasses", isError: true)
        }
        let words = (result["content"]?.array ?? []).map { text($0["text"]) }.filter { !$0.isEmpty }
        return GlassesToolResult(text: words.isEmpty ? "done" : words.joined(separator: "\n"),
                                 isError: text(result["isError"]).lowercased() == "true")
    }

    private struct Known {
        let help: String
        let schema: KJson
        init(_ help: String, _ props: [(String, String)] = [], _ required: [String] = []) {
            self.help = help
            var entries = KMap<KJson>()
            for (key, spec) in props {
                let parts = spec.split(separator: ":", maxSplits: 1)
                var prop = KMap<KJson>([("type", .string(String(parts[0])))])
                if parts.count == 2 { prop["enum"] = .array(parts[1].split(separator: "|").map { .string(String($0)) }) }
                entries[key] = .object(prop)
            }
            schema = .object(KMap([("type", .string("object")), ("properties", .object(entries)),
                                   ("required", .array(required.map(KJson.string)))]))
        }
    }

    private static let known: [String: Known] = [
        "setVolume": Known("Set the glasses' volume, 0 to 100.", [("percent", "integer")], ["percent"]),
        "getVolume": Known("Read the glasses' volume, 0 to 100."),
        "setDisplayBrightness": Known("Set the display brightness, 0 to 100.", [("percent", "integer")], ["percent"]),
        "getDisplayBrightness": Known("Read the display brightness, 0 to 100."),
        "setDoNotDisturb": Known("Turn do not disturb on or off.", [("enabled", "boolean")], ["enabled"]),
        "getDoNotDisturbState": Known("Say whether do not disturb is on."),
        "getBatteryLevel": Known("Read the glasses' battery level."),
        "getNowPlaying": Known("Read what is playing."),
        "pauseMusic": Known("Pause the music."),
        "resumeMusic": Known("Resume the music."),
        "stopMusic": Known("Stop the music."),
        "skipNext": Known("Skip to the next track."),
        "skipPrevious": Known("Go back to the previous track."),
        "setShuffle": Known("Turn shuffle on or off.", [("enabled", "boolean")], ["enabled"]),
        "setRepeatMode": Known("Set repeat to off, all or one.", [("mode", "string:off|all|one")], ["mode"]),
        "likeCurrentTrack": Known("Like the track playing."),
        "startApp": Known("Open an app on the glasses by its Android package name.", [("packageName", "string")], ["packageName"]),
        "openUrl": Known("Open a web address in the glasses' browser.", [("url", "string")], ["url"]),
        "openMap": Known("Show a place on the glasses' map.", [("query", "string")], ["query"]),
        "searchPlaces": Known("Search for places near the wearer.", [("query", "string"), ("maxResults", "integer")], ["query", "maxResults"]),
        "navigateTo": Known("Start directions to a place, by coordinates.", [("latitude", "number"), ("longitude", "number"), ("destinationName", "string"), ("travelMode", "string:WALKING|DRIVING|BICYCLING|TRANSIT")], ["latitude", "longitude", "destinationName", "travelMode"]),
        "stopNavigation": Known("Stop the navigation."),
        "getNavStatus": Known("Say whether navigation is running."),
        "getNextManeuver": Known("Read the next turn of the route."),
        "camera_capture": Known("Take a photo with the glasses' camera and return where it is.", [("width", "integer"), ("height", "integer"), ("airshipUpload", "boolean")]),
    ]
}
