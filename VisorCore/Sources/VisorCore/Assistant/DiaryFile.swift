import Foundation

/// The on-disk formats shared with the Android app. Object field order follows
/// the reference JVM HashMap, including Android JSONStringer's escaped forward slashes.
enum DiaryFile {
    static func quote(_ text: String) -> String {
        KxJson.quote(text).replacingOccurrences(of: "/", with: "\\/")
    }

    static func turn(_ t: TurnRecord) -> String {
        let memories = t.remembered.map(quote).joined(separator: ",")
        let actions = t.actions.map { a in
            object([("server", quote(a.server)), ("what", quote(a.what)), ("ok", String(a.ok)),
                    ("kind", quote(a.kind)), ("subject", quote(a.subject))])
        }.joined(separator: ",")
        return object([("id",quote(t.interactionId)),("at",String(t.at)),("question",quote(t.question)),("answer",quote(t.answer)),
                       ("problem",quote(t.problem)),("modelMs",String(t.modelMs)),("sentMs",String(t.sentMs)),("playedMs",String(t.playedMs)),
                       ("image",quote(t.image)),("conversation",quote(t.conversation)),("source",quote(t.source.rawValue)),("session",quote(t.session)),
                       ("remembered","[" + memories + "]"),("actions","[" + actions + "]")])
    }

    static func object(_ fields: [(String,String)]) -> String {
        var order = JavaHashMap()
        for (i,field) in fields.enumerated() { order.put(field.0,i) }
        return "{" + order.entries.map { quote($0.key) + ":" + fields[$0.value].1 }.joined(separator: ",") + "}"
    }

    static func day(_ turns: [TurnRecord], _ lines: DiaryLines?) -> String {
        var fields = [("turns", "[" + turns.map(turn).joined(separator: ",") + "]")]
        if let lines { fields += [("lines", quote(lines.text)), ("linesAt", String(lines.writtenAt))] }
        return object(fields)
    }

    static func memories(_ list: [DiaryMemory]) -> String {
        "[" + list.map { object([("id",quote($0.id)),("text",quote($0.text)),("at",String($0.at))]) }.joined(separator: ",") + "]"
    }

    // Android converts numeric strings via Java Double.longValue(), saturating at both limits.
    static func long(_ o: JO, _ key: String) -> Int64? {
        if let n = o.raw[key] as? NSNumber { return n.int64Value }
        guard let s = o.raw[key] as? String, let d = kotlinToDouble(s) else { return nil }
        if d.isNaN { return 0 }
        if d >= Double(Int64.max) { return .max }
        if d <= Double(Int64.min) { return .min }
        return Int64(d)
    }

    static func decodeTurn(_ o: JO) -> TurnRecord? {
        guard let id = try? o.getString("id"), let at = long(o,"at") else { return nil }
        var t = TurnRecord(interactionId: id, at: at, question: o.optString("question"))
        t.answer = o.optString("answer")
        t.problem = o.optString("problem")
        t.modelMs = long(o,"modelMs") ?? 0
        t.sentMs = long(o,"sentMs") ?? 0
        t.playedMs = long(o,"playedMs") ?? -1
        t.image = o.optString("image")
        t.conversation = o.optString("conversation")
        t.session = o.optString("session")
        t.source = TurnSource(rawValue: o.optString("source")) ?? .glasses
        t.remembered = o.optArray("remembered")?.raw.map { JO(["v": $0]).optString("v") } ?? []
        t.actions = o.optArray("actions")?.raw.compactMap { item in
            guard let fields = item as? [String:Any] else { return nil }
            let a = JO(fields)
            let ok = a.optString("ok").lowercased() != "false" && ((fields["ok"] as? Bool) ?? true)
            return DiaryAction(server: a.optString("server"), what: a.optString("what"), ok: ok,
                               kind: a.optString("kind"), subject: a.optString("subject"))
        } ?? []
        return t
    }
}

/// Serialises changes from one app instance. Each day and memory file is
/// replaced atomically. A failed write is retried on the next flush.
public actor DiaryStore {
    public private(set) var diary: Diary
    public let photos: URL
    private let days, memoryFile: URL
    private var savedDays: [String:String]
    private var savedMemory: String
    private let day: (Int64) -> String

    public init(directory: URL, day: @escaping (Int64) -> String = Diary.localDay) throws {
        self.day = day
        photos = directory.appendingPathComponent("photos")
        days = directory.appendingPathComponent("days")
        memoryFile = directory.appendingPathComponent("memories.json")
        let fm = FileManager.default
        try fm.createDirectory(at: days, withIntermediateDirectories: true)
        try fm.createDirectory(at: photos, withIntermediateDirectories: true)
        var records: [TurnRecord] = [], lines: [String:DiaryLines] = [:]
        var memory: [DiaryMemory] = []
        var saved: [String:String] = [:]
        for url in try fm.contentsOfDirectory(at: days, includingPropertiesForKeys: nil) where url.pathExtension == "json" {
            let date = url.deletingPathExtension().lastPathComponent
            guard Self.validDay(date), let data = try? Data(contentsOf: url),
                  let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any] else { continue }
            let o = JO(fields)
            let turns = try (o.optArray("turns")?.objects() ?? []).compactMap(DiaryFile.decodeTurn)
            let text = o.optString("lines")
            if !text.isEmpty { lines[date] = DiaryLines(text: text, writtenAt: DiaryFile.long(o,"linesAt") ?? 0) }
            records.append(contentsOf: turns)
            saved[date] = DiaryFile.day(turns, lines[date])
        }
        if let data = try? Data(contentsOf: memoryFile),
           let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String:Any]] {
            memory = (try? array.map {
                let o = JO($0)
                return try DiaryMemory(id: o.getString("id"), text: o.getString("text"), at: DiaryFile.long(o,"at") ?? 0)
            }) ?? []
        }
        diary = Diary(day: day)
        diary.load(turns: records, lines: lines, memories: memory)
        savedDays = saved
        savedMemory = DiaryFile.memories(memory)
    }

    private static func validDay(_ s: String) -> Bool {
        let b = Array(s.utf8)
        return b.count == 10 && b.enumerated().allSatisfy {
            ($0.offset == 4 || $0.offset == 7) ? $0.element == 45 : (48...57).contains($0.element)
        }
    }

    @discardableResult public func update<T>(_ change: (inout Diary) throws -> T) throws -> T {
        var next = diary
        let result = try change(&next)
        guard next.lines.keys.allSatisfy(Self.validDay), next.turns.allSatisfy({ Self.validDay(day($0.at)) }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        diary = next
        try flush()
        return result
    }

    public func flush() throws {
        let groups = Dictionary(grouping: diary.turns) { day($0.at) }
        let dates = Set(groups.keys).union(diary.lines.keys)
        for date in dates.sorted() {
            let text = DiaryFile.day(groups[date] ?? [], diary.lines[date])
            if text != savedDays[date] {
                try Self.write(text,to: days.appendingPathComponent(date + ".json"))
                savedDays[date] = text
            }
        }
        for date in Set(savedDays.keys).subtracting(dates) {
            let file = days.appendingPathComponent(date + ".json")
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            savedDays.removeValue(forKey: date)
        }
        let memory = DiaryFile.memories(diary.memories)
        if savedMemory != memory {
            try Self.write(memory,to: memoryFile)
            savedMemory = memory
        }
    }

    private static func write(_ text: String, to url: URL) throws {
        let tmp = url.appendingPathExtension(UUID().uuidString + ".tmp")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data(text.utf8).write(to: tmp)
        try replaceFile(from: tmp, to: url)
    }
}
