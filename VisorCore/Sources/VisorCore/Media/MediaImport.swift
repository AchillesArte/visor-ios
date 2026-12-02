import Foundation

public enum MediaImportProblem: String, Error {
    case wifiStuck, wifiFailed, glassesDidNotJoin, noWifiSession, wifiOff, notAllowed
    case failed, cutOff, damaged, notSaved
}

public enum MediaImportEffect: Equatable {
    case cancel(UInt64, waitMs: Int64)
    case startWiFi(UInt64, captures: [String])
    case waitForBluetooth(UInt64, timeoutMs: Int64)
    case requestBluetooth(UInt64, captures: [String], timeoutMs: Int64)
    case saveStragglers(delayMs: Int64, olderThanMs: Int64)
}

/// Run on the same serial executor as the platform transfer callbacks.
/// Attempt identifiers keep late completions from taking ownership of a replacement.
public struct MediaImportQueue {
    public enum WiFiOutcome {
        case complete
        case incomplete
        case unavailable(MediaImportProblem)
        case failed
    }

    private enum Phase { case wifi, waiting(MediaImportProblem), bluetooth(MediaImportProblem) }
    private struct Attempt {
        let id: UInt64
        let handles: [String]
        var phase: Phase
    }

    private var sequence: UInt64 = 0
    private var attempt: Attempt?
    private var queued: Set<String> = []
    private var following: Set<String>?
    private var lastProgress: Int64 = 0
    private var awaySince: Int64?
    public private(set) var inFlight: Set<String> = []
    public private(set) var problem: MediaImportProblem?
    public private(set) var problemHandles: Set<String> = []
    public var importing: Bool { attempt != nil }
    public var overBluetooth: Bool {
        if case .bluetooth? = attempt?.phase { return true }
        return false
    }

    public init() {}

    public static func fresh(_ captures: [Capture], kept: Set<String>, dismissed: Set<String>) -> [Capture] {
        captures.filter { $0.isNew && $0.isMedia && !kept.contains($0.handle) && !dismissed.contains($0.handle) }
    }

    public mutating func importAllNew(_ handles: [String], nowMs: Int64, receiverActivityMs: Int64) -> [MediaImportEffect] {
        following = Set(handles)
        return enqueue(handles, nowMs: nowMs, receiverActivityMs: receiverActivityMs)
    }

    public mutating func listDone(fresh handles: [String], nowMs: Int64, receiverActivityMs: Int64) -> [MediaImportEffect] {
        guard let asked = following, !importing else { return [] }
        let more = handles.filter { !asked.contains($0) }
        following = more.isEmpty ? nil : asked.union(more)
        return enqueue(more, nowMs: nowMs, receiverActivityMs: receiverActivityMs)
    }

    public mutating func enqueue(_ handles: [String], nowMs: Int64, receiverActivityMs: Int64) -> [MediaImportEffect] {
        guard !handles.isEmpty else { return [] }
        inFlight.formUnion(handles)
        var effects: [MediaImportEffect] = []
        if let attempt {
            if overBluetooth || nowMs &- max(lastProgress, receiverActivityMs) < 90_000 {
                queued.formUnion(handles)
                return []
            }
            effects.append(.cancel(attempt.id, waitMs: 15_000))
        }
        sequence &+= 1
        attempt = Attempt(id: sequence, handles: handles, phase: .wifi)
        lastProgress = nowMs
        awaySince = nil
        problem = nil
        problemHandles = []
        return effects + [.startWiFi(sequence, captures: handles)]
    }

    public mutating func progress(nowMs: Int64) { lastProgress = nowMs }

    public mutating func report(_ kind: MediaImportProblem, handle: String) {
        inFlight.remove(handle)
        if problem == nil { problem = kind }
        problemHandles.insert(handle)
    }

    public mutating func saved(_ handle: String) {
        inFlight.remove(handle)
        problemHandles.remove(handle)
        if problemHandles.isEmpty { problem = nil }
    }

    public mutating func wifiEnded(_ id: UInt64, outcome: WiFiOutcome, nowMs: Int64, hasMain: Set<String>,
                                   listed: [String]) -> [MediaImportEffect] {
        guard let current = attempt, current.id == id, case .wifi = current.phase else { return [] }
        let handles = Set(current.handles)
        switch outcome {
        case .complete: break
        case .incomplete:
            let missing = inFlight.intersection(handles).subtracting(hasMain)
            if !missing.isEmpty { setProblem(.cutOff, handles: missing.union(problemHandles)) }
        case .unavailable(let kind):
            if kind != .wifiOff && kind != .notAllowed {
                attempt?.phase = .waiting(kind)
                return [.waitForBluetooth(id, timeoutMs: 60_000)]
            }
            setProblem(kind, handles: handles)
        case .failed:
            setProblem(.failed, handles: handles)
        }
        return finish(current, nowMs: nowMs, hasMain: hasMain, listed: listed)
    }

    public mutating func bluetoothReady(_ id: UInt64) -> [MediaImportEffect] {
        guard let current = attempt, current.id == id, case .waiting(let why) = current.phase else { return [] }
        attempt?.phase = .bluetooth(why)
        return [.requestBluetooth(id, captures: current.handles, timeoutMs: 540_000)]
    }

    /// The adapter calls this on every Bluetooth state change and while the link is away.
    public mutating func bluetoothLink(_ id: UInt64, ready: Bool, nowMs: Int64) -> Bool {
        guard attempt?.id == id, overBluetooth else { return false }
        if ready { awaySince = nil; return false }
        if awaySince == nil { awaySince = nowMs }
        return nowMs &- (awaySince ?? nowMs) >= 30_000
    }

