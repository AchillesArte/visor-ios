import Foundation

/// The protocol monitor's capture model. Ported from core/session/ProtocolCapture.kt.

public enum TrafficDirection: String, Equatable { case rx = "RX", tx = "TX" }

/// A decoded DataX message. The payload is only borrowed for the duration of the observer call.
public struct DataXObservation: Equatable {
    public let direction: TrafficDirection
    public let serviceId: Int
    public let messageType: Int
    public let channelId: Int
    public let payload: [UInt8]
    public init(direction: TrafficDirection, serviceId: Int, messageType: Int, channelId: Int, payload: [UInt8]) {
        self.direction = direction; self.serviceId = serviceId; self.messageType = messageType
        self.channelId = channelId; self.payload = payload
    }
}

/// Tracks opening tags before the session's message consumer updates its own channel registry.
public final class DataXServiceTracker {
    private var services: [Int: Int] = [:]
    public init() {}

    public func resolve(_ info: MessageInfo, registeredService: Int = 0) -> Int {
        if info.serviceId != 0 { services[info.channelId] = info.serviceId }
        let service = info.serviceId != 0 ? info.serviceId : (services[info.channelId] ?? registeredService)
        if info.flags.isClosed { services.removeValue(forKey: info.channelId) }
        return service
    }
}

/// A bounded, in-memory record. Only a short connection-monitor counter can retain payload bytes.
public struct ProtocolRecord: Equatable {
    public var direction: TrafficDirection
    public var serviceId: Int
    public var messageType: Int
    public var channelId: Int
    public var timeMillis: Int64
    public var payloadLength: Int
    public var preview: [UInt8]
    public var id: Int64 = 0
    public init(direction: TrafficDirection, serviceId: Int, messageType: Int, channelId: Int, timeMillis: Int64,
                payloadLength: Int, preview: [UInt8], id: Int64 = 0) {
        self.direction = direction; self.serviceId = serviceId; self.messageType = messageType; self.channelId = channelId
        self.timeMillis = timeMillis; self.payloadLength = payloadLength; self.preview = preview; self.id = id
    }
}

public struct ProtocolSnapshot: Equatable {
    public let events: [ProtocolRecord]
    public let counts: [Int: Int]
}

/// Pure capture model. The UI owns the nonblocking queue and the manual monitoring state.
public final class ProtocolCapture: @unchecked Sendable {
    public static let previewLimit = 128

    private let maxEvents: Int
    private let maxServices: Int
    private let lock = NSLock()
    private var events: [ProtocolRecord] = []
    private var counts: [Int: Int] = [:]
    private var nextId: Int64 = 0

    public init(maxEvents: Int = 500, maxServices: Int = 256) throws {
        guard maxEvents > 0 && maxServices > 0 else { throw ProtocolError.invalidArgument("Failed requirement.") }
        self.maxEvents = maxEvents
        self.maxServices = maxServices
    }

    @discardableResult
    public func record(_ record: ProtocolRecord) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard valid(record) else { return false }
        if events.count == maxEvents { events.removeFirst() }
        nextId += 1
        var copy = record
        copy.id = nextId
        events.append(copy)
        if counts[record.serviceId] != nil || counts.count < maxServices {
            counts[record.serviceId, default: 0] += 1
        }
        return true
    }

    public func snapshot() -> ProtocolSnapshot {
        lock.lock(); defer { lock.unlock() }
        return ProtocolSnapshot(events: events, counts: counts)
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        events.removeAll()
        counts.removeAll()
    }

    private func valid(_ r: ProtocolRecord) -> Bool {
        [r.serviceId, r.messageType, r.channelId].allSatisfy { (0...0xFFFF).contains($0) } &&
            r.payloadLength >= 0 && r.preview.count <= min(Self.previewLimit, r.payloadLength)
    }

    // svc28 can also carry assistant text. Keep every service except the small svc4 check metadata-only.
    private static func previewable(_ o: DataXObservation) -> Bool {
        o.serviceId == 4 && o.messageType == 0 && o.payload.count <= 16
    }

    public static func prepare(_ o: DataXObservation,
                               timeMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> ProtocolRecord {
        ProtocolRecord(direction: o.direction, serviceId: o.serviceId, messageType: o.messageType, channelId: o.channelId,
                       timeMillis: timeMillis, payloadLength: o.payload.count,
                       preview: previewable(o) ? o.payload : [])
    }
}
