import Foundation

// core/connection/Nexus.kt (the request half; NexusReply.swift holds the replies).

/// svc78, nexus: the Display's connectivity service. A request is one message on a channel of its own, its DataX type
/// naming the request; the answer comes back on that channel, a typed message or a bare status (0 is OK).
public final class Nexus: @unchecked Sendable {
    private let connection: GlassesConnection
    // One request at a time: an answer is matched to the request by service.
    private let lock: LoopMutex

    public init(_ connection: GlassesConnection) {
        self.connection = connection
        lock = LoopMutex(connection.loop)
    }

    /// Sends [type] with [payload]; the answer, or nil when none came within [millis] or nothing is connected.
    public func request(_ type: Int, _ payload: [UInt8] = [], millis: Int64 = NexusIds.ANSWER_MS,
                        _ done: @escaping (NexusReply?) -> Void) {
        connection.onLoopNow { [self] in
            lock.withLock { [self] unlock in
                guard connection.state.link == .ready else { unlock(); return done(nil) }
                var sent = -1
                var finished = false
                var timer: LoopTimer?
                var watchers: [LoopCollector<(serviceId: Int, messageType: Int, payload: [UInt8])>] = []
                var errorWatch: LoopCollector<(serviceId: Int, channelId: Int, errorId: Int)>?
                func finish(_ reply: NexusReply?) {
                    if finished { return }
                    finished = true
                    timer?.cancel()
                    watchers.forEach { $0.cancel() }
                    errorWatch?.cancel()
                    unlock()
                    done(reply)
                }
                watchers.append(LoopCollector(connection.loop, connection.serviceData) { d in
                    if d.serviceId == NexusIds.SERVICE { finish(.message(type: d.messageType, payload: d.payload)) }
                })
                // A status on a channel closed with it names no service.
                errorWatch = LoopCollector(connection.loop, connection.errors) { e in
                    let channel = sent
                    if e.serviceId == NexusIds.SERVICE || (channel >= 0 && (e.channelId | DataXConnection.originatorBit) == channel) {
                        finish(.status(Int32(truncatingIfNeeded: e.errorId)))
                    }
                }
                connection.submit { mux in
                    let channel = mux.openChannel(NexusIds.SERVICE)
                    sent = channel
                    try await mux.send(channel, payload, messageType: type, serviceId: NexusIds.SERVICE)
                }
                timer = connection.loop.after(millis) { finish(nil) }
            }
        }
    }

    public func request(_ type: Int, _ payload: [UInt8] = [], millis: Int64 = NexusIds.ANSWER_MS) async -> NexusReply? {
        await withCheckedContinuation { c in request(type, payload, millis: millis) { c.resume(returning: $0) } }
    }
}
