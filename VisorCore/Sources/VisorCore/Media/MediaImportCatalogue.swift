import Foundation

public protocol MediaImportStorage {
    func savePreview(_ source: URL, id: String) throws -> URL
    func removePreview(_ url: URL)
    func stage(_ source: URL, capture: Capture, id: String) throws
    func saveLoose(_ source: URL, format: MediaAssembly.Format, takenAtMs: Int64) throws
    func saveBugReport(_ source: URL, takenAtMs: Int64) throws
}

public enum MediaImportRequest: Equatable {
    case list
    case asset(handle: String, id: String)
    case delete(handle: String)
}

public struct MediaImportCatalogue {
    public private(set) var captures: [Capture] = []
    public private(set) var previews: [String: URL]
    public private(set) var savedCount = 0
    public private(set) var awaited: Set<String> = []
    private var listedFor: String?
    private var previewRequests: Set<String> = []
    private var deleteRequests: Set<String> = []
    private var best: [String: Float] = [:]
    private var seen: [String: Set<String>] = [:]
    private var lastAutoRefresh: Int64 = 0

    public init(previews: [String: URL] = [:]) { self.previews = previews }

    public mutating func ready(serial: String?, hasCamera: Bool) -> [MediaImportRequest] {
        if serial != listedFor {
            listedFor = serial
            captures.removeAll()
        }
        previewRequests.removeAll()
        deleteRequests.removeAll()
        return hasCamera ? [.list] : []
    }

    public mutating func service(_ type: Int, payload: [UInt8], storage: MediaImportStorage,
                                 kept: Set<String>, dismissed: Set<String>) -> [MediaImportRequest] {
        switch type {
        case CaptureService.capture:
            receivedCapture(payload)
        case CaptureService.listDone:
            return requestsAfterList(kept: kept, dismissed: dismissed)
        case CaptureService.deleteOK:
            removeCapture(deleteText(payload), storage: storage)
        case CaptureService.deleteFail:
            let fields = deleteText(payload).split(separator: ":", maxSplits: 1)
            if fields.count == 2 && fields[1].contains("No such capture") {
                removeCapture(String(fields[0]), storage: storage)
            }
        default: break
        }
        return []
    }

    private func deleteText(_ payload: [UInt8]) -> String {
        let bytes = payload.reversed().drop(while: { $0 == 0 }).reversed()
        return kotlinDecodeToString(Array(bytes))
    }

    public mutating func receivedCapture(_ payload: [UInt8]) {
        guard let capture = parseCapture(payload) else { return }
        captures.removeAll { $0.handle == capture.handle }
        captures.append(capture)
        captures.sort { $0.timestampNs > $1.timestampNs }
    }

    public mutating func requestsAfterList(kept: Set<String>, dismissed: Set<String>) -> [MediaImportRequest] {
        var requests: [MediaImportRequest] = []
        for capture in captures where kept.contains(capture.handle) || dismissed.contains(capture.handle) {
            if let deletion = deleteRequest(capture.handle) { requests.append(deletion) }
        }
        for capture in captures {
            guard let preview = capture.preview, previews[preview.id] == nil,
                  previewRequests.insert(preview.id).inserted else { continue }
            requests.append(.asset(handle: capture.handle, id: preview.id))
        }
        return requests
    }

    public mutating func captureSaved(_ handle: String, queue: inout MediaImportQueue) -> MediaImportRequest? {
        savedCount += 1
        queue.saved(handle)
        return deleteRequest(handle)
    }

    private mutating func deleteRequest(_ handle: String) -> MediaImportRequest? {
        deleteRequests.insert(handle).inserted ? .delete(handle: handle) : nil
    }

    public mutating func removeCapture(_ handle: String, storage: MediaImportStorage) {
        guard let index = captures.firstIndex(where: { $0.handle == handle }) else { return }
        if let preview = captures.remove(at: index).preview, let url = previews.removeValue(forKey: preview.id) {
            storage.removePreview(url)
        }
    }

