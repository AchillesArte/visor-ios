/// A MediaWifiGroupPlatform whose "group" is an existing network: it cannot create one with chosen credentials
/// (refused, unsupported), and its own group (the request-less third try) is [network]. MediaWifiGroup.create
/// then adopts [network]'s credentials, exactly as it adopts Android's own group's.
public final class ExistingNetworkGroup: MediaWifiGroupPlatform {
    let network: MediaWifi.Credentials
    public var lastGroupFrequency = 0
    public var wifiFrequency: Int { 0 }
    public var reportsGroupFrequency: Bool { false }
    public init(_ network: MediaWifi.Credentials) { self.network = network }
    public func openChannel(onDrop: @escaping () -> Void) throws -> any MediaWifiGroupChannel { Channel(network) }

    private final class Channel: MediaWifiGroupChannel {
        let network: MediaWifi.Credentials
        var up = false
        init(_ n: MediaWifi.Credentials) { network = n }
        func enabled(timeout: Int64) async -> Bool? { true }
        func remove(timeout: Int64) async -> MediaWifiGroupAction { up = false; return .accepted }
        func create(_ request: MediaWifiGroupRequest?, timeout: Int64) async -> MediaWifiGroupAction {
            if request != nil { return .refused(1) }
            up = true
            return .accepted
        }
        func group(timeout: Int64) async -> MediaWifiGroupInfo? {
            up ? MediaWifiGroupInfo(credentials: network, frequency: 0, isOwner: true) : nil
        }
        func close() {}
    }
}
