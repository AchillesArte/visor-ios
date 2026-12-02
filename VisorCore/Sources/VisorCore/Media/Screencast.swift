import Foundation

public struct ScreencastFrame: Equatable {
    public let timestampMs: Int64
    public let flags: Int32
    public let data: [UInt8]
    public var key: Bool { flags & 1 != 0 }
    public var config: Bool { flags & 2 != 0 }
}

public struct ScreencastFrames {
    private var timestamp: Int64 = 0, flags: Int32 = 0, chunksLeft: Int32 = 0
    private var bytes = [UInt8]()
    public init() {}

    public mutating func receive(_ packet: [UInt8]) -> ScreencastFrame? {
        if packet.count == 32 {
            packet.withUnsafeBytes { b in
                timestamp = Int64(littleEndian: b.loadUnaligned(as: Int64.self))
                flags = Int32(littleEndian: b.loadUnaligned(fromByteOffset: 8, as: Int32.self))
                chunksLeft = Int32(littleEndian: b.loadUnaligned(fromByteOffset: 24, as: Int32.self))
            }
            bytes.removeAll(keepingCapacity: true)
            return nil
        }
        guard chunksLeft > 0 else { return nil }
        bytes += packet
        chunksLeft -= 1
        return chunksLeft == 0 ? ScreencastFrame(timestampMs: timestamp,flags: flags,data: bytes) : nil
    }
}

/// Caller serialises events and delivers cancellation-safe timers on the same executor.
/// All Wi-Fi, configuration and connection operations are effects so the lifecycle can run offline.
public struct Screencast {
    public static let manager = 23464, framesService = 23463
    public static let flag = "hn_demos.enable_hn_screencast"
    public static let configuration = [100_000,1_000_000,1,1,5].flatMap { value -> [UInt8] in
        withUnsafeBytes(of: Int32(value).littleEndian) { Array($0) }
    }
    public enum Fault: Equatable { case notConnected, notRead, noFlag, flagNotSent(String), needsRestart, noWifi(String), noAnswer, asleep, glassesTimeout, unknown }
    public enum Phase: Equatable { case idle, starting, live, failed(Fault) }
    private enum Step { case idle, config, flagWrite, wifi, opening, configuring, frames, closing }
    public enum Effect: Equatable {
        case readConfig, writeFlag, acquireWifi, releaseWifi
        case send(service: Int, type: Int, payload: [UInt8]), wait(milliseconds: Int), cancelWait
    }
    public private(set) var phase = Phase.idle
    private var step = Step.idle
    public init() {}

    public mutating func start(connected: Bool, needsConfigRead: Bool, flagExists: Bool, flagEnabled: Bool) -> [Effect] {
        guard step == .idle else { return [] }
        phase = .starting
        guard connected else { return fail(.notConnected) }
        step = .config
        return needsConfigRead ? [.readConfig] : configRead(success: true, exists: flagExists, enabled: flagEnabled)
    }
    public mutating func configRead(success: Bool, exists: Bool, enabled: Bool) -> [Effect] {
        guard step == .config else { return [] }
        guard success else { return fail(.notRead) }
        guard exists else { return fail(.noFlag) }
        if !enabled { step = .flagWrite; return [.writeFlag] }
        step = .wifi
        return [.acquireWifi]
    }
    public mutating func flagWritten(error: String?) -> [Effect] {
        guard step == .flagWrite else { return [] }
        return fail(error.map(Fault.flagNotSent) ?? .needsRestart)
    }
    public mutating func wifiReady(error: String?) -> [Effect] {
        guard step == .wifi else { return [] }
        if let error { return fail(.noWifi(error)) }
        step = .opening
        return [.send(service: Self.manager,type: 129,payload: [0]),.wait(milliseconds: 3_000)]
    }
    public mutating func managerData(_ payload: [UInt8]) -> [Effect] {
        guard let fields = try? Wire.parse(payload) else { return [] }
        return answer(success: fields.varint(1) != 0, reason: Int(Int32(truncatingIfNeeded: fields.varint(2))))
    }
    public mutating func managerError(serviceId: Int, status: Int) -> [Effect] {
        guard serviceId == Self.manager && status == 0xc001 else { return [] }
        return answer(success: false,reason: -1)
    }
    private mutating func answer(success: Bool, reason: Int) -> [Effect] {
        guard step == .opening || step == .configuring else { return [] }
        if !success {
            let fault: Fault
            switch reason { case -1: fault = .needsRestart; case 2: fault = .asleep; case 3: fault = .glassesTimeout; default: fault = .unknown }
            return [.cancelWait] + fail(fault) + [.releaseWifi]
        }
        if step == .opening { return [.cancelWait] + configure() }
        step = .frames
        phase = .live
        return [.cancelWait,.send(service: Self.framesService,type: 129,payload: [0])]
    }
    public mutating func timeout() -> [Effect] {
        switch step {
        case .opening: return configure()
        case .configuring: return fail(.noAnswer) + [.releaseWifi]
        case .closing: step = .idle; return [.releaseWifi]
        default: return []
        }
    }
    private mutating func configure() -> [Effect] {
        step = .configuring
        return [.send(service: Self.manager,type: 1,payload: Self.configuration),.wait(milliseconds: 15_000)]
    }
    public mutating func wifiLost() -> [Effect] {
        guard step == .frames else { return [] }
        return fail(.noAnswer) + [.releaseWifi]
    }
    public mutating func stop() -> [Effect] {
        phase = .idle
        switch step {
        case .frames:
            step = .closing
            return [.send(service: Self.manager,type: 129,payload: [3]),.wait(milliseconds: 300)]
        case .closing: return []
        case .opening,.configuring:
            step = .idle
            return [.cancelWait,.releaseWifi]
        case .wifi:
            step = .idle
            return [.releaseWifi]
        default:
            step = .idle
            return []
        }
    }
    private mutating func fail(_ fault: Fault) -> [Effect] {
        phase = .failed(fault)
        step = .idle
        return []
    }
}
