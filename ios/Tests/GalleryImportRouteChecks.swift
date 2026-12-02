import Foundation

@MainActor
private final class TestPath: WifiPathProvider {
    var phoneAddress: String? { nil }
    var wifi = false
    var rejectsJoin = false
    var cancelsJoin = false
    var joins = 0
    var releases = 0
    var ready = true
    var messages: [String] = []
    func ensureJoined() async throws {
        joins += 1
        if cancelsJoin { throw CancellationError() }
        if rejectsJoin { throw GalleryTransportError(message: "Join refused") }
        wifi = true
    }
    func release() async { releases += 1; wifi = false }
    func route(_ prefer: Bool = true) -> GalleryImportRoute {
        GalleryImportRoute(preferWifi: prefer, path: self, isWifi: { self.wifi },
            bluetoothReady: { self.ready }, report: { self.messages.append($0) })
    }
}

private func check(_ passed: Bool, line: Int = #line) {
    if !passed { print("Route check failed at line " + String(line)); exit(1) }
}

@main
private struct GalleryImportRouteChecks {
    @MainActor static func main() async throws {
        let path = TestPath(), wifi = path.route()
        var queued = 0
        let first = try await wifi.transfer(queueForWifi: {
            check(path.joins == 0)
            queued += 1
        }) { path.wifi && queued == 1 }
        let second = try await wifi.transfer(queueForWifi: { queued += 1 }) { path.wifi && queued == 1 }
        await wifi.release()
        check(first && second && path.joins == 1 && path.releases == 1)

        let borrowed = TestPath()
        borrowed.wifi = true
        let shared = borrowed.route()
        let usedShared = try await shared.transfer { borrowed.wifi }
        await shared.release()
        check(usedShared && borrowed.releases == 0 && borrowed.joins == 0)

        let off = TestPath()
        let usedWifi = try await off.route(false).transfer { off.wifi }
        check(!usedWifi && off.joins == 0)

        let refused = TestPath()
        refused.rejectsJoin = true
        let fallback = try await refused.route().transfer { !refused.wifi }
        check(fallback && refused.messages.last?.contains("Join refused") == true)

        let interrupted = TestPath()
        var attempts = 0
        let recovered = try await interrupted.route().transfer {
            attempts += 1
            if interrupted.wifi { throw GalleryTransportError(message: "Transfer interrupted") }
            return true
        }
        check(recovered && interrupted.releases == 1 && attempts == 2)

        let integrity = TestPath(), secure = integrity.route()
        var invalidAttempts = 0
        do {
            try await secure.transfer {
                invalidAttempts += 1
                throw CocoaError(.fileReadCorruptFile)
            }
            preconditionFailure("A damaged original passed.")
        } catch is CocoaError {}
        await secure.release()
        check(invalidAttempts == 1 && integrity.releases == 1)

        let unavailable = TestPath()
        unavailable.rejectsJoin = true
        unavailable.ready = false
        do {
            _ = try await unavailable.route().transfer { false }
            preconditionFailure("Missing Bluetooth route accepted.")
        } catch is GalleryTransportError {}

        let cancelled = TestPath()
        cancelled.cancelsJoin = true
        let cancel = cancelled.route()
        do {
            _ = try await cancel.transfer { false }
            preconditionFailure("Cancellation swallowed.")
        } catch is CancellationError {}
        await cancel.release()
        check(cancelled.releases == 1)
        print("8 gallery route scenarios passed")
    }
}
