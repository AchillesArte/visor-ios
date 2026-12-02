/// Adaptive stream quality controller. All times are monotonic milliseconds.
public struct MediaStreamQuality {
    public enum Quality: String { case fullHD = "FULL_HD", high = "HIGH", medium = "MEDIUM", low = "LOW", veryLow = "VERY_LOW" }
    public struct Rung: Equatable {
        public let quality: Quality, bitrate: Int, frameRate: Int
    }
    private static let ladder: [Rung] = [
        Rung(quality: .fullHD, bitrate: 4_000_000, frameRate: 30),
        Rung(quality: .fullHD, bitrate: 3_500_000, frameRate: 24),
        Rung(quality: .high, bitrate: 2_500_000, frameRate: 30),
        Rung(quality: .medium, bitrate: 1_500_000, frameRate: 30),
        Rung(quality: .low, bitrate: 1_000_000, frameRate: 24),
        Rung(quality: .veryLow, bitrate: 600_000, frameRate: 24)
    ]
    private static let shares: [Float] = [1, 0.7, 0.5, 0.35]
    private var index = 0, share = 0, bad = 0
    private var lastChange: Int64 = 0, upAt: Int64 = 0, calmSince: Int64 = 0, baselineAt: Int64 = 0
    private var baseline = Int64.max
    private var blocked: [Int: Int64] = [:]

    public init() {}
    public var rung: Rung {
        let r = Self.ladder[index]
        return Rung(quality: r.quality, bitrate: Int(Float(r.bitrate) * Self.shares[share]), frameRate: r.frameRate)
    }
    public mutating func reset(now: Int64) {
        index = 0
        share = 0
        bad = 0
        lastChange = now
        upAt = 0
        calmSince = now
        baseline = .max
        blocked.removeAll()
    }
    private static func floor(thermal: String?, supported: Int?) -> Int {
        let heat: Int
        switch thermal {
        case "MODERATE": heat = 2
        case "SEVERE": heat = 4
        case "CRITICAL", "SHUTDOWN": heat = 5
        default: heat = 0
        }
        return max(heat, supported == 0 ? 4 : supported == 1 ? 3 : 0)
    }
    public mutating func step(now: Int64, fps: Int, delayMs: Int64, maxGapMs: Int64, thermal: String?,
                              supported: Int?, holdSize: Bool) -> Rung? {
        if now &- baselineAt > 15_000 || delayMs < baseline {
            baseline = delayMs
            baselineAt = now
        }
        let struggling = Float(fps) < Float(rung.frameRate) * 0.6 || delayMs &- baseline > 700 || maxGapMs > 900
        bad = struggling ? bad + 1 : 0
        if struggling { calmSince = now }
        let settled = now &- lastChange > 4_000
        let lowest = Self.floor(thermal: thermal, supported: supported)
        let canLowerShare = share + 1 < Self.shares.count
        if index < lowest {
            if !holdSize { return move(now, lowest, 0) }
            if canLowerShare && settled { return move(now, index, share + 1) }
        }
        if bad >= 2 && settled {
            if upAt > 0 && now &- upAt < 20_000 { blocked[index] = now &+ 180_000 }
            upAt = 0
            if holdSize && canLowerShare { return move(now, index, share + 1) }
            if !holdSize && index + 1 < Self.ladder.count { return move(now, index + 1, 0) }
        } else if now &- calmSince > 40_000 && settled {
            if share > 0 {
                upAt = now
                return move(now, index, share - 1)
            }
            if !holdSize && index > lowest && (blocked[index - 1] ?? 0) < now {
                upAt = now
                return move(now, index - 1, 0)
            }
        }
        return nil
    }
    public mutating func refused(now: Int64) -> Rung? {
        blocked[index] = now &+ 180_000
        return index + 1 < Self.ladder.count ? move(now, index + 1, share) : nil
    }
    private mutating func move(_ now: Int64, _ next: Int, _ nextShare: Int) -> Rung {
        index = next
        share = nextShare
        lastChange = now
        calmSince = now
        bad = 0
        baseline = .max
        return rung
    }
}
