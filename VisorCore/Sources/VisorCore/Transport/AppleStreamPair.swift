#if canImport(Darwin)
import Foundation
import CoreFoundation

/// A Foundation InputStream/OutputStream pair (an EASession's, or a CBL2CAPChannel's) as a ClosableByteStream.
///
/// Apple's accessory and L2CAP streams are delegate-driven: they must be scheduled on a run loop, read when they say
/// hasBytesAvailable and written when they say hasSpaceAvailable. One private thread owns that run loop. Inbound bytes
/// go into a ByteChunkBuffer for `read`; outbound bytes queue until the stream has space. `owner` keeps the EASession or
/// the channel and its peripheral alive for as long as the streams are open.
public final class AppleStreamPair: NSObject, ClosableByteStream, StreamDelegate, @unchecked Sendable {
    private let input: InputStream
    private let output: OutputStream
    private var owner: AnyObject?
    private let inbound = ByteChunkBuffer()
    private let lock = NSLock()
    private var pending: [UInt8] = []
    private var writeWaiters: [(Int, CheckedContinuation<Void, Error>)] = []
    private var written = 0
    private var queued = 0
    private var closed = false
    private var loop: CFRunLoop?
    private let started = DispatchSemaphore(value: 0)

    public init(input: InputStream, output: OutputStream, owner: AnyObject?) {
        self.input = input; self.output = output; self.owner = owner
        super.init()
        let thread = Thread { [weak self] in self?.runLoopMain() }
        thread.name = "visor.streams"
        thread.qualityOfService = .userInitiated
        thread.start()
        started.wait()
    }

    private func runLoopMain() {
        let rl = RunLoop.current
        lock.withLock { loop = CFRunLoopGetCurrent() }
        input.delegate = self; output.delegate = self
        input.schedule(in: rl, forMode: .default); output.schedule(in: rl, forMode: .default)
        input.open(); output.open()
        started.signal()
        // A port keeps the loop alive between events; it ends when close() stops it.
        rl.add(NSMachPort(), forMode: .default)
        while lock.withLock({ !closed }) { _ = rl.run(mode: .default, before: .distantFuture) }
    }

    private func onLoop(_ block: @escaping () -> Void) {
        guard let rl = lock.withLock({ loop }) else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    public func read(max: Int) async throws -> [UInt8] { try await inbound.read(max: max) }

    public func write(_ bytes: [UInt8]) async throws {
        if bytes.isEmpty { return }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let ok: Bool = lock.withLock {
                if closed { return false }
                pending += bytes; queued += bytes.count
                writeWaiters.append((queued, c))
                return true
            }
            if !ok { c.resume(throwing: TransportClosedError("the link went away while sending")); return }
            onLoop { [weak self] in self?.flush() }
        }
    }

    /// On the loop thread: write as much as the stream takes, then release the writers whose bytes are all out.
    private func flush() {
        while output.hasSpaceAvailable {
            let chunk: [UInt8] = lock.withLock { Array(pending.prefix(4096)) }
            if chunk.isEmpty { break }
            let n = chunk.withUnsafeBufferPointer { output.write($0.baseAddress!, maxLength: chunk.count) }
            if n <= 0 { fail(TransportClosedError("the link went away while sending")); return }
            let done: [CheckedContinuation<Void, Error>] = lock.withLock {
                pending.removeFirst(n); written += n
                let ready = writeWaiters.filter { $0.0 <= written }.map { $0.1 }
                writeWaiters.removeAll { $0.0 <= written }
                return ready
            }
            for c in done { c.resume() }
        }
    }

    private func drain() {
        var buf = [UInt8](repeating: 0, count: 4096)
        while input.hasBytesAvailable {
            let n = buf.withUnsafeMutableBufferPointer { input.read($0.baseAddress!, maxLength: $0.count) }
            if n < 0 { fail(TransportClosedError("the link went away while reading")); return }
            if n == 0 { fail(nil); return }
            inbound.append(Array(buf.prefix(n)))
        }
    }

    public func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        switch eventCode {
        case .hasBytesAvailable: drain()
        case .hasSpaceAvailable: flush()
        case .errorOccurred: fail(TransportClosedError("stream error: \(aStream.streamError.map { "\($0)" } ?? "unknown")"))
        case .endEncountered: fail(nil)
        default: break
        }
    }

    private func fail(_ error: Error?) {
        inbound.finish(error)
        let waiting: [CheckedContinuation<Void, Error>] = lock.withLock {
            let w = writeWaiters.map { $0.1 }; writeWaiters = []; pending = []; return w
        }
        for c in waiting { c.resume(throwing: error ?? TransportClosedError("the glasses closed the link")) }
    }

    public func close() {
        let first: Bool = lock.withLock { if closed { return false }; closed = true; return true }
        if !first { return }
        fail(TransportClosedError("closed"))
        onLoop { [self] in
            input.close(); output.close()
            input.remove(from: .current, forMode: .default); output.remove(from: .current, forMode: .default)
            input.delegate = nil; output.delegate = nil
            owner = nil
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
    }
}
#endif
