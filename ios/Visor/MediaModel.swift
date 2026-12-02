import Foundation
import CryptoKit
import Photos
import SwiftUI
import UIKit
import VisorCore

private struct GalleryError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One receiver and catalogue for the lifetime of a glasses session.
@MainActor
final class MediaModel: ObservableObject {
    let receiver: AirshipReceiver

    init(receiver: AirshipReceiver = AirshipReceiver(spool: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))) {
        self.receiver = receiver
        previews = Self.cachedPreviews()
    }

    /// Previews survive app launches: one file per capture handle in Caches.
    static var previewCache: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("glasses-previews", isDirectory: true)
    }

    static func cacheKey(_ handle: String) -> String {
        String(handle.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" })
    }

    private static func cachedPreviews() -> [String: URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: previewCache, includingPropertiesForKeys: nil)) ?? []
        var out: [String: URL] = [:]
        for f in files { out[f.deletingPathExtension().lastPathComponent] = f }
        return out
    }

    func previewURL(_ capture: Capture) -> URL? { previews[Self.cacheKey(capture.handle)] }
    private weak var connection: GlassesConnection?
    private var operation: Task<Void, Never>?
    private var entries: [String: Capture] = [:]
    var wifiPath: (any WifiPathProvider)?
    var wifiName = ""
    var wifiPassword = ""
    @Published var prefersWifi = UserDefaults.standard.object(forKey: "gallery.prefersWifi") as? Bool ?? true {
        didSet { UserDefaults.standard.set(prefersWifi, forKey: "gallery.prefersWifi") }
    }
    @Published private(set) var route = ""
    @Published private(set) var batch = ""
    private var listed = false
    @Published private(set) var captures: [Capture] = []
    @Published private(set) var previews: [String: URL] = [:]
    @Published private(set) var imported: URL?
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    @Published private(set) var progress: Double?
    @Published private(set) var canCancel = false

    func attach(_ conn: GlassesConnection) {
        connection = conn
        _ = conn.serviceData.observe { [weak self] packet in
            guard packet.serviceId == CaptureService.id else { return }
            Task { @MainActor in
                if packet.messageType == CaptureService.listDone { self?.listed = true }
                if packet.messageType == CaptureService.capture, let item = parseCapture(packet.payload) {
                    self?.entries[item.handle] = item
                }
            }
        }
    }

    private func run(_ message: String, cancellable: Bool = false,
                     _ action: @escaping (GlassesConnection) async throws -> String) {
        guard !busy else { return }
        guard let connection, connection.state.link == .ready else {
            status = "Connect the glasses first."
            return
        }
        busy = true
        canCancel = cancellable
        status = message
        operation = Task {
            defer { busy = false; progress = nil; canCancel = false; operation = nil }
            do { status = try await action(connection) }
            catch is CancellationError { status = "Transfer cancelled." }
            catch { status = error.localizedDescription }
        }
    }

    func cancel() { if canCancel { operation?.cancel() } }

    func photograph() {
        run("Taking photo…") { conn in
            guard await Shutter(conn).photo() else { throw GalleryError("The glasses did not confirm the photo.") }
            return "Photo taken. Refresh to see it in the gallery."
        }
    }

    func record(seconds: Int) {
        run("Starting recording…") { conn in
            let shutter = Shutter(conn)
            guard await shutter.video() else { throw GalleryError("The glasses did not confirm recording.") }
            let length = min(30, max(1, seconds))
            self.status = "Recording for \(length) seconds…"
            try? await Task.sleep(nanoseconds: UInt64(length) * 1_000_000_000)
            guard await shutter.stop() else { throw GalleryError("Stop was not confirmed. Check the glasses.") }
            return "Recording stopped. Refresh to see the video."
        }
    }

    func refresh() {
        run("Reading gallery…", cancellable: true) { conn in
            try await self.list(conn)
            if self.captures.isEmpty { return "The glasses gallery is empty." }
            // Fetch missing thumbnails, newest first; each appears as soon as it arrives. Cancel stops the rest.
            let missing = self.captures.filter { $0.preview != nil && self.previewURL($0) == nil }.prefix(80)
            var done = 0, failed = 0
            for item in missing {
                try Task.checkCancellation()
                guard let asset = item.preview else { continue }
                self.status = "Loading thumbnails \(done + failed + 1) of \(missing.count)…"
                do {
                    let url = try await self.fetch(conn, item, asset, original: false, cacheKey: Self.cacheKey(item.handle))
                    self.previews[Self.cacheKey(item.handle)] = url
                    done += 1
                } catch is CancellationError { throw CancellationError() }
                catch { failed += 1 }
            }
            return "\(self.captures.count) captures" + (failed > 0 ? " (\(failed) thumbnails failed)" : "")
        }
    }

    private func list(_ conn: GlassesConnection) async throws {
        entries.removeAll()
        listed = false
        conn.submit { try await CaptureService.enumerate($0) }
        let deadline = Date().addingTimeInterval(15)
        while !listed {
            guard Date() < deadline else { throw GalleryError("Gallery request timed out.") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        captures = entries.values.filter(\.isMedia).sorted { $0.timestampNs > $1.timestampNs }
    }

    func photoForQuestion(_ conn: GlassesConnection) async throws -> Data {
        guard !busy else { throw GalleryError("Wait for the current media operation to finish.") }
        guard connection === conn, conn.state.link == .ready else { throw GalleryError("Connect the glasses first.") }
        busy = true
        defer { busy = false; progress = nil }
        try await list(conn)
        let known = Set(entries.keys)
        let start = Date()
        try Task.checkCancellation()
        guard await Shutter(conn).photo() else { throw GalleryError("The glasses did not confirm the photo.") }
        let end = Date().addingTimeInterval(1)
        for _ in 0..<3 {
            try await list(conn)
            if let item = try PhotoAsk.matching(captures, excluding: known, from: start, through: end),
               let preview = item.preview {
                let file = try await fetch(conn, item, preview, original: false)
                defer { try? FileManager.default.removeItem(at: file) }
                guard let image = UIImage(contentsOfFile: file.path), let jpeg = image.jpegData(compressionQuality: 0.9)
                else { throw GalleryError("The verified preview could not be decoded.") }
                return jpeg
            }
        }
        throw GalleryError("The new photo has no matching preview.")
    }

    func preview(_ capture: Capture) {
        guard previewURL(capture) == nil, let asset = capture.preview else { return }
        run("Loading preview…", cancellable: true) { conn in
            self.previews[Self.cacheKey(capture.handle)] = try await self.fetch(conn, capture, asset, original: false,
                                                                                 cacheKey: Self.cacheKey(capture.handle))
            return "Preview ready."
        }
    }

    func load(_ capture: Capture) { importCaptures([capture]) }

    private func path(_ conn: GlassesConnection) -> (any WifiPathProvider)? {
        if let wifiPath { return wifiPath }
        let network = wifiName.isEmpty ? GalleryWifiPath.savedNetwork() : MediaWifi.Credentials(ssid: wifiName, passphrase: wifiPassword)
        return network.map { GalleryWifiPath(connection: conn, credentials: $0) }
    }

    func importCaptures(_ items: [Capture], save: Bool = false) {
        guard !items.isEmpty else { return }
        run("Preparing import…", cancellable: true) { conn in
            if save { try await self.authorizePhotos() }
            let route = GalleryImportRoute(preferWifi: self.prefersWifi, path: self.path(conn),
                isWifi: { conn.onAddedWifi }, bluetoothReady: {
                    for _ in 0..<100 {
                        try Task.checkCancellation()
                        if conn.state.link == .ready && !conn.onAddedWifi { return true }
                        try await Task.sleep(nanoseconds: 150_000_000)
                    }
                    return false
                }, report: { self.route = $0 })
            self.route = ""
            defer { self.batch = "" }
            var count = 0
            do {
                for item in items {
                    try Task.checkCancellation()
                    self.progress = nil
                    self.batch = "Item \(count + 1) of \(items.count)"
                    guard let asset = item.main else { throw GalleryError("Original unavailable.") }
                    let file = try await self.original(conn, item, asset, route)
                    self.imported = file
                    if save { try await self.writePhotos(file) }
                    count += 1
                }
            } catch {
                await route.release()
                if error is CancellationError { throw error }
                throw GalleryError("\(count) of \(items.count) complete. \(error.localizedDescription)")
            }
            await route.release()
            return "\(count) \(count == 1 ? "item" : "items") \(save ? "saved to Photos" : "imported")."
        }
    }

    private func original(_ conn: GlassesConnection, _ capture: Capture, _ asset: CaptureAsset, _ route: GalleryImportRoute) async throws -> URL {
        let key = SHA256.hash(data: Data(asset.id.utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = VisorModel.documents.appendingPathComponent("Glasses Media")
        if let existing = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .first(where: { $0.deletingPathExtension().lastPathComponent == key }),
           let length = try? existing.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           asset.size > 0, Int64(length) == asset.size { return existing }
        var queuedForWifi = false
        return try await route.transfer(queueForWifi: {
            try Task.checkCancellation()
            conn.submit { try await CaptureService.requestCapture($0, handle: capture.handle, linkType: 2) }
            queuedForWifi = true
        }) {
            try await self.fetch(conn, capture, asset, original: true, cacheKey: key,
                                 alreadyRequested: queuedForWifi && conn.onAddedWifi)
        }
    }

    func deleteFromGlasses(_ handles: [String]) {
        guard !handles.isEmpty else { return }
        run("Deleting from glasses…", cancellable: true) { conn in
            var removed = 0
            for handle in handles {
                try Task.checkCancellation()
                let replies = conn.serviceData.stream()
                conn.submit { try await CaptureService.deleteCapture($0, handle: handle) }
                let accepted = try await withTimeoutOrNil(10_000) { () async throws -> Bool in
                    for await reply in replies where reply.serviceId == CaptureService.id {
                        let message = String(decoding: reply.payload, as: UTF8.self).trimmingCharacters(in: .controlCharacters)
                        if reply.messageType == CaptureService.deleteOK && message == handle { return true }
                        if reply.messageType == CaptureService.deleteFail && (message == handle || message.hasPrefix(handle + ":")) { return false }
                    }
                    throw CancellationError()
                }
                guard accepted == true else { throw GalleryError("Deleted \(removed). Next deletion unconfirmed. Refresh to check.") }
                self.captures.removeAll { $0.handle == handle }
                self.entries.removeValue(forKey: handle)
                removed += 1
            }
            return "Deleted \(removed) from the glasses."
        }
    }

    private func fetch(_ conn: GlassesConnection, _ capture: Capture, _ asset: CaptureAsset,
                       original: Bool, cacheKey: String? = nil, alreadyRequested: Bool = false) async throws -> URL {
        let linkType = conn.onAddedWifi ? 2 : 1
        if !alreadyRequested {
            conn.submit { dx in
                if original { try await CaptureService.requestCapture(dx, handle: capture.handle, linkType: linkType) }
                else { try await CaptureService.requestAsset(dx, handle: capture.handle, assetId: asset.id) }
            }
        }
        do {
            var deadline = Date().addingTimeInterval(original ? 120 : 20)
            var previous: Int64 = -1
            while Date() < deadline {
                try Task.checkCancellation()
                guard conn.state.link == .ready else { throw GalleryTransportError(message: "The glasses disconnected.") }
                if linkType == 2 && !conn.onAddedWifi { throw GalleryTransportError(message: "Wi-Fi disconnected.") }
                while let delivery = receiver.received.tryReceive() {
                    if delivery.offer.uuid == asset.id {
                        return try keep(delivery, video: original && capture.isVideo, original: original, cacheKey: cacheKey)
                    }
                    try? FileManager.default.removeItem(at: delivery.file)
                }
                if let item = await receiver.transfers.first(where: { $0.uuid == asset.id }), item.size > 0 {
                    progress = Double(item.received) / Double(item.size)
                    status = "\(airshipSizeWords(item.received)) of \(airshipSizeWords(item.size)) · \(String(format: "%.2f", Double(item.bytesPerSecond) / 1_000_000)) MB/s"
                    if item.received > previous { previous = item.received; deadline = Date().addingTimeInterval(120) }
                }
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            throw GalleryTransportError(message: "The glasses stopped sending this file.")
        } catch {
            try? await receiver.abandon()
            throw error
        }
    }

    private func keep(_ delivery: AirshipReceived, video: Bool, original: Bool, cacheKey: String? = nil) throws -> URL {
        defer { try? FileManager.default.removeItem(at: delivery.file) }
        guard delivery.verified, delivery.offer.namespace == NAMESPACE_MEDIA, delivery.offer.size > 0 else {
            throw GalleryError("The transfer failed its size or checksum check.")
        }
        guard try delivery.file.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) == delivery.offer.size else {
            throw GalleryError("Received length differs from the Airship offer.")
        }
        let reader = try FileHandle(forReadingFrom: delivery.file)
        defer { try? reader.close() }
        guard let head = try reader.read(upToCount: 16), let format = MediaImportFiles.format(head),
              video == (format == .mp4) else { throw GalleryError("Unexpected media format.") }
        let fm = FileManager.default
        let folder = original ? VisorModel.documents.appendingPathComponent("Glasses Media")
            : (cacheKey != nil ? Self.previewCache : fm.temporaryDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(cacheKey ?? UUID().uuidString)
            .appendingPathExtension(format.rawValue)
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: delivery.file)
        } else {
            try fm.moveItem(at: delivery.file, to: url)
        }
        return url
    }

    private func authorizePhotos() async throws {
        let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard permission == .authorized || permission == .limited else { throw GalleryError("Allow Visor to add items to Photos in Settings.") }
    }

    private func writePhotos(_ file: URL) async throws {
        let key = "gallery.saved." + file.lastPathComponent
        if UserDefaults.standard.bool(forKey: key) { return }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: file.pathExtension == "mp4" ? .video : .photo, fileURL: file, options: nil)
        }
        UserDefaults.standard.set(true, forKey: key)
    }

    func saveToPhotos() {
        guard let imported, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await authorizePhotos()
                try await writePhotos(imported)
                status = "Saved to Photos."
            } catch { status = error.localizedDescription }
        }
    }
}
