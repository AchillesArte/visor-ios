import Foundation

// The platform-neutral half of the iOS links (ExternalAccessory iAP2 and CoreBluetooth L2CAP). Both hand Visor a pair of
// Foundation streams; what is left to share is (1) a buffer that turns pushed bytes into the pulled `ByteStream.read`,
// (2) a raw-bytes tap that records every chunk before SDU framing, and (3) a Transport that opens a byte stream and runs
// SduStream over it exactly as BluetoothRfcommTransport does. This file compiles on Windows too, so its tests run here.

/// Every chunk of bytes both ways, before any SDU framing. The first live run on a new link (iAP2, L2CAP) uses it to
/// prove that the link carries the same bytes as Android/Windows RFCOMM: the glasses' first inbound bytes there are an
/// unprompted RequestEncryption (DataX channel 0x8001, svc 5, type 1).
public protocol RawByteTap: AnyObject {
    func raw(outbound: Bool, bytes: [UInt8])
}

/// Bytes pushed by a producer (a stream delegate) and pulled by `read`. `read` returns whatever is buffered, up to
/// `max`, waits while nothing is, and returns [] once the producer finished and the buffer is drained (peer closed).
public final class ByteChunkBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffered: [UInt8] = []
    private var finished = false
    private var failure: Error?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// Producer side: more bytes arrived.
    public func append(_ bytes: [UInt8]) {
        if bytes.isEmpty { return }
        let wake: [CheckedContinuation<Void, Never>] = lock.withLock {
            if finished { return [] }
            buffered += bytes
            let w = waiters; waiters = []; return w
        }
        for w in wake { w.resume() }
    }

    /// Producer side: no more bytes. With an error, reads after the drain throw it instead of returning [].
    public func finish(_ error: Error? = nil) {
        let wake: [CheckedContinuation<Void, Never>] = lock.withLock {
            if finished { return [] }
            finished = true; failure = error
            let w = waiters; waiters = []; return w
        }
        for w in wake { w.resume() }
    }

    public var isFinished: Bool { lock.withLock { finished } }
    public var count: Int { lock.withLock { buffered.count } }

    public func read(max: Int) async throws -> [UInt8] {
        while true {
            enum Step { case bytes([UInt8]), end, fail(Error), wait }
            let step: Step = lock.withLock {
                if !buffered.isEmpty {
                    let n = Swift.min(max, buffered.count)
                    let out = Array(buffered.prefix(n))
                    buffered.removeFirst(n)
                    return .bytes(out)
                }
                if finished { return failure.map { .fail($0) } ?? .end }
                return .wait
            }
            switch step {
            case .bytes(let b): return b
            case .end: return []
            case .fail(let e): throw e
            case .wait:
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    let ready: Bool = lock.withLock {
                        if !buffered.isEmpty || finished { return true }
                        waiters.append(c); return false
                    }
                    if ready { c.resume() }
                }
            }
        }
    }
}

/// A byte stream that reports every chunk to a RawByteTap.
public final class TappedByteStream: ClosableByteStream, @unchecked Sendable {
    private let inner: ClosableByteStream
    private let tap: RawByteTap
    public init(_ inner: ClosableByteStream, tap: RawByteTap) { self.inner = inner; self.tap = tap }
    public func read(max: Int) async throws -> [UInt8] {
        let b = try await inner.read(max: max)
        if !b.isEmpty { tap.raw(outbound: false, bytes: b) }
        return b
    }
    public func write(_ bytes: [UInt8]) async throws {
        tap.raw(outbound: true, bytes: bytes)
        try await inner.write(bytes)
    }
    public func close() { inner.close() }
}

/// A Transport over any byte stream the platform can open: SDUs framed by SduStream, as RFCOMM and TCP frame them.
/// `open` runs on each connect; it throws TransportConnectError with the reason a person can act on.
public final class OpenedStreamTransport: Transport, @unchecked Sendable {
    public let name: String
    private let opener: () async throws -> ClosableByteStream
    private let wireLog: WireLog?
    private let tap: RawByteTap?
    private let lock = NSLock()
    private var socket: ClosableByteStream?
    private var stream: SduStream?
    private var closes = 0

    public init(name: String, wireLog: WireLog? = nil, tap: RawByteTap? = nil,
                open: @escaping () async throws -> ClosableByteStream) {
        self.name = name; self.wireLog = wireLog; self.tap = tap; self.opener = open
    }

    public func connect() async throws {
        shut()
        let before = lock.withLock { closes }
        var opened = try await opener()
        if let tap { opened = TappedByteStream(opened, tap: tap) }
        let stale = lock.withLock { () -> Bool in
            if closes != before { return true }
            socket = opened
            stream = SduStream(opened, wireLog: wireLog)
            return false
        }
        if stale {
            opened.close()
            throw TransportClosedError("the link was closed while it was opening")
        }
    }

    public func send(_ frame: [UInt8]) async throws { try await open().send(frame) }
    public func receive() async throws -> [UInt8] { try await open().receive() }
    public func handshakeDone() { lock.withLock { stream?.encrypted = true } }

    public func close() {
        lock.withLock { closes += 1 }
        shut()
    }

    private func shut() {
        let s: ClosableByteStream? = lock.withLock { stream = nil; let s = socket; socket = nil; return s }
        s?.close()
    }

    private func open() throws -> SduStream {
        guard let s = lock.withLock({ stream }) else { throw TransportClosedError("not connected") }
        return s
    }
}

/// What the glasses publish for an LE L2CAP link (Android BluetoothLeTransport.kt / LeKeeper.kt): the GATT service,
/// the characteristic that names the PSM, and the PSM the glasses usually listen on. The Neural Band's PSM is 129.
public enum MetaLe {
    public static let SERVICE_UUID = "0000FD5F-0000-1000-8000-00805F9B34FB"
    public static let PSM_CHARACTERISTIC_UUID = "05ACBE9F-6F61-4CA9-80BF-C8BBB52991C0"
    public static let DEFAULT_PSM = 0x80

    /// The PSM characteristic is 16-bit little-endian words, e.g. `00 00 81 00`; the channel's PSM is the word in the
    /// LE dynamic range, else the fixed one. Kotlin `parsePsm`.
    public static func parsePsm(_ value: [UInt8]) -> Int? {
        let words = (0..<(value.count / 2)).map { Int(value[$0 * 2]) | (Int(value[$0 * 2 + 1]) << 8) }
        return words.first { (0x80...0xFF).contains($0) } ?? words.first { (0x01...0x7F).contains($0) }
    }
}
