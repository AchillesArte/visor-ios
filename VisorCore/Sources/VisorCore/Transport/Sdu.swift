import Foundation

/// How long the message starting at these bytes is.
public enum Sdu {
    /// The DataX fixed header: two bytes of flags and length, two of channel id.
    public static let DATAX_HEADER = 4
    /// The AirShield DATA header: the frame byte, an 8 byte tag, and the block count.
    public static let AIRSHIELD_HEADER = 10
    /// A long COMMAND's head: the frame byte, the code with bit 7 set, a two byte length and a zero byte.
    public static let LONG_COMMAND_HEADER = 5
    public static let AES_BLOCK = 16
    /// Below this there is nothing to read the framing out of; also a short COMMAND's whole length.
    public static let MIN_HEAD = 2
    /// Set on the first byte of a DataX message, because it always carries a tag, and of a COMMAND frame.
    public static let DATAX_BIT = 0x80
    public static let TYPE_MASK = 0xC0
    /// A sub-stream's PLAINTEXT frame, the inner link setup of a relay: `[stream][length - 1]` and length bytes.
    static let PLAINTEXT_HEADER = 3
    static let LENGTH_HIGH_MASK = 0x3F
    static let LONG_COMMAND = 0x80

    /// The total length of the message starting at `head`, or nil if `head` is too short to say yet. Bit 7 means a
    /// bare DataX message until the handshake is done, and a COMMAND frame after it, when only those and DATA cross.
    /// A long COMMAND, a relay's advertisement, is `[0x80|stream][0x80][length, 2 bytes][0x00]` and length bytes.
    /// Type 00 is a sub-stream's PLAINTEXT frame, as libairshield's Substreams::frameSize measures it.
    public static func length(_ head: [UInt8], encrypted: Bool = false) -> Int? {
        if head.count < MIN_HEAD { return nil }
        let first = Int(head[0])
        if first & DATAX_BIT != 0 {
            if !encrypted { return DATAX_HEADER + (((first & LENGTH_HIGH_MASK) << 8) | Int(head[1])) }
            if Int(head[1]) & LONG_COMMAND == 0 { return MIN_HEAD }
            if head.count < LONG_COMMAND_HEADER { return nil }
            return LONG_COMMAND_HEADER + ((Int(head[2]) << 8) | Int(head[3]))
        }
        if first & TYPE_MASK == 0 { return PLAINTEXT_HEADER + Int(head[1]) }
        if head.count < AIRSHIELD_HEADER { return nil }
        return AIRSHIELD_HEADER + AES_BLOCK * (Int(head[9]) + 1)
    }

    /// How many bytes `length` needs to measure the message starting at `head`.
    public static func headSize(_ head: [UInt8]) -> Int { Int(head[0]) & DATAX_BIT != 0 ? LONG_COMMAND_HEADER : AIRSHIELD_HEADER }
}

/// Every SDU in both directions, so a session that misbehaves can be diffed against one that did not.
public protocol WireLog: AnyObject {
    /// `outbound` is true for a frame the phone sent.
    func trace(outbound: Bool, frame: [UInt8])
}

/// When a link last received, cheaply enough to sit on the read path of a video stream.
public final class LinkMeter: WireLog, @unchecked Sendable {
    private let clock: () -> Int64
    private let lock = NSLock()
    private var _lastRxAt: Int64 = 0
    public var lastRxAt: Int64 { lock.lock(); defer { lock.unlock() }; return _lastRxAt }
    public init(clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) { self.clock = clock }
    public func trace(outbound: Bool, frame: [UInt8]) {
        if outbound { return }
        let now = clock()
        lock.lock(); _lastRxAt = now; lock.unlock()
    }
}

/// A byte stream as SduStream reads and writes it: `read` returns up to `max` bytes, and 0 when the peer closed.
public protocol ByteStream: AnyObject {
    func read(max: Int) async throws -> [UInt8]
    func write(_ bytes: [UInt8]) async throws
}

/// Whole messages over a byte stream.
public final class SduStream: @unchecked Sendable {
    private let stream: ByteStream
    private let wireLog: WireLog?
    private let lock = NSLock()
    private var _encrypted = false

    public init(_ stream: ByteStream, wireLog: WireLog? = nil) { self.stream = stream; self.wireLog = wireLog }

    /// Set once the handshake is done: from then on bit 7 starts a COMMAND frame. See `Sdu.length`.
    public var encrypted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _encrypted }
        set { lock.lock(); _encrypted = newValue; lock.unlock() }
    }

    public func send(_ frame: [UInt8]) async throws {
        wireLog?.trace(outbound: true, frame: frame)
        do { try await stream.write(frame) } catch {
            throw TransportClosedError("the link went away while sending")
        }
    }

    /// Exactly one SDU.
    public func receive() async throws -> [UInt8] {
        var head = try await readExactly(Sdu.MIN_HEAD)
        let mode = encrypted
        var total = Sdu.length(head, encrypted: mode)
        if total == nil {
            head += try await readExactly(Sdu.headSize(head) - head.count)
            total = Sdu.length(head, encrypted: mode)
            precondition(total != nil, "a \(head.count) byte head still could not be measured")
        }
        let frame = head + (try await readExactly(total! - head.count))
        wireLog?.trace(outbound: false, frame: frame)
        return frame
    }

    private func readExactly(_ count: Int) async throws -> [UInt8] {
        if count == 0 { return [] }
        var out: [UInt8] = []
        out.reserveCapacity(count)
        while out.count < count {
            let got: [UInt8]
            do { got = try await stream.read(max: count - out.count) } catch let e as TransportClosedError { throw e } catch {
                throw TransportClosedError("the link went away while reading")
            }
            // Nothing: the peer closed the link.
            if got.isEmpty { throw TransportClosedError("the peer closed the link after \(out.count) of \(count) bytes") }
            out += got
        }
        return out
    }
}
