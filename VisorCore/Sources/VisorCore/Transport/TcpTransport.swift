import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A connected TCP socket as a ByteStream. Blocking calls run on their own threads, off the async pool.
final class SocketStream: ByteStream, @unchecked Sendable {
    #if os(Windows)
    typealias Handle = SOCKET
    #else
    typealias Handle = Int32
    #endif
    private let handle: Handle
    private let lock = NSLock()
    private var closed = false
    private let readQueue = DispatchQueue(label: "visor.tcp.read")
    private let writeQueue = DispatchQueue(label: "visor.tcp.write")

    init(_ handle: Handle) { self.handle = handle }

    func read(max: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<[UInt8], Error>) in
            readQueue.async { [self] in
                var buf = [UInt8](repeating: 0, count: max)
                #if os(Windows)
                let n = buf.withUnsafeMutableBytes { Int(recv(handle, $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(max), 0)) }
                #else
                let n = buf.withUnsafeMutableBytes { recv(handle, $0.baseAddress!, max, 0) }
                #endif
                if n < 0 { c.resume(throwing: TransportClosedError("the link went away while reading")); return }
                c.resume(returning: Array(buf.prefix(Int(n))))
            }
        }
    }

    func write(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            writeQueue.async { [self] in
                var at = 0
                while at < bytes.count {
                    #if os(Windows)
                    let n = bytes.withUnsafeBytes { Int(send(handle, $0.baseAddress!.advanced(by: at).assumingMemoryBound(to: CChar.self), Int32(bytes.count - at), 0)) }
                    #else
                    let n = bytes.withUnsafeBytes { Darwin_or_Glibc_send(handle, $0.baseAddress!.advanced(by: at), bytes.count - at) }
                    #endif
                    if n <= 0 { c.resume(throwing: TransportClosedError("the link went away while sending")); return }
                    at += n
                }
                c.resume()
            }
        }
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        if closed { return }
        closed = true
        #if os(Windows)
        shutdown(handle, Int32(SD_BOTH)); closesocket(handle)
        #else
        shutdown(handle, Int32(SHUT_RDWR)); _ = Glibc_or_Darwin_close(handle)
        #endif
    }
}

