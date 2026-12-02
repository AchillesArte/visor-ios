import Foundation

public extension DiaryStore {
    /// Opens the modern store, then adopts any old last-30 file and its photos.
    static func open(directory: URL, legacyTurns: URL, legacyPhotos: URL) async throws -> DiaryStore {
        let store = try DiaryStore(directory: directory)
        try await store.adopt(legacyTurns: legacyTurns, legacyPhotos: legacyPhotos)
        return store
    }

    func adopt(legacyTurns: URL, legacyPhotos: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacyTurns.path) else { return }
        let data = try Data(contentsOf: legacyTurns)
        guard let entries = try JSONSerialization.jsonObject(with: data) as? [[String:Any]] else { throw CocoaError(.fileReadCorruptFile) }
        var records = entries.compactMap { DiaryFile.decodeTurn(JO($0)) }.sorted { $0.at < $1.at }
        var previous: Int64 = 0
        var conversation = ""
        var copied: [URL] = []
        for i in records.indices {
            let at = records[i].at
            if conversation.isEmpty || (at &- previous) > 600_000 {
                // A retry after a partial write retains the conversation identifier already saved.
                conversation = diary.turn(records[i].interactionId)?.conversation ?? UUID().uuidString.lowercased()
            }
            records[i].conversation = conversation
            previous = at
            let path = records[i].image
            records[i].image = ""
            guard !path.isEmpty else { continue }
            let old = URL(fileURLWithPath: path)
            let photo = photos.appendingPathComponent(old.lastPathComponent)
            if !fm.fileExists(atPath: old.path) {
                // Cleanup can be interrupted after copying the photo and saving the turn.
                if let previous = diary.turn(records[i].interactionId), Self.fileKey(previous.image) == Self.fileKey(photo.path),
                   fm.fileExists(atPath: photo.path) { records[i].image = photo.path }
                continue
            }
            guard try old.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            if !fm.fileExists(atPath: photo.path) { try fm.copyItem(at: old, to: photo) }
            records[i].image = photo.path
            if Self.directChild(old, of: legacyPhotos), !Self.directChild(old, of: photos) { copied.append(old) }
        }
        try update { $0.restore(records) }
        // Remove only successfully adopted cache files. Foreign cache entries and corrupt legacy input remain intact.
        for file in Set(copied) where fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
        try fm.removeItem(at: legacyTurns)
        if fm.fileExists(atPath: legacyPhotos.path), (try fm.contentsOfDirectory(atPath: legacyPhotos.path)).isEmpty,
           legacyPhotos.standardizedFileURL != photos.standardizedFileURL { try fm.removeItem(at: legacyPhotos) }
    }

    /// Delete photos no surviving turn refers to, confined to this diary's private photos directory.
    func forgetPhotos(_ removed: [TurnRecord]) throws {
        let kept = Set(diary.turns.map { Self.fileKey($0.image) })
        let fm = FileManager.default
        for path in Set(removed.map(\.image)) where !path.isEmpty && !kept.contains(Self.fileKey(path)) {
            let file = URL(fileURLWithPath: path)
            if Self.directChild(file, of: photos), fm.fileExists(atPath: file.path),
               try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { try fm.removeItem(at: file) }
        }
    }

    private static func fileKey(_ path: String) -> String {
        #if os(Windows)
        return URL(fileURLWithPath: path).standardizedFileURL.path.lowercased()
        #else
        return URL(fileURLWithPath: path).standardizedFileURL.path
        #endif
    }

    private static func directChild(_ file: URL, of directory: URL) -> Bool {
        fileKey(file.deletingLastPathComponent().resolvingSymlinksInPath().path) == fileKey(directory.resolvingSymlinksInPath().path)
    }
}
