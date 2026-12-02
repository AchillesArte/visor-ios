#if os(Windows)
import Foundation
import WinSDK

/// Protects data for the current Windows user on this machine without a prompt.
public struct WindowsIdentitySealer: IdentitySealer {
    public init() {}

    public func seal(_ plain: [UInt8]) throws -> [UInt8] { try transform(plain, seal: true) }
    public func unseal(_ blob: [UInt8]) throws -> [UInt8] { try transform(blob, seal: false) }

    private func transform(_ bytes: [UInt8], seal: Bool) throws -> [UInt8] {
        guard let count = DWORD(exactly: bytes.count) else { throw CocoaError(.fileWriteOutOfSpace) }
        var input = bytes.isEmpty ? [UInt8(0)] : bytes
        return try input.withUnsafeMutableBufferPointer { storage in
            var source = DATA_BLOB(cbData: count, pbData: storage.baseAddress)
            var result = DATA_BLOB()
            let flags = DWORD(CRYPTPROTECT_UI_FORBIDDEN)
            let ok = seal
                ? CryptProtectData(&source, nil, nil, nil, nil, flags, &result)
                : CryptUnprotectData(&source, nil, nil, nil, nil, flags, &result)
            guard ok else {
                let code = GetLastError()
                throw CocoaError(seal ? .fileWriteUnknown : .fileReadCorruptFile, userInfo: ["win32": code])
            }
            defer { _ = LocalFree(result.pbData) }
            return Array(UnsafeBufferPointer(start: result.pbData, count: Int(result.cbData)))
        }
    }
}

extension WebLoginSource {
    public convenience init(windowsCacheFile: URL, http: any HttpPost = URLSessionHttpPost.shared,
                            credentials: MetaAppCredentials = .init()) {
        self.init(cacheFile: windowsCacheFile, sealer: WindowsIdentitySealer(), http: http, credentials: credentials)
    }
}
#endif
