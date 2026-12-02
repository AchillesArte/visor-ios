import Darwin
import Foundation
import Security
import SwiftUI
import VisorCore

enum PreviewRoute: String, CaseIterable {
    case bluetooth = "Bluetooth"
    case personal = "Personal Hotspot"
    case glasses = "Join the glasses’ hotspot"

    var streamRoute: MediaLiveOptions.Route {
        switch self {
        case .bluetooth: return .bluetooth
        case .personal: return .phoneGroup(.auto)
        case .glasses: return .glassesHotspot
        }
    }
}

struct PersonalNetwork: Codable {
    var name = ""
    var password = ""
    var valid: Bool {
        (1...32).contains(name.utf8.count) && (8...63).contains(password.utf8.count)
            && password.utf8.allSatisfy { (32...126).contains($0) }
    }

    private static let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "visor.personal-hotspot",
        kSecAttrAccount as String: "network"
    ]

    /// The Windows helper can drop Documents/personal-hotspot.json ({"name","password"}) over USB.
    /// Import it once into Keychain, then delete the plain file whatever the outcome.
    static func importDropped() -> Self? {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("personal-hotspot.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        defer { try? FileManager.default.removeItem(at: url) }
        guard let network = try? JSONDecoder().decode(Self.self, from: data), network.valid,
              (try? network.save()) != nil else { return nil }
        return network
    }

    static func saved() -> Self? {
        var query = key
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save() throws {
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(self),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(Self.key as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.key.merging(values) { _, v in v } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static var localAddress: String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        var cursor = head
        while let item = cursor?.pointee {
            cursor = item.ifa_next
            guard String(cString: item.ifa_name).hasPrefix("bridge"),
                  let address = item.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 { return String(cString: host) }
        }
        return nil
    }
}

@MainActor
final class ManualHotspot: MediaSoftAPNetwork {
    let hosts: any SessionHostFactory
    var show: (MediaWifi.Credentials?) -> Void
    var confirmed = false

    init(hosts: any SessionHostFactory, show: @escaping (MediaWifi.Credentials?) -> Void) {
        self.hosts = hosts
        self.show = show
    }

    func join(_ credentials: MediaWifi.Credentials, timeout: Int64) async throws {
        confirmed = false
        show(credentials)
        defer { show(nil) }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(timeout))
        while !confirmed {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw MediaLiveProblem.joinFailed }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    func leave() async { show(nil) }
}

@MainActor
struct HotspotSettingsView: View {
    @ObservedObject var preview: GlassesLivePreview

    var body: some View {
        Form { HotspotFields(preview: preview) }
            .navigationTitle("Hotspot settings")
    }
}

@MainActor
struct HotspotFields: View {
    @ObservedObject var preview: GlassesLivePreview

    var body: some View {
        Section("Connection") {
            Picker("Route", selection: $preview.route) {
                ForEach(PreviewRoute.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.disabled(preview.active)
            if preview.route == .personal {
                Text("In Settings → Personal Hotspot, turn on Allow Others to Join. Enter the iPhone name and Wi-Fi password.")
                TextField("Hotspot name", text: $preview.network.name)
                    .autocorrectionDisabled().textInputAutocapitalization(.never).disabled(preview.active)
                SecureField("Hotspot password", text: $preview.network.password).disabled(preview.active)
                Button("Save hotspot") { preview.saveNetwork() }.disabled(preview.active)
                if !preview.settingsMessage.isEmpty { Text(preview.settingsMessage).font(.footnote) }
                if let address = preview.hotspotAddress {
                    LabeledContent("Phone bridge address", value: address)
                }
            }
            if preview.route == .glasses {
                if let credentials = preview.joining {
                    Text("In Settings → Wi-Fi, join this network. Return here and confirm within one minute.")
                    LabeledContent("Network", value: credentials.ssid)
                    LabeledContent("Password", value: credentials.passphrase).privacySensitive()
                    Button("I joined the network") { preview.joined() }
                } else {
                    Text("Start live view to see the glasses’ Wi-Fi name and password.")
                }
            }
        }
    }
}
