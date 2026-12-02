import Foundation

public enum TurnSource: String, Codable { case glasses = "GLASSES", phone = "PHONE", liveAI = "LIVE_AI" }

public struct DiaryAction: Equatable, Codable {
    public var server, what, kind, subject: String
    public var ok: Bool
    public init(server: String, what: String, ok: Bool, kind: String, subject: String) {
        self.server = server
        self.what = what
        self.ok = ok
        self.kind = kind
        self.subject = subject
    }
}

public struct TurnRecord: Equatable {
    public var interactionId: String
    public var at: Int64
    public var question: String
    public var answer = "", problem = ""
    public var modelMs: Int64 = 0, sentMs: Int64 = 0, playedMs: Int64 = -1
    public var image = "", conversation = "", session = ""
    public var source: TurnSource = .glasses
    public var remembered: [String] = []
    public var actions: [DiaryAction] = []
    public init(interactionId: String, at: Int64, question: String) {
        self.interactionId = interactionId
        self.at = at
        self.question = question
    }
}

public struct DiaryLines: Equatable {
    public let text: String
    public var writtenAt: Int64
}

public struct DiaryMemory: Equatable {
    public let id, text: String
    public let at: Int64
}

/// In-memory diary. All times are epoch milliseconds. The caller owns storage.
public struct Diary {
    public private(set) var turns: [TurnRecord] = []
    public private(set) var lines: [String: DiaryLines] = [:]
    public private(set) var memories: [DiaryMemory] = []
    private let day: (Int64) -> String
    private let now: () -> Int64
    private let uuid: () -> String

    public init(day: @escaping (Int64) -> String = Diary.localDay,
                now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                uuid: @escaping () -> String = { UUID().uuidString.lowercased() }) {
        self.day = day
        self.now = now
        self.uuid = uuid
    }

    mutating func load(turns: [TurnRecord], lines: [String: DiaryLines], memories: [DiaryMemory]) {
        self.turns = turns.sorted { $0.at < $1.at }
        self.lines = lines
        self.memories = memories
    }

    public static func localDay(_ millis: Int64) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(millis) / 1000))
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public mutating func record(_ turn: TurnRecord) { restore([turn]) }

    public mutating func update(_ id: String, _ change: (inout TurnRecord) -> Void) {
        for i in turns.indices where turns[i].interactionId.utf8.elementsEqual(id.utf8) {
            change(&turns[i])
        }
    }

    public func turn(_ id: String) -> TurnRecord? {
        turns.first { $0.interactionId.utf8.elementsEqual(id.utf8) }
    }

    @discardableResult public mutating func delete(_ ids: [String]) -> [TurnRecord] {
        let keys = Set(ids.map { Array($0.utf8) })
        let gone = turns.filter { keys.contains(Array($0.interactionId.utf8)) }
        turns.removeAll { keys.contains(Array($0.interactionId.utf8)) }
        let survivingDays = Set(turns.map { day($0.at) })
        for date in Set(gone.map({ day($0.at) })) {
            if survivingDays.contains(date) { lines[date]?.writtenAt = 0 }
            else { lines.removeValue(forKey: date) }
        }
        return gone
    }

    public mutating func restore(_ records: [TurnRecord]) {
        guard !records.isEmpty else { return }
        let ids = Set(records.map { Array($0.interactionId.utf8) })
        turns.removeAll { ids.contains(Array($0.interactionId.utf8)) }
        turns.append(contentsOf: records)
        turns.sort { $0.at < $1.at }
    }

    public func openConversation(at: Int64, windowMs: Int64) -> String? {
        guard let last = turns.last(where: { $0.source != .liveAI && !$0.conversation.isEmpty }) else { return nil }
        let delta = at &- last.at
        return delta >= 0 && delta <= windowMs ? last.conversation : nil
    }

    public func conversationAt(_ at: Int64, windowMs: Int64) -> String {
        openConversation(at: at, windowMs: windowMs) ?? uuid()
    }

    public func past(_ conversation: String, before: String? = nil) -> [TurnRecord] {
        let matching = turns.filter { $0.conversation.utf8.elementsEqual(conversation.utf8) }
        let end = before.flatMap { id in matching.firstIndex { $0.interactionId.utf8.elementsEqual(id.utf8) } } ?? matching.endIndex
        return matching[..<end].filter { !kotlinIsBlank($0.answer) && $0.problem.isEmpty }
    }

    public mutating func setLines(date: String, text: String) {
        lines[date] = DiaryLines(text: text, writtenAt: now())
    }

    @discardableResult public mutating func remember(_ text: String) -> DiaryMemory {
        let m = DiaryMemory(id: "m" + String(uuid().prefix(6)), text: kotlinTrim(text), at: now())
        memories.append(m)
        return m
    }

    @discardableResult public mutating func forget(_ id: String) -> DiaryMemory? {
        let match = memories.first { $0.id.utf8.elementsEqual(id.utf8) }
        memories.removeAll { $0.id.utf8.elementsEqual(id.utf8) }
        return match
    }

    public mutating func restoreMemory(_ m: DiaryMemory) {
        forget(m.id)
        memories.append(m)
        memories.sort { $0.at < $1.at }
    }
}
