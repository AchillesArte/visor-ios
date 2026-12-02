import Foundation

/// One negotiated publication. The platform adapter runs socket reads independently,
/// surfaces server failures on send, and interrupts pending I/O on abort.
public protocol MediaBroadcastConnection: AnyObject {
    func connect() async throws -> RTMPMediaEncoder
    func write(_ packet: Data) async throws
    func close() async
    func abort()
}

public enum MediaAVCOutput {
    case config([UInt8])
    case frame(pts: Int64, key: Bool, bytes: [UInt8])
}

public protocol MediaAVCEncoder: AnyObject {
    /// Return encoder events in presentation order, including each format change.
    func feed(pts: Int64, bytes: [UInt8]) async throws -> [MediaAVCOutput]
    func close() async
}

public actor MediaBroadcastDriver {
    public typealias Audio = (sampleRate: Int, channels: Int, asc: [UInt8])
    private let clock: () -> Int64
    private let sleep: (Int64) async throws -> Void
    private var core = MediaBroadcast()
    private var generation = 0
    private var worker: Task<Void,Never>?
    private var connection: MediaBroadcastConnection?
    private var waiting: CheckedContinuation<Void,Never>?

    public init(clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                sleep: @escaping (Int64) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(max(0,$0)) * 1_000_000) }) {
        self.clock = clock
        self.sleep = sleep
    }

    public var phase: MediaBroadcast.Phase { core.phase }
    public var since: Int64 { core.since }
    public var kbps: Int { core.kbps }
    public var problem: String { core.problem }

    /// A new publisher and transcoder are created per attempt. Each may hold its own platform resources.
    public func start(config: [UInt8], target: BroadcastVideoCodec, rate: Int, audio: @escaping () -> Audio?,
                      connect: @escaping () -> MediaBroadcastConnection,
                      transcode: (() throws -> MediaAVCEncoder)? = nil) {
        guard !core.airing else { return }
        generation &+= 1
        let id = generation
        core.start()
        worker = Task {
            await run(id, config: config, target: target, rate: rate, audio: audio, connect: connect, transcode: transcode)
        }
    }

    public func enqueue(_ item: MediaBroadcast.Item) {
        core.enqueue(item)
        wake()
    }

    public func stop() {
        generation &+= 1
        worker?.cancel()
        worker = nil
        wake()
        core.stop()
        if let old = connection {
            // Abort even when graceful close or an earlier write stalls.
            Task { [sleep] in
                try? await sleep(1000)
                old.abort()
            }
        }
        connection = nil
    }

    private func wake() {
        let old = waiting
        waiting = nil
        old?.resume()
    }

    private func run(_ id: Int, config: [UInt8], target: BroadcastVideoCodec, rate: Int,
                     audio: () -> Audio?, connect: () -> MediaBroadcastConnection,
                     transcode: (() throws -> MediaAVCEncoder)?) async {
        while generation == id {
            let publisher = connect()
            connection = publisher
            var converter: MediaAVCEncoder?
            do {
                let encoder = try await publisher.connect()
                guard generation == id else { throw CancellationError() }
                let headers = try core.connected(encoder, config: config, target: target, rate: rate,
                                                 audio: audio(), now: clock(), activate: false)
                for packet in headers {
                    guard generation == id else { throw CancellationError() }
                    try await publisher.write(packet)
                }
                guard generation == id else { throw CancellationError() }
                if target == .h264 && MediaVideoCodec.detect(config) != .avc {
                    guard let transcode else { throw RTMPSessionError("no H.264 encoder") }
                    converter = try transcode()
                }
                core.didConnect(now: clock())
                while generation == id {
                    guard let effects = core.next(now: clock()) else {
                        await withCheckedContinuation { waiting = $0 }
                        continue
                    }
                    for effect in effects {
                        switch effect {
                        case let .packet(packet): try await publisher.write(packet)
                        case let .encodeAVC(pts, bytes):
                            guard let converter else { throw RTMPSessionError("no H.264 encoder") }
                            for event in try await converter.feed(pts: pts, bytes: bytes) {
                                guard generation == id else { throw CancellationError() }
                                let packet: Data?
                                switch event {
                                case let .config(csd): packet = core.transcoderConfig(csd)
                                case let .frame(pts,key,bytes): packet = core.transcoded(pts: pts, key: key, bytes: bytes)
                                }
                                if let packet { try await publisher.write(packet) }
                            }
                        }
                    }
                }
            } catch {
                if generation == id { core.failed(String(describing: error), now: clock()) }
            }
            await converter?.close()
            await publisher.close()
            guard generation == id else { return }
            connection = nil
            guard let deadline = core.retryAt else { break }
            do {
                while clock() < deadline && generation == id {
                    try await sleep(max(0, deadline - clock()))
                }
            } catch { if generation == id { core.stop() }; break }
            guard generation == id, core.retry(now: clock()) else { return }
        }
        if generation == id { worker = nil }
    }
}
