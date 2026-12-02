import Foundation

// How the Kotlin helpers read GlassesConnection, ported to the connection's serial loop. A Kotlin collector is a
// coroutine on the connection's dispatcher: an emission resumes it as one dispatched task, which then takes every
// value waiting before it suspends again. Matching that keeps the helpers' order of effects the Kotlin one.

/// Kotlin `sharedFlow.collect { }`: values from now on, handled in order on the loop, each batch as one closure.
final class LoopCollector<T> {
    private let loop: ConnectionLoop
    private let source: Broadcast<T>
    private let handle: (T) -> Void
    private var buffer: [T] = []
    private var scheduled = false
    private var active = true
    private var token: UInt64 = 0

    init(_ loop: ConnectionLoop, _ source: Broadcast<T>, _ handle: @escaping (T) -> Void) {
        self.loop = loop
        self.source = source
        self.handle = handle
        token = source.observe { [weak self] v in self?.offer(v) }
    }

    func cancel() {
        active = false
        buffer = []
        source.unobserve(token)
    }

    private func offer(_ v: T) {
        guard active else { return }
        buffer.append(v)
        if scheduled { return }
        scheduled = true
        loop.run { [self] in
            scheduled = false
            while active, !buffer.isEmpty { handle(buffer.removeFirst()) }
        }
    }
}

/// The subscriber slots of a Kotlin StateFlow (kotlinx AbstractSharedFlow): a change wakes the collectors in slot
/// order, and a new collector takes the first free slot searching on from the last one taken, the table doubling
/// when full. Two waiting helpers answered by one change answer in this order.
final class StateSlots {
    private var slots: [StateCollector?] = []
    private var used: [Bool] = []
    private var nCollectors = 0
    private var nextIndex = 0

    func allocate(_ c: StateCollector) -> Int {
        if slots.isEmpty { slots = [nil, nil]; used = [false, false] }
        else if nCollectors >= slots.count {
            slots += [StateCollector?](repeating: nil, count: slots.count)
            used += [Bool](repeating: false, count: used.count)
        }
        var index = nextIndex
        var found = -1
        while found < 0 {
            if !used[index] { found = index }
            index += 1
            if index >= slots.count { index = 0 }
        }
        nextIndex = index
        nCollectors += 1
        used[found] = true
        slots[found] = c
        return found
    }

    func free(_ index: Int) {
        nCollectors -= 1
        if nCollectors == 0 { nextIndex = 0 }
        used[index] = false
        slots[index] = nil
    }

    func makePending() { for c in slots { c?.poke() } }
}

/// Kotlin `connection.state.collect { }`: the state when the collector starts, then the newest state each time it is
/// resumed, skipping a state equal to the last one it saw (StateFlow's conflation).
final class StateCollector {
    private let connection: GlassesConnection
    private let handle: (GlassesState) -> Void
    private var last: GlassesState?
    private var slot: Int?
    private var scheduled = false
    private var running = false
    private var pending = false
    private var active = true

    /// [now]: start at once (Kotlin `CoroutineStart.UNDISPATCHED`); else as the next loop closure (a plain `launch`).
    init(_ connection: GlassesConnection, now: Bool, _ handle: @escaping (GlassesState) -> Void) {
        self.connection = connection
        self.handle = handle
        if now { begin() } else { connection.loop.run { [weak self] in self?.begin() } }
    }

    func cancel() {
        active = false
        if let slot { connection.stateSlots.free(slot) }
        slot = nil
    }

    private func begin() {
        guard active else { return }
        slot = connection.stateSlots.allocate(self)
        check()
    }

    /// StateFlowSlot.makePending: a running collector looks again before it waits; a waiting one is resumed.
    func poke() {
        guard active else { return }
        pending = true
        if running || scheduled { return }
        scheduled = true
        connection.loop.run { [self] in
            scheduled = false
            check()
        }
    }

    private func check() {
        running = true
        repeat {
            pending = false
            guard active else { break }
            let s = connection.state
            if last == nil || last != s {
                last = s
                handle(s)
            }
        } while pending && active
        running = false
    }
}

/// Kotlin `connection.state.map(f).distinctUntilChanged().collect { }`, launched (it starts on the next loop closure).
final class StateWatch<V: Equatable> {
    private var collector: StateCollector?
    private var last: V?
    private var seen = false

    init(_ connection: GlassesConnection, _ map: @escaping (GlassesState) -> V, _ handle: @escaping (V) -> Void) {
        collector = StateCollector(connection, now: false) { [weak self] s in
            guard let self else { return }
            let v = map(s)
            if self.seen, self.last == v { return }
            self.seen = true
            self.last = v
            handle(v)
        }
    }

    func cancel() { collector?.cancel() }
}

/// A coroutine `Job` stand-in for the helpers' `wait`: a launched delay that can be cancelled before or after it starts.
final class LoopJob {
    private(set) var cancelled = false
    var timer: LoopTimer?
    func cancel() { cancelled = true; timer?.cancel(); timer = nil }
}

extension GlassesConnection {
    /// `scope.launch { delay(millis); body() }`: the delay starts on the next loop closure, as a launched coroutine's does.
    func launchDelay(_ millis: Int64, _ body: @escaping () -> Void) -> LoopJob {
        let job = LoopJob()
        loop.run { [loop] in
            guard !job.cancelled else { return }
            job.timer = loop.after(millis) {
                guard !job.cancelled else { return }
                job.timer = nil
                body()
            }
        }
        return job
    }

    /// Run on the loop: at once when already there, else as the next closure.
    func onLoopNow(_ work: @escaping () -> Void) { if loop.isCurrent { work() } else { loop.run(work) } }

    /// Run [work] on the connection's loop, where its helpers (settings, captions...) expect to be called from.
    public func perform(_ work: @escaping () -> Void) { onLoopNow(work) }

    /// A random version 4 uuid as Java's `UUID.randomUUID().toString()` writes it.
    func randomUuidText() -> String { uuidText(LinkUuid.random(using: random)) }
}

// MARK: - Kotlin text

/// Kotlin's `Char.isWhitespace()` on the JVM: Java's `isWhitespace` or `isSpaceChar`.
func kotlinIsWhitespace(_ u: UInt16) -> Bool {
    switch u {
    case 0x09...0x0D, 0x1C...0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: return true
    default: return false
    }
}

/// Kotlin's `String.trim()`: drops leading and trailing [kotlinIsWhitespace] chars.
func kotlinTrim(_ s: String) -> String {
    let u = Array(s.utf16)
    var a = 0, b = u.count
    while a < b, kotlinIsWhitespace(u[a]) { a += 1 }
    while b > a, kotlinIsWhitespace(u[b - 1]) { b -= 1 }
    if a == 0, b == u.count { return s }
    return String(decoding: u[a..<b], as: UTF16.self)
}

/// Kotlin's `String.isBlank()`.
func kotlinIsBlank(_ s: String) -> Bool { s.utf16.allSatisfy(kotlinIsWhitespace) }
