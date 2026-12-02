/// A platform-owned Wi-Fi Direct channel. Timeout results are distinct from request refusals.
public protocol MediaWifiGroupChannel: AnyObject {
    func enabled(timeout: Int64) async -> Bool?
    func remove(timeout: Int64) async -> MediaWifiGroupAction
    func create(_ request: MediaWifiGroupRequest?, timeout: Int64) async -> MediaWifiGroupAction
    func group(timeout: Int64) async -> MediaWifiGroupInfo?
    func close()
}

public enum MediaWifiGroupAction: Equatable {
    case accepted, timedOut, refused(Int)

    var reason: String {
        switch self {
        case .accepted: return "accepted"
        case .timedOut: return "Android did not answer"
        case .refused(0): return "internal error"
        case .refused(1): return "unsupported"
        case .refused(2): return "busy"
        case let .refused(code): return "error \(code)"
        }
    }
}

public struct MediaWifiGroupRequest: Equatable {
    public let credentials: MediaWifi.Credentials
    public let band: MediaWifi.Band
    public let frequency: Int?
}
public struct MediaWifiGroupInfo: Equatable {
    public let credentials: MediaWifi.Credentials
    public let frequency: Int
    public let isOwner: Bool
    public init(credentials: MediaWifi.Credentials, frequency: Int, isOwner: Bool) {
        self.credentials = credentials
        self.frequency = frequency
        self.isOwner = isOwner
    }
}
public enum MediaWifiFailure: Error, Equatable {
    case groupUnavailable(String, stuck: Bool)
    case joinFailed
}
public protocol MediaWifiGroupPlatform: AnyObject {
    var wifiFrequency: Int { get }
    var lastGroupFrequency: Int { get set }
    var reportsGroupFrequency: Bool { get }
    func openChannel(onDrop: @escaping () -> Void) throws -> any MediaWifiGroupChannel
}
public extension MediaWifiGroupPlatform {
    var reportsGroupFrequency: Bool { true }
}

/// All calls to one group must come from the same serial task.
public final class MediaWifiGroup {
    private static let actionTimeout: Int64 = 8_000
    private let platform: any MediaWifiGroupPlatform
    private let delay: (Int64) async throws -> Void
    private let note: (String) -> Void
    private var channel: (any MediaWifiGroupChannel)?
    public private(set) var credentials: MediaWifi.Credentials

    public init(platform: any MediaWifiGroupPlatform, passphrase: String = MediaWifi.randomPassword(),
                delay: @escaping (Int64) async throws -> Void, note: @escaping (String) -> Void = { _ in }) {
        self.platform = platform
        self.delay = delay
        self.note = note
        credentials = .init(ssid: "DIRECT-Vi-Visor", passphrase: passphrase)
    }

    public func create(band: MediaWifi.Band = .auto) async throws -> Int {
        if !platform.reportsGroupFrequency, band != .auto {
            throw MediaWifiFailure.groupUnavailable("the platform cannot select the Wi-Fi Direct band", stuck: false)
        }
        var answered = false
        var reason = ""
        let frequencies = [platform.wifiFrequency, platform.lastGroupFrequency]
        let preferred = frequencies.first { band.contains($0) }
        do {
            for attempt in 1...3 {
                try Task.checkCancellation()
                switch try await tryChannel(attempt: attempt, band: band, preferred: preferred) {
                case let .connected(group, platformCredentials):
                    try Task.checkCancellation()
                    if platformCredentials { credentials = group.credentials }
                    platform.lastGroupFrequency = group.frequency
                    return group.frequency
                case let .retry(reasonText, responded):
                    reason = reasonText
                    answered = answered || responded
                }
                try await delay(1_000)
            }
        } catch {
            await close(removeGroup: true)
            throw error
        }

        await close(removeGroup: answered)
        throw MediaWifiFailure.groupUnavailable("the phone would not create a Wi-Fi Direct group (\(reason))",
                                                stuck: !answered)
    }

    private enum Attempt {
        case connected(MediaWifiGroupInfo, platformCredentials: Bool)
        case retry(String, responded: Bool)
    }

    private func tryChannel(attempt: Int, band: MediaWifi.Band, preferred: Int?) async throws -> Attempt {
        channel?.close()
        channel = nil
        let current = try platform.openChannel { [note] in note("Wi-Fi Direct: platform dropped the channel") }
        channel = current
        let state = await current.enabled(timeout: Self.actionTimeout)
        note("Wi-Fi Direct try \(attempt): state \(state.map { $0 ? "on" : "off" } ?? "no answer")")
        if state == false { return .retry("Wi-Fi Direct is off", responded: true) }
        await removeOldGroup(current, attempt: attempt)
        let request = attempt == 3 ? nil : MediaWifiGroupRequest(
            credentials: credentials, band: band, frequency: attempt == 1 ? preferred : nil)
        let result = await createGroup(current, request: request, attempt: attempt)
        if let group = result.group, band.contains(group.frequency) || !platform.reportsGroupFrequency {
            return .connected(group, platformCredentials: request == nil)
        }
        let reason = result.group.map { "the group came up on \($0.frequency) MHz" } ?? result.reason
        if result.accepted { note("Wi-Fi Direct try \(attempt): \(reason)") }
        return .retry(reason, responded: state != nil || result.answered)
    }

    private func createGroup(_ current: any MediaWifiGroupChannel, request: MediaWifiGroupRequest?, attempt: Int)
        async -> (group: MediaWifiGroupInfo?, reason: String, accepted: Bool, answered: Bool) {
        let decision = await current.create(request, timeout: Self.actionTimeout)
        let which = request.map { request in
            "our group" + (request.frequency.map { " on \($0) MHz" } ?? "")
        } ?? "Android's own group"
        note("Wi-Fi Direct try \(attempt): \(which) \(decision.reason)")
        guard decision == .accepted else { return (nil, decision.reason, false, decision != .timedOut) }
        for _ in 0..<40 {
            if let group = await current.group(timeout: Self.actionTimeout), group.isOwner {
                return (group, "", true, false)
            }
            if (try? await delay(250)) == nil { break }
        }
        return (nil, "the group never came up", true, false)
    }

    private func removeOldGroup(_ current: any MediaWifiGroupChannel, attempt: Int) async {
        let result = await current.remove(timeout: Self.actionTimeout)
        note("Wi-Fi Direct try \(attempt): old group \(result == .accepted ? "removed" : result.reason)")
        guard result == .accepted else { return }
        for _ in 0..<12 {
            if await current.group(timeout: Self.actionTimeout) == nil { break }
            if (try? await delay(250)) == nil { break }
        }
    }

    public func remove() async { await close(removeGroup: true) }

    private func close(removeGroup: Bool) async {
        guard let channel else { return }
        self.channel = nil
        if removeGroup { _ = await channel.remove(timeout: Self.actionTimeout) }
        channel.close()
    }
}
