import Foundation

/// Opt-in wire diagnostics. The file can contain raw device traffic.
public final class FileWireLog: WireLog {
    private let log: RotatingDebugLog
    private let clock: () -> Int64

    public convenience init(file: URL? = nil) throws {
        try self.init(file: file ?? RotatingDebugLog.visorFile("wire.log"), limit: 64 << 20,
                      clock: RotatingDebugLog.unixMillis)
    }

    init(file: URL, limit: Int, clock: @escaping () -> Int64) throws {
        log = try RotatingDebugLog(file: file, limit: limit)
        self.clock = clock
    }

    public func trace(outbound: Bool, frame: [UInt8]) {
        let now = clock()
        let millis = String(now % 1000)
        let leading = String(repeating: "0", count: max(0, 3 - millis.count))
        let direction = outbound ? "tx" : "rx"
        let line = "\(direction) \(now / 1000).\(leading)\(millis) \(frame.count) \(Thrift.hex(frame))\n"
        log.write(line, estimatedSize: frame.count * 2 + 30, now: now)
    }

    public func close() { log.close() }
}

/// Opt-in DataX diagnostics in the format used by Kotlin's FileTrace.
public final class FileTrace {
    private let log: RotatingDebugLog
    private let clock: () -> Date

    public convenience init(file: URL? = nil) throws {
        try self.init(file: file ?? RotatingDebugLog.visorFile("datax.log"), limit: 32 << 20, clock: Date.init)
    }

    init(file: URL, limit: Int, clock: @escaping () -> Date) throws {
        log = try RotatingDebugLog(file: file, limit: limit)
        self.clock = clock
    }

    public func callAsFunction(_ line: String) {
        let now = clock()
        let timestamp = Self.localTime(Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: now))
        log.write("\(timestamp) \(line)\n", estimatedSize: line.utf16.count + 20,
                  now: Int64(now.timeIntervalSince1970 * 1000))
    }

    public func close() { log.close() }

    static func localTime(_ parts: DateComponents) -> String {
        let minute = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        let second = parts.second ?? 0
        let nanos = parts.nanosecond ?? 0
        if second == 0 && nanos == 0 { return minute }
        let time = minute + String(format: ":%02d", second)
        if nanos == 0 { return time }
        if nanos.isMultiple(of: 1_000_000) { return time + String(format: ".%03d", nanos / 1_000_000) }
        if nanos.isMultiple(of: 1000) { return time + String(format: ".%06d", nanos / 1000) }
        return time + String(format: ".%09d", nanos)
    }
}

private final class RotatingDebugLog {
    private static let bufferSize = 1 << 16
    private let lock = NSLock()
    private let handle: FileHandle
    private let limit: Int
    private var written = 0
    private var flushedAt: Int64 = 0
    private var buffer = Data()
    private var closed = false

    static func visorFile(_ name: String) throws -> URL {
        #if os(Windows)
        guard let appData = ProcessInfo.processInfo.environment["LOCALAPPDATA"] else {
            throw CocoaError(.fileNoSuchFile)
        }
        let directory = URL(fileURLWithPath: appData, isDirectory: true)
        #else
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true)
        #endif
        return directory.appendingPathComponent("Visor", isDirectory: true).appendingPathComponent(name)
    }

    static func unixMillis() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    init(file: URL, limit: Int) throws {
        self.limit = limit
        let manager = FileManager.default
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: file.path), !manager.createFile(atPath: file.path, contents: nil) {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: file)
        let size = try handle.seekToEnd()
        if size < UInt64(limit) { written = Int(size) }
        else { try clear() }
    }

    deinit { close() }

    func write(_ line: String, estimatedSize: Int, now: Int64) {
        lock.withLock {
            guard !closed else { return }
            do {
                buffer.append(contentsOf: line.utf8)
                written += estimatedSize
                if written > limit {
                    try flush()
                    try clear()
                    written = 0
                }
                if buffer.count >= Self.bufferSize || now - flushedAt >= 250 { try flush() }
                if now - flushedAt >= 250 { flushedAt = now }
            } catch {
                // Kotlin's PrintWriter leaves trace I/O errors outside the transport.
                buffer.removeAll()
            }
        }
    }

    func close() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            try? flush()
            try? handle.close()
        }
    }

    private func clear() throws {
        try handle.truncate(atOffset: 0)
        try handle.seek(toOffset: 0)
    }

    private func flush() throws {
        guard !buffer.isEmpty else { return }
        try handle.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }
}
