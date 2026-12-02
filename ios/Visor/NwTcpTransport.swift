import Foundation
import Network
import VisorCore

/// The glasses' Wi-Fi socket over Network.framework.
/// iOS does not route a BSD socket to a Personal Hotspot client (it times out), but NWConnection reaches it via bridge100.
final class NwByteStream: ByteStream, @unchecked Sendable {
    let conn: NWConnection
    init(_ conn: NWConnection) { self.conn = conn }

    func read(max: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<[UInt8], Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, done, error in
                if let data, !data.isEmpty { c.resume(returning: [UInt8](data)); return }
                if error != nil || done { c.resume(throwing: TransportClosedError("the link went away while reading")); return }
                c.resume(returning: [])
            }
        }
    }

    func write(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(bytes), completion: .contentProcessed { error in
                if error != nil { c.resume(throwing: TransportClosedError("the link went away while sending")) } else { c.resume() }
            })
        }
    }
}

final class NwTcpTransport: Transport, @unchecked Sendable {
    private let host: String
    private let port: Int
    private let wireLog: WireLog?
    private let timeout: Double
    private let say: (String) -> Void
    private let lock = NSLock()
    private var conn: NWConnection?
    private var stream: SduStream?
    private var closes = 0
    private static let queue = DispatchQueue(label: "visor.nwtcp")

    init(host: String, port: Int, wireLog: WireLog?, timeout: Double = 10, say: @escaping (String) -> Void) {
        self.host = host; self.port = port; self.wireLog = wireLog; self.timeout = timeout; self.say = say
    }

    func connect() async throws {
        let before = lock.withLock { closes }
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw TransportConnectError(.noAnswer, "bad port \(port)")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = Int(timeout.rounded(.up))
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = true
        let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: params)
        let (host, port, timeout, say) = (self.host, self.port, self.timeout, self.say)
        let started = Date()
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            let once = NSLock(); var resumed = false
            func finish(_ r: Result<Void, Error>) {
                once.lock(); defer { once.unlock() }
                if resumed { return }
                resumed = true; k.resume(with: r)
            }
            c.stateUpdateHandler = { state in
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                switch state {
                case .ready:
                    let via = c.currentPath?.availableInterfaces.first?.name ?? "?"
                    say("wifi: NWConnection \(host):\(port) ready via \(via) after \(ms) ms")
                    finish(.success(()))
                case let .waiting(e):
                    say("wifi: NWConnection waiting (\(e)) at \(ms) ms")
                case let .failed(e):
                    c.cancel()
                    finish(.failure(TransportConnectError(.noAnswer, "nothing answered on \(host):\(port) (\(e))")))
                case .cancelled:
                    finish(.failure(TransportClosedError("the link was closed while it was opening")))
                default: break
                }
            }
            c.start(queue: Self.queue)
            Self.queue.asyncAfter(deadline: .now() + timeout) {
                if c.state != .ready {
                    finish(.failure(TransportConnectError(.noAnswer, "nothing answered on \(host):\(port) (connect timed out)")))
                    c.cancel()
                }
            }
        }
        let stale = lock.withLock { () -> Bool in
            if closes != before { return true }
            conn = c
            stream = SduStream(NwByteStream(c), wireLog: wireLog)
            return false
        }
        if stale { c.cancel(); throw TransportClosedError("the link was closed while it was opening") }
    }

    func send(_ frame: [UInt8]) async throws { try await open().send(frame) }
    func receive() async throws -> [UInt8] { try await open().receive() }
    func handshakeDone() { lock.withLock { stream?.encrypted = true } }

    func close() {
        let c: NWConnection? = lock.withLock { closes += 1; let c = conn; conn = nil; stream = nil; return c }
        c?.cancel()
    }

    private func open() throws -> SduStream {
        guard let s = lock.withLock({ stream }) else { throw TransportClosedError("not connected") }
        return s
    }
}
