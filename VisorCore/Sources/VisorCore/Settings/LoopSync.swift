import Foundation

// kotlinx Mutex and CompletableDeferred as GlassesSettings uses them, on the connection's serial loop. A suspended
// coroutine is a closure; resuming one is a dispatch (`loop.run`), as kotlinx resumes a waiter on its dispatcher.

// kotlinx Mutex: LoopMutex in GlassesConnection.swift.

/// kotlinx `CompletableDeferred<Unit>`: complete resumes each waiter as a dispatched closure.
final class LoopDeferred {
    private let loop: ConnectionLoop
    private(set) var isCompleted = false
    private var waiters: [(id: Int, resume: () -> Void)] = []
    private var nextId = 0
    init(_ loop: ConnectionLoop) { self.loop = loop }

    @discardableResult
    func complete() -> Bool {
        if isCompleted { return false }
        isCompleted = true
        let w = waiters
        waiters = []
        for x in w { loop.run(x.resume) }
        return true
    }

    /// `withTimeoutOrNull(millis) { await() } != null`. The timer starts first, as withTimeoutOrNull's does; on timeout
    /// the waiter goes and its cancellation resumes as a dispatched closure.
    func await(timeout millis: Int64, _ k: @escaping (_ completed: Bool) -> Void) {
        if isCompleted { k(true); return }
        let id = nextId
        nextId += 1
        var timer: LoopTimer?
        timer = loop.after(millis) { [self] in
            waiters.removeAll { $0.id == id }
            loop.run { k(false) }
        }
        waiters.append((id, { timer?.cancel(); k(true) }))
    }
}

/// Kotlin `connection.pair.filterNotNull().distinctUntilChanged().collect { }`, launched; the body may suspend, and
/// the next value is looked at when it is done (StateFlow conflation in between).
final class PairWatch {
    private let connection: GlassesConnection
    private let handle: (String, @escaping () -> Void) -> Void
    private var lastRaw: String??
    private var lastSerial: String?
    private var busy = false, pending = false, scheduled = false, active = true
    private var token: UInt64?

    init(_ connection: GlassesConnection, _ handle: @escaping (String, _ done: @escaping () -> Void) -> Void) {
        self.connection = connection
        self.handle = handle
        connection.loop.run { [weak self] in
            guard let self, self.active else { return }
            self.token = connection.pairUpdates.observe { [weak self] _ in self?.poke() }
            self.check()
        }
    }

    func cancel() { active = false; if let token { connection.pairUpdates.unobserve(token) } }

    private func poke() {
        guard active else { return }
        pending = true
        if busy || scheduled { return }
        scheduled = true
        connection.loop.run { [self] in scheduled = false; check() }
    }

    private func check() {
        while active {
            pending = false
            let v = connection.pair
            if case let .some(old) = lastRaw, old == v { if pending { continue } else { return } }
            lastRaw = .some(v)
            if let serial = v, serial != lastSerial {
                lastSerial = serial
                busy = true
                var sync = true, finished = false
                handle(serial) { [self] in
                    busy = false
                    finished = true
                    if !sync, pending { check() }
                }
                sync = false
                if !finished { return }
            }
            if !pending { return }
        }
    }
}
