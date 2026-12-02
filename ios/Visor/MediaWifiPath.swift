import Foundation
import Security
import VisorCore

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

    /// Reads the same device-local Keychain entry as Personal Hotspot settings.
    static func savedNetwork() -> MediaWifi.Credentials? {
        struct Network: Decodable { let name: String; let password: String }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "visor.personal-hotspot",
            kSecAttrAccount as String: "network",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data,
              let entry = try? JSONDecoder().decode(Network.self, from: data),
              !entry.name.isEmpty else { return nil }
        return .init(ssid: entry.name, passphrase: entry.password)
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

    func release() async {
        if switched { _ = await connection.dropWifi() }
        if joined && !connection.onAddedWifi {
            connection.submit { try await $0.sendOnService(MediaWifi.service, MediaWifi.leaveAccessPoint, []) }
        }
    }
}
