import Foundation

/// Small async building blocks that stand in for the kotlinx.coroutines pieces core/session uses:
/// `Channel(UNLIMITED)`, `CompletableDeferred` and `Mutex`. All are lock-based so any task may use them.

/// An unbounded FIFO channel: `send` never waits; `receive` waits for an element, or throws once closed and empty.
public final class AsyncChannel<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [Element] = []
    private var head = 0
    private var waiters: [(id: UInt64, cont: CheckedContinuation<Element, Error>)] = []
    private var nextWaiter: UInt64 = 0
    private var closed = false
    private var closeError: Error?

    public init() {}

    /// False when the channel is closed (Kotlin `trySend(...).isSuccess`).
    @discardableResult
    public func send(_ element: Element) -> Bool {
        lock.lock()
        if closed { lock.unlock(); return false }
        if !waiters.isEmpty {
            let w = waiters.removeFirst()
            lock.unlock()
            w.cont.resume(returning: element)
            return true
        }
        buffer.append(element)
        lock.unlock()
        return true
    }

    /// An element if one is buffered, else nil, without waiting.
    public func tryReceive() -> Element? {
        lock.lock(); defer { lock.unlock() }
        return popLocked()
    }

    private func popLocked() -> Element? {
        guard head < buffer.count else { return nil }
        let e = buffer[head]
        head += 1
        if head > 64 && head * 2 > buffer.count { buffer.removeFirst(head); head = 0 }
        return e
    }

    public func receive() async throws -> Element {
        lock.lock()
        if let e = popLocked() { lock.unlock(); return e }
        if closed {
            let error = closeError ?? ChannelClosed()
            lock.unlock()
            throw error
        }
        let id = nextWaiter
        nextWaiter += 1
        lock.unlock()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Element, Error>) in
                lock.lock()
                if let e = popLocked() { lock.unlock(); cont.resume(returning: e); return }
                if closed || Task.isCancelled {
                    let error: Error = Task.isCancelled ? CancellationError() : (closeError ?? ChannelClosed())
                    lock.unlock(); cont.resume(throwing: error); return
                }
                waiters.append((id, cont))
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let i = waiters.firstIndex { $0.id == id }
            let w = i.map { waiters.remove(at: $0) }
            lock.unlock()
            w?.cont.resume(throwing: CancellationError())
        }
    }

    /// Close; buffered elements can still be received. Waiters get [error] or [ChannelClosed].
    public func close(_ error: Error? = nil) {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        closeError = error
        let ws = waiters
        waiters = []
        lock.unlock()
        for w in ws { w.cont.resume(throwing: error ?? ChannelClosed()) }
    }

    public var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
}

public struct ChannelClosed: Error, Equatable { public init() {} }

/// Kotlin `CompletableDeferred`: completes once; `complete` says whether this call did it.
public final class Deferred<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var waiters: [(id: UInt64, cont: CheckedContinuation<Value, Error>)] = []
    private var nextWaiter: UInt64 = 0

    public init() {}

    public var isCompleted: Bool { lock.lock(); defer { lock.unlock() }; return result != nil }

    @discardableResult public func complete(_ value: Value) -> Bool { finish(.success(value)) }
    @discardableResult public func completeExceptionally(_ error: Error) -> Bool { finish(.failure(error)) }

    private func finish(_ r: Result<Value, Error>) -> Bool {
        lock.lock()
        if result != nil { lock.unlock(); return false }
        result = r
        let ws = waiters
        waiters = []
        lock.unlock()
        for w in ws { w.cont.resume(with: r) }
        return true
    }

    public func await() async throws -> Value {
        lock.lock()
        if let r = result { lock.unlock(); return try r.get() }
        let id = nextWaiter
        nextWaiter += 1
        lock.unlock()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Value, Error>) in
                lock.lock()
                if let r = result { lock.unlock(); cont.resume(with: r); return }
                if Task.isCancelled { lock.unlock(); cont.resume(throwing: CancellationError()); return }
                waiters.append((id, cont))
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let i = waiters.firstIndex { $0.id == id }
            let w = i.map { waiters.remove(at: $0) }
            lock.unlock()
            w?.cont.resume(throwing: CancellationError())
        }
    }
}

/// A FIFO async mutex (Kotlin `Mutex.withLock`). Not reentrant.
public final class AsyncLock: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func withLock<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }

    private func acquire() async {
        lock.lock()
        if !held { held = true; lock.unlock(); return }
        lock.unlock()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !held { held = true; lock.unlock(); cont.resume(); return }
            waiters.append(cont)
            lock.unlock()
        }
    }

    private func release() {
        lock.lock()
        if waiters.isEmpty { held = false; lock.unlock(); return }
        let next = waiters.removeFirst()
        lock.unlock()
        next.resume() // ownership passes straight to the next waiter
    }
}

/// Thrown by [withTimeout] when the deadline passes first.
public struct TimeoutReached: Error, Equatable { public init() {} }

/// Kotlin `withTimeoutOrNull`: the body's value, or nil if [millis] pass first (the body is then cancelled).
public func withTimeoutOrNil<T>(_ millis: Int64, _ body: @escaping () async throws -> T) async throws -> T? {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(max(0, millis)) * 1_000_000)
            return nil
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { return nil }
        return first
    }
}

/// Monotonic nanoseconds (Kotlin `System.nanoTime`).
@inline(__always) public func monotonicNanos() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
