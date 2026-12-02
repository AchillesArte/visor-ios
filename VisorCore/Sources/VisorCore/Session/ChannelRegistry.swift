import Foundation

/// Which DataX channel is talking to which service, right now. Ported from core/session/ChannelRegistry.kt.
public final class ChannelRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var local: [Int: Int] = [:]
    private var peer: [Int: Int] = [:]
    // Not 1: 0x8001 is the link setup channel.
    private var nextChannel = 0x0002

    public init() {}

    /// Allocate the next channel id for a channel this side opens, with the originator bit.
    /// Kotlin `Int` arithmetic: the counter wraps at 2^31 like the JVM's.
    public func nextLocalChannel() -> Int {
        lock.lock(); defer { lock.unlock() }
        let channel = nextChannel
        nextChannel = Int(Int32(truncatingIfNeeded: nextChannel &+ 1))
        return DataXConnection.originatorBit | channel
    }

    /// Record the service of a channel this side opened.
    public func bindLocal(_ channelId: Int, _ serviceId: Int) {
        lock.lock(); defer { lock.unlock() }
        local[key(channelId)] = serviceId
    }

    /// The service of [channelId], a channel this side opened, or 0 when it is not open.
    public func localService(_ channelId: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        return local[key(channelId)] ?? 0
    }

    /// Record the service named on an inbound frame, whichever side opened the channel.
    public func bindInbound(_ channelId: Int, _ serviceId: Int) {
        lock.lock(); defer { lock.unlock() }
        if DataXConnection.hasOriginatorBit(channelId) { peer[key(channelId)] = serviceId } else { local[key(channelId)] = serviceId }
    }

    /// The service on [channelId], or 0 when nothing has named one.
    public func serviceForInbound(_ channelId: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        return (DataXConnection.hasOriginatorBit(channelId) ? peer : local)[key(channelId)] ?? 0
    }

    /// Forget [channelId], and return the service it had, or 0.
    public func closeInbound(_ channelId: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        if DataXConnection.hasOriginatorBit(channelId) { return peer.removeValue(forKey: key(channelId)) ?? 0 }
        return local.removeValue(forKey: key(channelId)) ?? 0
    }

    private func key(_ channelId: Int) -> Int { channelId & (DataXConnection.originatorBit - 1) }
}
