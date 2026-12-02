import Foundation
#if os(Windows)
import WinSDK
#endif

/// Seals the store's bytes at rest. The Android build uses the Keystore; Windows will use DPAPI.
public protocol IdentitySealer {
    func seal(_ plain: [UInt8]) throws -> [UInt8]
    func unseal(_ blob: [UInt8]) throws -> [UInt8]
}

/// Ported from core/identity IdentityStore.kt (the IdentityStore protocol is in Connection/Diagnosis.swift): where bundles live. One sealed file holds the JSON array of every bundle;
/// `current` beside it names the pair last chosen and is not sealed.
public final class FileIdentityStore: IdentityStore {
    public static let DIRECTORY = "identity"
    static let STORE_FILE = "identities.sealed"
    static let CURRENT_FILE = "current"

    private let directory: URL
    private let sealer: IdentitySealer
    private let lock = NSRecursiveLock()

    public init(directory: URL, sealer: IdentitySealer) {
        self.directory = directory.standardizedFileURL
        self.sealer = sealer
    }

    private var path: URL { directory.appendingPathComponent(Self.STORE_FILE) }
    private var currentPath: URL { directory.appendingPathComponent(Self.CURRENT_FILE) }

    public func all() throws -> [IdentityBundle] {
        lock.lock(); defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        let blob = [UInt8](try Data(contentsOf: path))
        return try bundlesFromJson(String(decoding: try sealer.unseal(blob), as: UTF8.self))
    }

    /// The bundle for [serial].
    public func load(_ serial: String) throws -> IdentityBundle? { try all().first { $0.serial == serial } }

    /// The pair last chosen, else the newest set up (the first of the newest when several share a time, as Kotlin's
    /// maxByOrNull keeps the first maximum; times compare as Kotlin compares strings).
    public func chosen() throws -> IdentityBundle? {
        let bundles = try all()
        let current = currentSerial()
        if let c = bundles.first(where: { $0.serial == current }) { return c }
        var best: IdentityBundle? = nil
        for b in bundles where best == nil || kotlinCompare(b.createdAt, best!.createdAt) > 0 { best = b }
        return best
    }

    /// The serial last chosen, kept beside the store and unsealed: it is no secret, and reading it needs no key.
    public func currentSerial() -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: currentPath.path, isDirectory: &isDirectory), !isDirectory.boolValue,
              let data = try? Data(contentsOf: currentPath) else { return nil }
        let text = kotlinTrim(String(decoding: data, as: UTF8.self))
        return text.isEmpty ? nil : text
    }

    public func choose(_ serial: String) throws {
        lock.lock(); defer { lock.unlock() }
        if serial == currentSerial() { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(serial.utf8).write(to: currentPath)
    }

    /// The one owner key this account uses, or nil before the first setup.
    public func ownerKeyPem() throws -> [UInt8]? { try all().first?.privateKeyPem }

    /// Add or replace by serial, then reseal the whole file.
    public func save(_ bundle: IdentityBundle) throws {
        lock.lock(); defer { lock.unlock() }
        try write(try all().filter { $0.serial != bundle.serial } + [bundle])
    }

    /// Change the bundle for [serial] in place; false when it is gone or unchanged.
    @discardableResult
    public func update(_ serial: String, _ change: (IdentityBundle) -> IdentityBundle) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        let bundles = try all()
        guard let old = bundles.first(where: { $0.serial == serial }) else { return false }
        let new = change(old)
        if new == old { return false }
        try write(bundles.map { $0.serial == serial ? new : $0 })
        return true
    }

    /// Forget the glasses with [serial]: their bundle goes, the others stay.
    public func remove(_ serial: String) throws {
        lock.lock(); defer { lock.unlock() }
        try write(try all().filter { $0.serial != serial })
        if currentSerial() == serial { try? FileManager.default.removeItem(at: currentPath) }
    }

    private func write(_ bundles: [IdentityBundle]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blob = try sealer.seal(Array(bundlesToJson(bundles).utf8))
        // Write to a temporary file, then move it over the store.
        let temporary = directory.appendingPathComponent(Self.STORE_FILE + ".new")
        try Data(blob).write(to: temporary)
        try replaceFile(from: temporary, to: path)
    }
}

/// Kotlin's String.compareTo: by UTF-16 unit.
func kotlinCompare(_ a: String, _ b: String) -> Int {
    let x = Array(a.utf16), y = Array(b.utf16)
    for i in 0..<min(x.count, y.count) where x[i] != y[i] { return Int(x[i]) - Int(y[i]) }
    return x.count - y.count
}

/// Kotlin Char.isWhitespace for a scalar: Java's isWhitespace or isSpaceChar.
func kotlinIsWhitespace(_ u: Unicode.Scalar) -> Bool {
    switch u.value {
    case 0x09...0x0D, 0x1C...0x20: return true
    case 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: return true
    default: return false
    }
}

/// rename(2): moves [from] over [to], replacing it in one step. Foundation's replaceItemAt is not implemented on Windows.
func replaceFile(from: URL, to: URL) throws {
    #if os(Windows)
    func native(_ u: URL) -> [UInt16] { Array(u.withUnsafeFileSystemRepresentation { String(cString: $0!) }.utf16) + [0] }
    let src = native(from), dst = native(to)
    let flags = DWORD(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)
    guard MoveFileExW(src, dst, flags) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: to.path, "win32": GetLastError()])
    }
    #else
    guard rename(from.path, to.path) == 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: to.path]) }
    #endif
}