    public mutating func bluetoothEnded(_ id: UInt64, complete: Bool, ready: Bool, nowMs: Int64,
                                        hasMain: Set<String>, listed: [String]) -> [MediaImportEffect] {
        guard let current = attempt, current.id == id,
              let why = fallbackReason(current.phase) else { return [] }
        if !complete {
            let affected = Set(current.handles).intersection(inFlight).union(problemHandles)
            setProblem(ready ? why : .cutOff, handles: affected)
        }
        return finish(current, nowMs: nowMs, hasMain: hasMain, listed: listed)
    }

    public mutating func stop(hasMain: Set<String>) -> [MediaImportEffect] {
        inFlight.subtract(queued)
        queued.removeAll()
        guard let current = attempt else { return [] }
        attempt = nil
        awaySince = nil
        inFlight.formIntersection(hasMain)
        return [.cancel(current.id, waitMs: 15_000), .saveStragglers(delayMs: 90_000, olderThanMs: 45_000)]
    }

    private func fallbackReason(_ phase: Phase) -> MediaImportProblem? {
        switch phase {
        case .waiting(let why), .bluetooth(let why): return why
        case .wifi: return nil
        }
    }

    private mutating func setProblem(_ kind: MediaImportProblem, handles: Set<String>) {
        problem = kind
        problemHandles = handles
    }

    private mutating func finish(_ current: Attempt, nowMs: Int64, hasMain: Set<String>,
                                 listed: [String]) -> [MediaImportEffect] {
        awaySince = nil
        attempt = nil
        let remaining = queued
        queued.removeAll()
        inFlight.subtract(Set(current.handles).subtracting(hasMain))
        let cleanup: MediaImportEffect = .saveStragglers(delayMs: 90_000, olderThanMs: 45_000)
        if remaining.isEmpty {
            inFlight.formIntersection(hasMain)
            return [cleanup]
        }
        let next = listed.filter { remaining.contains($0) }
        inFlight.subtract(remaining.subtracting(next))
        return [cleanup] + enqueue(next, nowMs: nowMs, receiverActivityMs: nowMs)
    }
}

public enum MediaImportFiles {
    public enum Action: Equatable { case bugReport, preview, damaged, assemble, saveLoose, skip }

    public static func format(_ prefix: Data) -> MediaAssembly.Format? {
        let head = Array(prefix.prefix(12))
        if head.starts(with: [255, 216, 255]) { return .jpeg }
        guard head.count == 12, head[4..<8].elementsEqual("ftyp".utf8) else { return nil }
        let brand = String(decoding: head[8..<12], as: UTF8.self)
        return ["heic", "heix", "hevc", "mif1", "msf1", "heim", "heis"].contains(brand) ? .heic : .mp4
    }

    public static func actions(namespace: String, verified: Bool, size: Int64,
                               format: MediaAssembly.Format?, listed: Bool, wanted: Bool) -> [Action] {
        if namespace == NAMESPACE_BUGREPORT { return [.bugReport] }
        if !verified { return [.damaged] }
        var result: [Action] = []
        if format == .jpeg && size < 500_000 { result.append(.preview) }
        if wanted { result.append(.assemble) }
        else if !listed && (format == .heic || format == .mp4) { result.append(.saveLoose) }
        else if !listed && format == nil { result.append(.skip) }
        return result
    }

    public static func wifiFinished(nowMs: Int64, readyMs: Int64, receiverActivityMs: Int64,
                                    queueEmptyMs: Int64, hasTransfers: Bool, expecting: Bool,
                                    awaitedEmpty: Bool, lost: Bool) -> Bool {
        if lost { return true }
        if !hasTransfers && (expecting ? awaitedEmpty : queueEmptyMs > readyMs) { return true }
        return nowMs &- max(receiverActivityMs, readyMs) > 12_000 || nowMs &- readyMs > 1_800_000
    }
}

/// Stores a transfer without exposing a partially written file to the gallery.
public struct MediaPicturesStorage {
    public let folder: URL
    public init(folder: URL) { self.folder = folder }

    public static func userPictures() throws -> Self {
        let pictures = try FileManager.default.url(for: .picturesDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: false)
        return Self(folder: pictures.appendingPathComponent("Visor", isDirectory: true))
    }

    public func save(_ source: URL, named name: String, takenAtMs: Int64? = nil) throws -> URL {
        try validateFileName(name)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).partial")
        defer { try? files.removeItem(at: temporary) }
        try files.copyItem(at: source, to: temporary)
        if let takenAtMs {
            let date = Date(timeIntervalSince1970: Double(takenAtMs) / 1000)
            try files.setAttributes([.modificationDate: date], ofItemAtPath: temporary.path)
        }
        let base = name as NSString
        let stem = base.deletingPathExtension, ext = base.pathExtension
        for index in 0...10_000 {
            let suffix = index == 0 ? "" : "_\(index)"
            let leaf = stem + suffix + (ext.isEmpty ? "" : "." + ext)
            let destination = folder.appendingPathComponent(leaf)
            do { try files.moveItem(at: temporary, to: destination); return destination }
            catch {
                // A competing import may claim the same name between attempts.
                if !files.fileExists(atPath: destination.path) { throw error }
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private func validateFileName(_ name: String) throws {
        let forbidden = CharacterSet(charactersIn: "/\\:\"<>|?*").union(.controlCharacters)
        let stem = (name.split(separator: ".", maxSplits: 1).first.map(String.init) ?? "").uppercased()
        let reserved = ["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] }
        guard !name.isEmpty, !name.hasSuffix("."), !name.hasSuffix(" "),
              name.rangeOfCharacter(from: forbidden) == nil, !reserved.contains(stem) else {
            throw ProtocolError.invalidArgument("Invalid media file name")
        }
    }
}
