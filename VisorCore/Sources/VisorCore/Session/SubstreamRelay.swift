import Foundation

/// Where a [SubstreamRelay] is.
public enum RelayState: Equatable {
    /// The sub-streams are opening, or open with nothing across them yet.
    case opening
    /// Both devices have sent something across: their link inside is coming up or up.
    case up
    /// The relay stopped for good: [silent] when the devices never started, else their link kept dropping.
    case failed(silent: Bool)
}

/// Joins two devices through this phone, as the Meta app's RelayedConnection does: an AirShield sub-stream on each
/// link, opened by the phone, with every frame of one passed to the other as it came. Ported from
/// core/session/SubstreamRelay.kt. Timings are injectable for tests; the defaults are the Kotlin ones.
public final class SubstreamRelay: @unchecked Sendable {
    public struct Timing {
        public var heldNanos: UInt64 = 60_000_000_000
        public var firstTrafficMillis: Int64 = 30_000
        public var reopenMillis: Int64 = 2_000
        public init() {}
    }

    // The first id of a relay's range, where the Meta app's first relay lands on each link.
    static let stream = 1
    static let advertisingVersion = 0x11
    static let maxOpens = 5
    static let closing: Set<Int> = [StreamCommandValue.lost, StreamCommandValue.rejected, StreamCommandValue.noRoute]

    private final class Side {
        let link: SecureLink
        let name: String
        let frames = AsyncChannel<[UInt8]>()
        private let lock = NSLock()
        private var _sent = 0
        init(_ link: SecureLink, _ name: String) { self.link = link; self.name = name }
        var sent: Int { get { lock.lock(); defer { lock.unlock() }; return _sent } }
        func setSent(_ v: Int) { lock.lock(); _sent = v; lock.unlock() }
        func bump() { lock.lock(); _sent += 1; lock.unlock() }
    }

    private let central: SecureLink
    private let peripheral: SecureLink
    private let log: (String) -> Void
    private let timing: Timing
    private let a: Side
    private let b: Side

    private let stateLock = NSLock()
    private var _state: RelayState = .opening
    private var stateWaiters: [(RelayState) -> Bool] = []
    private let changes = AsyncChannel<RelayState>()

    public init(central: SecureLink, peripheral: SecureLink, timing: Timing = Timing(), log: @escaping (String) -> Void) {
        self.central = central
        self.peripheral = peripheral
        self.log = log
        self.timing = timing
        a = Side(central, "Display")
        b = Side(peripheral, "band")
    }

    public var state: RelayState { stateLock.lock(); defer { stateLock.unlock() }; return _state }
    private var upSignal = Deferred<Void>()

    private func setState(_ s: RelayState) {
        stateLock.lock()
        _state = s
        let signal = upSignal
        stateLock.unlock()
        if s == .up { signal.complete(()) }
    }

    /// True when both peers announced AirShield 0x11 or later: their sub-streams open to advertise.
    public var advertising: Bool {
        central.peerAirshieldVersion >= Self.advertisingVersion && peripheral.peerAirshieldVersion >= Self.advertisingVersion
    }

    @discardableResult
    public func start() -> Task<Void, Never> {
        a.link.substreams = { [a] in a.frames.send($0) }
        b.link.substreams = { [b] in b.frames.send($0) }
        return Task { [self] in
            let lost = AsyncChannel<Void>()
            let passes = [Task { await pass(a, b, lost) }, Task { await pass(b, a, lost) }]
            defer {
                passes.forEach { $0.cancel() }
                a.link.substreams = nil
                b.link.substreams = nil
                a.frames.close()
                b.frames.close()
            }
            var tries = 0
            while !Task.isCancelled {
                let opened = monotonicNanos()
                a.setSent(0)
                b.setSent(0)
                stateLock.lock(); upSignal = Deferred<Void>(); stateLock.unlock()
                setState(.opening)
                // The other side's close of the last round may still be queued.
                while lost.tryReceive() != nil {}
                if !(await open()) {
                    await closeBoth()
                    log("Relay: a link closed while the sub-streams opened")
                    setState(.failed(silent: false))
                    return
                }
                if !(await firstTraffic(lost)) {
                    await closeBoth()
                    log("Relay: the Display and the band did not start their link through the phone in \(timing.firstTrafficMillis / 1000) s")
                    setState(.failed(silent: true))
                    return
                }
                do { try await lost.receive() } catch { return }
                await closeBoth()
                // A pair that held a while starts the count again; five quick losses end the relay.
                tries = monotonicNanos() - opened > timing.heldNanos ? 1 : tries + 1
                if tries >= Self.maxOpens {
                    log("Relay: gave up after \(Self.maxOpens) quick losses")
                    setState(.failed(silent: false))
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(timing.reopenMillis) * 1_000_000)
            }
        }
    }

    // False when either link would not take the command.
    private func open() async -> Bool {
        let code = advertising ? StreamCommandValue.openToAdvertise : StreamCommandValue.open
        log("Relay: opening sub-stream \(Self.stream) on both links (\(StreamCommandValue.name(code)!); AirShield " +
            "\(hex(central.peerAirshieldVersion)) and \(hex(peripheral.peerAirshieldVersion)))")
        do { try await a.link.sendRaw(command(code)) } catch { return false }
        do { try await b.link.sendRaw(command(code)) } catch { return false }
        return true
    }

    // True once both sides sent something across in time; false on silence or a side that closed first.
    private func firstTraffic(_ lost: AsyncChannel<Void>) async -> Bool {
        stateLock.lock(); let signal = upSignal; stateLock.unlock()
        let result = try? await withTimeoutOrNil(timing.firstTrafficMillis) { () async throws -> Bool in
            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask { try await signal.await(); return true }
                group.addTask { try await lost.receive(); return false }
                defer { group.cancelAll() }
                return try await group.next() ?? false
            }
        }
        return (result ?? nil) ?? false
    }

    private func closeBoth() async {
        try? await a.link.sendRaw(command(StreamCommandValue.lost))
        try? await b.link.sendRaw(command(StreamCommandValue.lost))
    }

    // Every frame on our sub-stream goes across with its header's stream id kept; a closing command ends the pair.
    private func pass(_ from: Side, _ to: Side, _ lost: AsyncChannel<Void>) async {
        while let sdu = try? await from.frames.receive() {
            let header = Int(sdu[0])
            if header & Framing.streamMask != Self.stream { continue }
            if header & Framing.typeMask == FrameTypeValue.command && sdu.count > 1 {
                let code = Int(sdu[1])
                if Self.closing.contains(code) {
                    log("Relay: the \(from.name) closed its sub-stream (\(StreamCommandValue.name(code) ?? String(code)))")
                    lost.send(())
                    continue
                }
            }
            do { try await to.link.sendRaw(sdu) } catch { lost.send(()) }
            from.bump()
            if a.sent > 0 && b.sent > 0 && state == .opening {
                setState(.up)
                log("Relay: the Display and the band talk through the phone")
            }
        }
    }

    private func command(_ code: Int) -> [UInt8] { [UInt8(FrameTypeValue.command | Self.stream), UInt8(code)] }
    private func hex(_ v: Int) -> String { "0x" + String(v, radix: 16) }
}