    public mutating func expect(_ batch: [Capture]) {
        awaited = Set(batch.flatMap { $0.wanted.map(\.id) })
    }

    /// The receiver transfers ownership of the temporary file to this method.
    public mutating func keep(_ received: AirshipReceived, storage: MediaImportStorage,
                             queue: inout MediaImportQueue, nowMs: Int64, takenAtMs: Int64) throws -> [MediaImportRequest] {
        let id = received.offer.uuid
        defer {
            awaited.remove(id)
            try? FileManager.default.removeItem(at: received.file)
        }
        if received.offer.namespace == NAMESPACE_BUGREPORT {
            try storage.saveBugReport(received.file, takenAtMs: takenAtMs)
            return []
        }
        let capture = captures.first { $0.assets.contains { $0.id == id } }
        let wanted = capture?.wanted.contains { $0.id == id } == true
        let prefix = try readHeader(received.file)
        let format = MediaImportFiles.format(prefix)
        var requests: [MediaImportRequest] = []
        for action in MediaImportFiles.actions(namespace: received.offer.namespace, verified: received.verified,
                                              size: received.offer.size, format: format, listed: capture != nil,
                                              wanted: wanted) {
            switch action {
            case .preview:
                previews[id] = try storage.savePreview(received.file, id: id)
                if capture == nil && nowMs &- lastAutoRefresh > 3_000 {
                    lastAutoRefresh = nowMs
                    requests.append(.list)
                }
            case .damaged:
                if let capture, wanted {
                    markDelivered(capture.handle, id: id)
                    queue.report(.damaged, handle: capture.handle)
                }
            case .assemble:
                if let capture {
                    try storage.stage(received.file, capture: capture, id: id)
                    markDelivered(capture.handle, id: id)
                }
            case .saveLoose:
                if let format {
                    try storage.saveLoose(received.file, format: format, takenAtMs: takenAtMs)
                    savedCount += 1
                }
            case .skip, .bugReport: break
            }
        }
        return requests
    }

    private func readHeader(_ file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try handle.read(upToCount: 12) ?? Data()
    }

    private mutating func markDelivered(_ handle: String, id: String) {
        guard let i = captures.firstIndex(where: { $0.handle == handle }) else { return }
        let capture = captures[i]
        captures[i] = Capture(handle: capture.handle, kindCode: capture.kindCode,
                              assets: capture.assets.map { $0.id == id ? $0.asDelivered() : $0 },
                              timestampNs: capture.timestampNs, landscape: capture.landscape,
                              steadiness: capture.steadiness)
    }

    public mutating func progress(inFlight: Set<String>, transfers: [AirshipTransfer]) -> [String: Float?] {
        best = best.filter { inFlight.contains($0.key) }
        seen = seen.filter { inFlight.contains($0.key) }
        let byHandle = Dictionary(uniqueKeysWithValues: captures.map { ($0.handle, $0) })
        return Dictionary(uniqueKeysWithValues: inFlight.map { handle in
            (handle, byHandle[handle].flatMap { fraction($0, transfers: transfers) })
        })
    }

    private mutating func fraction(_ capture: Capture, transfers: [AirshipTransfer]) -> Float? {
        let wanted = capture.wanted
        let ids = Set(wanted.map(\.id))
        let moving = transfers.filter { ids.contains($0.uuid) }
        let movingIDs = Set(moving.map(\.uuid))
        let mine = seen[capture.handle, default: []].union(movingIDs)
        guard !mine.isEmpty else { return nil }
        seen[capture.handle] = mine
        let total = max(1, wanted.reduce(Int64(0)) { $0 &+ $1.size })
        let done = wanted.reduce(Int64(0)) { sum, asset in
            mine.contains(asset.id) && !movingIDs.contains(asset.id) ? sum &+ asset.size : sum
        }
        let bytes = moving.reduce(done) { $0 &+ $1.received }
        let fraction = max(best[capture.handle, default: 0], min(1, max(0, Float(bytes) / Float(total))))
        best[capture.handle] = fraction
        return fraction
    }
}
