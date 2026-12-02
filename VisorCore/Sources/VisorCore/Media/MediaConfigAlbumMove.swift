/// File identity stays with the platform adapter when an album changes.
public protocol MediaAlbumStorage {
    associatedtype FileID
    func files(video: Bool, matching pattern: String) throws -> [(id: FileID, path: String)]
    func relocate(_ id: FileID, to path: String) throws -> Bool
}

extension MediaAlbumLayout {
    /// Process one layout change synchronously, on the storage adapter's serial queue.
    public func moveFiles<S: MediaAlbumStorage>(to next: Self, using store: S,
                                                note: (String) -> Void) {
        let photoDest = next.path(video: false) + "/"
        let videoDest = next.path(video: true) + "/"
        for source in moveSources(to: next) {
            let from = source + "/"
            var moved = 0
            var failed = 0
            let pattern = selectionPattern(video: source != path(video: false))
            for video in [false, true] {
                let dest = video ? videoDest : photoDest
                if dest == from { continue }
                do {
                    let rows = try store.files(video: video, matching: pattern)
                    for row in rows {
                        guard row.path.utf16.count >= from.utf16.count else {
                            failed += 1
                            continue
                        }
                        let suffix = String(decoding: row.path.utf16.dropFirst(from.utf16.count), as: UTF16.self)
                        if (try? store.relocate(row.id, to: dest + suffix)) == true { moved += 1 }
                        else { failed += 1 }
                    }
                } catch { note("Could not list \(from): \(error.localizedDescription)") }
            }
            if moved > 0 || failed > 0 {
                let target = photoDest == videoDest ? photoDest : photoDest + " and " + videoDest
                note("Moved \(moved) files from \(from) to \(target)" +
                     (failed == 0 ? "" : ", \(failed) did not move"))
            }
        }
    }

    public func follow<S: MediaAlbumStorage>(file: S.FileID, originalPath: String, video: Bool,
                                             using store: S, note: (String) -> Void) {
        let destination = path(video: video)
        guard destination != originalPath else { return }
        do { _ = try store.relocate(file, to: destination) }
        catch { note("Could not move a new file from \(originalPath) to \(destination): \(error.localizedDescription)") }
    }
}
