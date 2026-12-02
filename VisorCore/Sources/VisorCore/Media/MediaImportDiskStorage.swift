import Crypto
import Foundation

public struct MediaImportDiskStorage: MediaImportStorage {
    private let library: MediaPicturesStorage
    private let work: URL

    public init(library: MediaPicturesStorage, work: URL) {
        self.library = library
        self.work = work
    }

    public static func userPictures(work: URL) throws -> Self {
        try Self(library: .userPictures(), work: work)
    }

    public func savePreview(_ source: URL, id: String) throws -> URL {
        let folder = work.appendingPathComponent("previews", isDirectory: true)
        let id = try self.id(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent(id + ".jpg")
        // MediaImport only calls this for verified JPEGs smaller than 500 KB.
        try Data(contentsOf: source).write(to: output, options: .atomic)
        return output
    }

    public func removePreview(_ url: URL) {
        let folder = work.appendingPathComponent("previews", isDirectory: true).standardizedFileURL
        if url.deletingLastPathComponent().standardizedFileURL == folder {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public func stage(_ source: URL, capture: Capture, id asset: String) throws {
        let folder = work.appendingPathComponent("assembly", isDirectory: true)
            .appendingPathComponent(try id(capture.handle), isDirectory: true)
        guard let part = MediaAssembly.partName(asset: asset, main: capture.main?.id,
                                               motion: capture.motion?.id, imu: capture.imu?.id,
                                               frames: capture.frames?.id) else {
            throw ProtocolError.invalidArgument("Unlisted capture component")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // Manifest names and payloads are stable across retries. Once a verified part
        // arrives, a redundant copy can yield to the existing one.
        let manifest = Manifest(handle: capture.handle, takenAtMs: capture.takenAtMillis,
                                video: capture.isVideo, landscape: capture.landscape,
                                steadiness: capture.steadiness, main: capture.main?.id,
                                motion: capture.motion?.id, imu: capture.imu?.id, frames: capture.frames?.id)
        let output = folder.appendingPathComponent(part)
        if FileManager.default.fileExists(atPath: output.path) { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: folder.appendingPathComponent("manifest.json"), options: .atomic)
        _ = try MediaPicturesStorage(folder: folder).save(source, named: part)
    }

    public func saveLoose(_ source: URL, format: MediaAssembly.Format, takenAtMs: Int64) throws {
        let name = MediaAssembly.fileName(format: format, takenAtMs: takenAtMs)
        _ = try library.save(source, named: name, takenAtMs: takenAtMs)
    }

    public func saveBugReport(_ source: URL, takenAtMs: Int64) throws {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let time = Date(timeIntervalSince1970: Double(takenAtMs) / 1000)
        let name = "Visor_bugreport_" + formatter.string(from: time) + ".zip"
        _ = try library.save(source, named: name, takenAtMs: takenAtMs)
    }

    private func id(_ value: String) throws -> String {
        guard !value.isEmpty else { throw ProtocolError.invalidArgument("Empty capture identifier") }
        if let identifier = UUID(uuidString: value) { return identifier.uuidString.lowercased() }
        let digest = Crypto.SHA256.hash(data: Data(value.utf8))
        return "handle-" + digest.map { String(format: "%02x", Int($0)) }.joined()
    }

    private struct Manifest: Encodable {
        let handle: String
        let takenAtMs: Int64?
        let video, landscape: Bool
        let steadiness: Int
        let main, motion, imu, frames: String?
    }
}