#if !os(Windows)
@inline(__always) private func Darwin_or_Glibc_send(_ h: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Int { send(h, p, n, 0) }
@inline(__always) private func Glibc_or_Darwin_close(_ h: Int32) -> Int32 { close(h) }
#endif

/// The glasses' own socket on Wi-Fi. It carries raw SDUs, framed exactly as on RFCOMM.
public final class TcpTransport: Transport, @unchecked Sendable {
    private let host: String
    private let port: Int
    private let wireLog: WireLog?
    private let connectTimeoutMillis: Int
    private let lock = NSLock()
    private var socket: SocketStream?
    private var stream: SduStream?
    /// Counts closes, so a connect that was in flight when one happened does not undo it.
    private var closes = 0

    public init(host: String, port: Int, wireLog: WireLog? = nil, connectTimeoutMillis: Int = 10_000) {
        self.host = host; self.port = port; self.wireLog = wireLog; self.connectTimeoutMillis = connectTimeoutMillis
    }

    public func connect() async throws {
        let before = lock.withLock { closes }
        let (host, port, millis) = (self.host, self.port, connectTimeoutMillis)
        let opened: SocketStream = try await withCheckedThrowingContinuation { c in
            Thread.detachNewThread {
                do { c.resume(returning: SocketStream(try openSocket(host, port, millis))) }
                catch let e as SocketError { c.resume(throwing: TransportConnectError(.noAnswer, "nothing answered on \(host):\(port) (\(e.text))")) }
                catch { c.resume(throwing: error) }
            }
        }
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
        let s: SocketStream? = lock.withLock { closes += 1; let s = socket; socket = nil; stream = nil; return s }
        s?.close()
    }

    private func open() throws -> SduStream {
        guard let s = lock.withLock({ stream }) else { throw TransportClosedError("not connected") }
        return s
    }
}

/// A blocking connect with a timeout and TCP_NODELAY; throws a SocketError with the reason.
private func openSocket(_ host: String, _ port: Int, _ millis: Int) throws -> SocketStream.Handle {
    #if os(Windows)
    var wsa = WSADATA()
    _ = WSAStartup(0x0202, &wsa)
    #endif
    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    #if os(Windows)
    hints.ai_socktype = Int32(SOCK_STREAM)
    hints.ai_protocol = Int32(IPPROTO_TCP.rawValue)
    #elseif canImport(Glibc)
    hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
    #else
    hints.ai_socktype = SOCK_STREAM // Darwin: a plain Int32
    #endif
    var res: UnsafeMutablePointer<addrinfo>?
    let rc = getaddrinfo(host, String(port), &hints, &res)
    guard rc == 0, let first = res else { throw SocketError("cannot resolve \(host) (\(rc))") }
    defer { freeaddrinfo(res) }
    var lastError = "no address"
    var ai: UnsafeMutablePointer<addrinfo>? = first
    while let a = ai {
        let s = socket(a.pointee.ai_family, a.pointee.ai_socktype, a.pointee.ai_protocol)
        #if os(Windows)
        if s == INVALID_SOCKET { lastError = "socket failed (\(WSAGetLastError()))"; ai = a.pointee.ai_next; continue }
        var nb: u_long = 1
        ioctlsocket(s, FIONBIO, &nb)
        _ = WinSDK.connect(s, a.pointee.ai_addr, Int32(a.pointee.ai_addrlen))
        var wset = fd_set(); wset.fd_count = 1; wset.fd_array.0 = s
        var eset = wset
        var tv = timeval(tv_sec: Int32(millis / 1000), tv_usec: Int32((millis % 1000) * 1000))
        let ready = select(0, nil, &wset, &eset, &tv)
        var err: Int32 = 0
        var len = Int32(MemoryLayout<Int32>.size)
        _ = withUnsafeMutablePointer(to: &err) { p in p.withMemoryRebound(to: CChar.self, capacity: 4) { getsockopt(s, SOL_SOCKET, SO_ERROR, $0, &len) } }
        if ready == 1 && wset.fd_count == 1 && err == 0 {
            nb = 0
            ioctlsocket(s, FIONBIO, &nb)
            var one: Int32 = 1
            _ = withUnsafePointer(to: &one) { p in p.withMemoryRebound(to: CChar.self, capacity: 4) { setsockopt(s, Int32(IPPROTO_TCP.rawValue), TCP_NODELAY, $0, 4) } }
            return s
        }
        lastError = ready == 0 ? "connect timed out" : "connect failed (\(err != 0 ? err : WSAGetLastError()))"
        closesocket(s)
        #else
        if s < 0 { lastError = "socket failed (\(errno))"; ai = a.pointee.ai_next; continue }
        // A non-blocking connect bounded by poll(): a blocking connect can ignore SO_SNDTIMEO and wait ~75 s.
        #if canImport(Darwin)
        // iOS does not route a plain socket to a Personal Hotspot client: pin it to the interface whose subnet holds the host.
        if a.pointee.ai_family == AF_INET, let index = interfaceIndex(for: a.pointee.ai_addr) {
            var idx = index
            setsockopt(s, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size))
        }
        #endif
        let flags = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
        var rc = connect(s, a.pointee.ai_addr, a.pointee.ai_addrlen)
        var err: Int32 = rc == 0 ? 0 : errno
        if rc != 0, err == EINPROGRESS {
            var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
            rc = poll(&pfd, 1, Int32(millis))
            if rc == 1 {
                var len = socklen_t(MemoryLayout<Int32>.size)
                err = 0
                getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &len)
            } else {
                err = rc == 0 ? ETIMEDOUT : errno
            }
        }
        if err == 0 {
            _ = fcntl(s, F_SETFL, flags & ~O_NONBLOCK)
            var one: Int32 = 1
            setsockopt(s, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(4))
            return s
        }
        lastError = err == ETIMEDOUT ? "connect timed out" : "connect failed (errno \(err): \(String(cString: strerror(err))))"
        close(s)
        #endif
        ai = a.pointee.ai_next
    }
    throw SocketError(lastError)
}

#if canImport(Darwin)
/// The index of the IPv4 interface on the same subnet as `target`, or nil.
private func interfaceIndex(for target: UnsafePointer<sockaddr>) -> UInt32? {
    let want = target.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let i = p {
        defer { p = i.pointee.ifa_next }
        guard let addr = i.pointee.ifa_addr, let mask = i.pointee.ifa_netmask, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
        let a = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        if m != 0, m != 0xFFFF_FFFF, a & m == want & m, a != want {
            let index = if_nametoindex(i.pointee.ifa_name)
            if index != 0 { return index }
        }
    }
    return nil
}
#endif

private struct SocketError: Error { let text: String; init(_ t: String) { text = t } }
