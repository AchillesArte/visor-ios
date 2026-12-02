import Foundation

@MainActor
protocol WifiPathProvider: AnyObject {
    var phoneAddress: String? { get }
    func ensureJoined() async throws
    func release() async
}

extension WifiPathProvider {
    func release() async {}
}

struct GalleryTransportError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// One network lease per batch. A pre-existing Wi-Fi link belongs to its caller.
@MainActor
final class GalleryImportRoute {
    private let path: (any WifiPathProvider)?
    private let isWifi: () -> Bool
    private let report: (String) -> Void
    private let bluetoothReady: () async throws -> Bool
    private var ownsPath = false
    private var prepared = false
    private let preferWifi: Bool

    init(preferWifi: Bool, path: (any WifiPathProvider)?, isWifi: @escaping () -> Bool,
         bluetoothReady: @escaping () async throws -> Bool, report: @escaping (String) -> Void) {
        self.preferWifi = preferWifi
        self.path = path
        self.isWifi = isWifi
        self.bluetoothReady = bluetoothReady
        self.report = report
    }

    func transfer<T>(queueForWifi: () throws -> Void = {}, _ fetch: () async throws -> T) async throws -> T {
        if !prepared { try await prepare(queueForWifi) }
        try Task.checkCancellation()
        do { return try await fetch() }
        catch let error as GalleryTransportError {
            try Task.checkCancellation()
            guard ownsPath else { throw error }
            try await fallback(error)
            return try await fetch()
        }
    }

    private func prepare(_ queueForWifi: () throws -> Void) async throws {
        prepared = true
        if isWifi() { report("Wi-Fi"); return }
        guard preferWifi, let path else {
            report(preferWifi ? "Bluetooth · Wi-Fi unavailable" : "Bluetooth")
            return
        }
        report("Connecting over Wi-Fi…")
        ownsPath = true
        do {
            try queueForWifi()
            try await path.ensureJoined()
            try Task.checkCancellation()
            guard isWifi() else { throw GalleryTransportError(message: "Wi-Fi transport unavailable.") }
            report("Wi-Fi")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            try await fallback(error)
        }
    }

    private func fallback(_ error: Error) async throws {
        await release()
        report("Waiting for Bluetooth · " + error.localizedDescription)
        guard try await bluetoothReady(), !isWifi() else { throw error }
        try Task.checkCancellation()
        report("Bluetooth fallback · " + error.localizedDescription)
    }

    func release() async {
        guard ownsPath else { return }
        ownsPath = false
        await path?.release()
    }
}
