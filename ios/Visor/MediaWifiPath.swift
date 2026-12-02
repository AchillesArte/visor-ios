import Foundation
import VisorCore

@MainActor
protocol WifiPathProvider: AnyObject {
    var phoneAddress: String? { get }
    func ensureJoined() async throws
}

enum GalleryWifiError: LocalizedError {
    case unavailable(String)
    var errorDescription: String? {
        switch self { case let .unavailable(reason): return reason }
    }
}

/// The JoinResult reports the glasses' TCP endpoint. The phone address is not used to dial.
@MainActor
final class GalleryWifiPath: WifiPathProvider {
    let connection: GlassesConnection
    let credentials: MediaWifi.Credentials
    var phoneAddress: String? { nil }
    private var joined = false
    private var switched = false

    init(connection: GlassesConnection, credentials: MediaWifi.Credentials) {
        self.connection = connection
        self.credentials = credentials
    }

    func ensureJoined() async throws {
        guard let serial = connection.state.target?.serial else {
            throw GalleryWifiError.unavailable("Connect the glasses first.")
        }
        let replies = connection.serviceData.stream()
        let packet = try MediaWifi.joinPacket(credentials, bandwidth: .mhz20)
        connection.submit { try await $0.sendOnService(MediaWifi.service, MediaWifi.joinAccessPoint, packet) }
        let bytes = try await withTimeoutOrNil(30_000) { () async throws -> [UInt8] in
            for await reply in replies where reply.serviceId == MediaWifi.service && reply.messageType == MediaWifi.joinResult {
                return reply.payload
            }
            throw CancellationError()
        }
        guard let bytes else { throw GalleryWifiError.unavailable("Wi-Fi join timed out.") }
        let result = try MediaWifi.decodeJoin(bytes)
        guard result.ok, let host = result.address else {
            throw GalleryWifiError.unavailable("Wi-Fi join failed (\(result.statusName)).")
        }
        joined = true
        try Task.checkCancellation()
        let move = await connection.addWifi(.init(link: .wifi(host: host, port: result.port), serial: serial))
        switched = connection.onAddedWifi
        guard move.ok, switched else { throw GalleryWifiError.unavailable("Wi-Fi link switch failed.") }
    }

    func close() async {
        if switched { _ = await connection.dropWifi() }
        if joined && !connection.onAddedWifi {
            connection.submit { try await $0.sendOnService(MediaWifi.service, MediaWifi.leaveAccessPoint, []) }
        }
    }
}
