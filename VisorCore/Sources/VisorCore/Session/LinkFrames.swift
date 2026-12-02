import Foundation

/// One link's frames, still sealed, read on a task of their own: the session's mux reads this link or another and
/// opens each frame itself, so the session's one cipher sees them in order. A link nobody reads gets drained.
/// Ported from core/session/LinkFrames.kt.
public final class LinkFrames: FrameSource, @unchecked Sendable {
    private let link: SecureLink
    private let failed: (Error) -> Void
    private let frames = AsyncChannel<[UInt8]>()
    private let lock = NSLock()
    private var _dropping = false
    private var _dropped = 0

    public init(link: SecureLink, failed: @escaping (Error) -> Void = { _ in }) {
        self.link = link
        self.failed = failed
    }

    /// While true, frames are read and dropped: the glasses send this link nothing the session needs.
    public var dropping: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _dropping }
        set { lock.lock(); _dropping = newValue; lock.unlock() }
    }

    /// Frames dropped so far.
    public var dropped: Int { lock.lock(); defer { lock.unlock() }; return _dropped }

    @discardableResult
    public func start() -> Task<Void, Never> {
        Task { [self] in
            do {
                while true {
                    try Task.checkCancellation()
                    let frame = try await link.nextSdu()
                    lock.lock()
                    if _dropping { _dropped += 1; lock.unlock() } else { lock.unlock(); frames.send(frame) }
                }
            } catch is CancellationError {
                frames.close()
            } catch {
                frames.close(error)
                failed(error)
            }
        }
    }

    public func receive() async throws -> [UInt8] { try await frames.receive() }

    /// Drop what is queued and what comes from now on.
    public func drain() {
        dropping = true
        while frames.tryReceive() != nil { lock.lock(); _dropped += 1; lock.unlock() }
    }
}

/// Which direction of the svc36 trust exchange succeeded.
public struct TrustResult: Equatable {
    public let txOk: Bool
    public let rxOk: Bool
    /// The status the glasses answered our credential with, when it was not SUCCESS. Nil when they said nothing.
    public let refusal: Int?
    public init(txOk: Bool, rxOk: Bool, refusal: Int? = nil) { self.txOk = txOk; self.rxOk = rxOk; self.refusal = refusal }
    public var complete: Bool { txOk && rxOk }
}

/// The svc36 exchange the session runs between the handshake and EndLinkSetup.
public protocol TrustExchange: AnyObject {
    func run(_ connection: DataXConnection, _ binding: HandshakeBinding) async throws -> TrustResult
}
