#if os(Windows)
import CVisorWifiDirect

/// WinRT can host a legacy group, but exposes no frequency selector or operating frequency.
public final class WindowsWifiDirect: MediaWifiGroupPlatform {
    public var lastGroupFrequency = 0
    public var wifiFrequency: Int { 0 }
    public var reportsGroupFrequency: Bool { false }
    public init() {}

    /// Activates the Wi-Fi Direct API and counts local WLAN interfaces. It does not start a publisher.
    public static func probe() throws -> UInt32 {
        var interfaces: UInt32 = 0
        try check(visor_wfd_probe(&interfaces))
        return interfaces
    }

    public func openChannel(onDrop: @escaping () -> Void) throws -> any MediaWifiGroupChannel {
        var handle: UnsafeMutableRawPointer?
        try Self.check(visor_wfd_open(&handle))
        guard let handle else { throw MediaWifiFailure.groupUnavailable("WinRT returned no publisher", stuck: false) }
        return Channel(handle, onDrop: onDrop)
    }

    public struct NativeError: Error {
        public let hresult: Int32
    }
    private static func check(_ result: Int32) throws {
        if result < 0 { throw NativeError(hresult: result) }
    }

    private final class Channel: MediaWifiGroupChannel {
        private var handle: UnsafeMutableRawPointer?
        private let onDrop: () -> Void
        private var reportedDrop = false

        init(_ handle: UnsafeMutableRawPointer, onDrop: @escaping () -> Void) {
            self.handle = handle
            self.onDrop = onDrop
        }
        deinit { close() }

        func enabled(timeout: Int64) async -> Bool? { handle == nil ? nil : true }

        func remove(timeout: Int64) async -> MediaWifiGroupAction {
            guard let handle else { return .refused(0) }
            return visor_wfd_stop(handle) >= 0 ? .accepted : .refused(0)
        }

        func create(_ request: MediaWifiGroupRequest?, timeout: Int64) async -> MediaWifiGroupAction {
            guard let handle else { return .refused(0) }
            guard request?.frequency == nil, request == nil || request?.band == .auto else { return .refused(1) }
            reportedDrop = false
            guard let credentials = request?.credentials else {
                return visor_wfd_start(handle, nil, nil) >= 0 ? .accepted : .refused(0)
            }
            let ssid = Array(credentials.ssid.utf16) + [0]
            let password = Array(credentials.passphrase.utf16) + [0]
            return visor_wfd_start(handle, ssid, password) >= 0 ? .accepted : .refused(0)
        }

        func group(timeout: Int64) async -> MediaWifiGroupInfo? {
            var status: Int32 = 0
            guard let handle, visor_wfd_status(handle, &status) >= 0 else { return nil }
            if status == 3, !reportedDrop {
                reportedDrop = true
                onDrop()
            }
            guard status == 1 else { return nil }
            var ssid = [UInt16](repeating: 0, count: 33)
            var password = [UInt16](repeating: 0, count: 65)
            guard visor_wfd_credentials(handle, &ssid, &password) >= 0 else { return nil }
            let credentials = MediaWifi.Credentials(ssid: String(decoding: ssid.prefix { $0 != 0 }, as: UTF16.self),
                                                    passphrase: String(decoding: password.prefix { $0 != 0 }, as: UTF16.self))
            return MediaWifiGroupInfo(credentials: credentials, frequency: 0, isOwner: true)
        }

        func close() {
            if let handle { visor_wfd_close(handle) }
            handle = nil
        }
    }
}
#endif
