/// Capture-time playout with a pair of monotonic rolling extrema.
public struct MediaPlayout {
    private struct Window {
        var entries = [(time: Int64, lag: Int64)]()
        var first = 0

        mutating func insert(time: Int64, lag: Int64, lower: Bool) -> Int64 {
            while entries.count > first, let end = entries.last,
                  lower ? end.lag >= lag : end.lag <= lag { entries.removeLast() }
            entries.append((time, lag))
            while entries[first].time < time &- 10_000_000 { first += 1 }
            if first >= 64 && first >= entries.count / 2 {
                entries.removeFirst(first)
                first = 0
            }
            return entries[first].lag
        }
    }

    private var lows = Window()
    private var highs = Window()
    private var delay: Int64 = 20_000
    private var lastTime: Int64 = 0

    public init() {}

    public mutating func due(ptsUs: Int64, arrivedNs: Int64) -> Int64 {
        let time = arrivedNs / 1_000
        let lag = time &- ptsUs
        if lows.first < lows.entries.count {
            let jump = lag &- lows.entries[lows.first].lag
            if jump != Int64.min && jump.magnitude > 3_000_000 {
                lows = Window()
                highs = Window()
                lastTime = 0
            }
        }
        let offset = lows.insert(time: time, lag: lag, lower: true)
        let high = highs.insert(time: time, lag: lag, lower: false)
        let target = min(500_000, max(20_000, high &- offset &+ 15_000))
        delay = target >= delay || lastTime == 0 ? target : max(target, delay &- ((time &- lastTime) / 100))
        lastTime = time
        return (ptsUs &+ offset &+ delay) &* 1_000
    }
}
