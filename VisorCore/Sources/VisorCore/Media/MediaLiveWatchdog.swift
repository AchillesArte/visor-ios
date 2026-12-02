public enum MediaLivePhase: String { case idle, wifi, glasses, camera, running, restarting, failed }
public enum MediaLiveProblem: String, Error {
    case notConnected, inCase, wifiOff, wifiDirectDenied, noKey, joinFailed, sessionFailed
    case noVideo, gaveUp, vpn, wifiBusy
    /// The glasses answered the stream service with 0xC001: not served on this session.
    case notServed
}
public struct MediaLiveStatus: Equatable {
    public var phase: MediaLivePhase
    public var problem: MediaLiveProblem?
    public init(_ phase: MediaLivePhase = .idle, _ problem: MediaLiveProblem? = nil) {
        self.phase = phase
        self.problem = problem
    }
}

/// The stream watchdog receives one observation per second from the caller's clock.
struct MediaLiveWatchdog {
    enum Decision: Equatable {
        case none
        case restart(attempt: Int, reason: String)
        case stop(MediaLiveProblem)
    }
    var startedAt: Int64 = 0
    var commandedAt: Int64 = 0
    private(set) var since: Int64 = 0
    private var recovering = false
    private var attempts = 0
    private var groupStalls = 0
    private(set) var suggestGlassesHost = false

    mutating func tick(now: Int64, lastFrame: Int64, active: Bool, wifiLost: Bool, phoneGroup: Bool,
                       status: inout MediaLiveStatus) -> Decision {
        let sawFrame = lastFrame > startedAt
        if sawFrame, status.phase != .running, now - lastFrame < 2_000 {
            status = MediaLiveStatus(.running)
            if since == 0 { since = now }
        }
        guard !active else { return .none }
        if sawFrame {
            recovering = false
            attempts = 0
        }
        let late = commandedAt > startedAt && now - commandedAt > 12_000
        if !recovering, !sawFrame, late { return .stop(.noVideo) }

        guard let reason = stall(now: now, lastFrame: lastFrame, wifiLost: wifiLost, late: late) else { return .none }
        attempts += 1
        if attempts > 5 { return .stop(.gaveUp) }
        if phoneGroup {
            groupStalls += 1
            if groupStalls >= 2 { suggestGlassesHost = true }
        }
        status = MediaLiveStatus(.restarting)
        recovering = true
        return .restart(attempt: attempts, reason: reason)
    }

    mutating func clearHostSuggestion() { suggestGlassesHost = false }

    private func stall(now: Int64, lastFrame: Int64, wifiLost: Bool, late: Bool) -> String? {
        if wifiLost { return "the Wi-Fi link dropped" }
        if lastFrame > startedAt, now - lastFrame > 4_000 { return "no video for \((now - lastFrame) / 1000) s" }
        guard recovering else { return nil }
        if late { return "the restart brought no video" }
        if commandedAt < startedAt { return "the restart did not get the stream going" }
        return nil
    }
}
