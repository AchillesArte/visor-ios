import Foundation
import VisorCore

/// One JSONL file per connect under Documents/captures: every state change, service message and warning, every SDU
/// (wire), and every raw byte chunk before framing (raw). The raw records answer the first live question on iOS: does
/// the iAP2 (or L2CAP) stream carry the same bytes as Windows RFCOMM? There the glasses open with an unprompted
/// RequestEncryption, a DataX frame on channel 0x8001, service 5, type 1.
final class CaptureLog: RawByteTap, WireLog, @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle?
    let url: URL
    let t0 = Date()
    private var rawCount = 0
    var onLine: ((String) -> Void)?

    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("captures", isDirectory: true)
    }

    static func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    init(prefix: String) {
        let dir = Self.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("\(prefix)-\(Self.stamp()).jsonl")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
    }

    var ms: Int { Int(Date().timeIntervalSince(t0) * 1000) }

    func record(_ kind: String, _ fields: [String: Any]) {
        var obj = fields; obj["t"] = ms; obj["kind"] = kind
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        lock.lock(); handle?.write(data + Data("\n".utf8)); lock.unlock()
    }

    func say(_ text: String) {
        record("say", ["text": text])
        onLine?(String(format: "%6.2fs ", Double(ms) / 1000) + text)
    }

    // RawByteTap: every chunk, in full (chunks are at most 4 KB).
    func raw(outbound: Bool, bytes: [UInt8]) {
        let n: Int = lock.withLock { rawCount += 1; return rawCount }
        record("raw", ["dir": outbound ? "tx" : "rx", "n": bytes.count, "hex": Self.hex(bytes, max: 4096)])
        if n <= 3 { say("raw \(outbound ? "tx" : "rx") #\(n) \(bytes.count) B: \(Self.hex(bytes, max: 24))") }
    }

    // WireLog: every whole SDU.
    func trace(outbound: Bool, frame: [UInt8]) {
        record("sdu", ["dir": outbound ? "tx" : "rx", "n": frame.count, "hex": Self.hex(frame, max: 256)])
    }

    func close() { lock.lock(); try? handle?.close(); lock.unlock() }

    static func hex(_ b: [UInt8], max: Int) -> String {
        b.prefix(max).map { String(format: "%02X", $0) }.joined(separator: " ") + (b.count > max ? " …" : "")
    }
}
