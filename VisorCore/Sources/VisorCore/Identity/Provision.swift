import Foundation

public class ProvisioningError: Error, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// The glasses already have an owner, and the backend receipt names a different account.
public final class WrongOwnerError: ProvisioningError {
    public init() { super.init("These glasses belong to another Meta account") }
}

/// An ownership receipt carried over service 36.
public struct Receipt: Equatable {
    public let signature: [UInt8]
    public let bodyJson: [UInt8]

    public init(signature: [UInt8], bodyJson: [UInt8]) {
        self.signature = signature
        self.bodyJson = bodyJson
    }

    public func encode() throws -> [UInt8] {
        try Wire.fieldBytes(1, signature) + Wire.fieldBytes(2, bodyJson)
    }

    public static func decode(_ data: [UInt8]) throws -> Receipt {
        let fields = try Wire.parse(data)
        return Receipt(signature: fields.bytes(1), bodyJson: fields.bytes(2))
    }

    public var info: KMap<KJson> {
        (try? KJson.parse(String(decoding: bodyJson, as: UTF8.self)))?.object ?? KMap()
    }
}

struct DeviceIdentity {
    let certDer: [UInt8]
    let serial: String
    let registration: [UInt8]
    let secondaryCert: [UInt8]

    static func decode(_ data: [UInt8]) throws -> DeviceIdentity {
        let fields = try Wire.parse(data)
        let serial = fields.bytes(2).map { $0 < 128 ? Unicode.Scalar($0) : Unicode.Scalar(0xfffd)! }
        return DeviceIdentity(certDer: fields.bytes(1), serial: String(String.UnicodeScalarView(serial)),
                              registration: fields.bytes(3), secondaryCert: fields.bytes(5))
    }
}

/// The hardware Graph backend. Its HTTP transport is shared with the network layer.
public struct PairingBackend {
    private let token: Token
    private let hardwareAppToken: String
    private let http: any HttpPost

    public init(token: Token, hardwareAppToken: String, http: any HttpPost) {
        self.token = token
        self.hardwareAppToken = hardwareAppToken
        self.http = http
    }

    public func pairRequest(certDer: [UInt8], serial: String, deviceNonce: [UInt8],
                            appPubkey: [UInt8], secondaryCert: [UInt8]) throws -> Receipt {
        let extra = KJson.object(KMap([
            ("device_nonce", .string(javaBase64Encode(deviceNonce))),
            ("app_pubkey", .string(javaBase64Encode(appPubkey))),
            ("secondary_cert", .string(javaBase64Encode(secondaryCert))),
        ]))
        return try post("pair_request", [
            ("device_cert", javaBase64Encode(certDer)), ("serial_number", serial),
            ("additional_data", pyJsonDumps(extra)),
        ], receiptKey: "pending_ownership_receipt")
    }

    public func pair(_ devicePending: Receipt) throws -> Receipt {
        try post("pair", [
            ("device_pending_ownership_receipt", String(decoding: devicePending.bodyJson, as: UTF8.self)),
            ("device_pending_ownership_receipt_signature", javaBase64Encode(devicePending.signature)),
        ], receiptKey: "final_ownership_receipt")
    }

    private func post(_ method: String, _ fields: [(String, String)], receiptKey: String) throws -> Receipt {
        guard !hardwareAppToken.isEmpty else {
            throw ProvisioningError("This build has no Meta app token. Set VISOR_META_HW_TOKEN.")
        }
        let common = [
            ("access_token", hardwareAppToken), ("user_access_token", token.value),
            ("user_token_universe", "ar"), ("pair_protocol_version", "4"),
        ]
        let form = provisioningGzip(Array(pyUrlencode(common + fields).utf8))
        let reply: HttpReply
        do {
            reply = try http.post(url: "https://graph.facebook-hardware.com/\(method)", headers: KMap([
                ("Content-Type", "application/x-www-form-urlencoded"), ("Content-Encoding", "gzip"),
            ]), body: form)
        } catch {
            throw ProvisioningError("\(method): Meta could not be reached: \(error.localizedDescription)")
        }
        return try parseReply(reply, method: method, receiptKey: receiptKey)
    }

    private func parseReply(_ reply: HttpReply, method: String, receiptKey: String) throws -> Receipt {
        let text = String(decoding: reply.body, as: UTF8.self)
        let httpError = ProvisioningError("\(method): HTTP \(reply.status) \(String(decoding: text.utf16.prefix(300), as: UTF16.self))")
        guard let payload = (try? KJson.parse(text))?.object else { throw httpError }
        try checkSession(payload)
        if let error = errorMessage(payload) { throw ProvisioningError("\(method): \(error)") }
        guard reply.status < 400 else { throw httpError }
        guard let value = payload[receiptKey] else {
            throw ProvisioningError("\(method): no \(receiptKey) in the response")
        }
        guard let signature = payload["receipt_signature"]?.content else {
            throw ProvisioningError("\(method): no receipt_signature in the response")
        }
        guard let bytes = provisioningMimeDecode(signature) else {
            throw ProvisioningError("\(method): invalid receipt_signature")
        }
        let body: String
        if case .string(let text) = value { body = text }
        else { body = pyJsonDumps(value) }
        return Receipt(signature: bytes, bodyJson: Array(body.utf8))
    }
}

private func provisioningMimeDecode(_ text: String) -> [UInt8]? {
    let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=".utf8)
    let filtered = Array(text.utf8.filter(alphabet.contains))
    guard let padding = filtered.firstIndex(of: 61) else { return javaBase64Decode(filtered) }
    // Java skips nonalphabet characters, even extra padding after the complete quantum.
    let end = padding + (padding % 4 == 2 ? 2 : 1)
    guard end <= filtered.count, filtered[end...].allSatisfy({ $0 == 61 }) else { return nil }
    return javaBase64Decode(Array(filtered[..<end]))
}

/// RFC 1952 with stored DEFLATE blocks. This keeps the Windows request independent of native zlib,
/// while the server sees the same URL-encoded form as with Java's compressed blocks.
func provisioningGzip(_ bytes: [UInt8]) -> [UInt8] {
    var result: [UInt8] = [31, 139, 8, 0, 0, 0, 0, 0, 0, 255]
    var offset = 0
    repeat {
        let count = min(bytes.count - offset, 65535)
        let end = offset + count
        let length = UInt16(count)
        result.append(end == bytes.count ? 1 : 0)
        for word in [length, ~length] {
            result.append(UInt8(truncatingIfNeeded: word))
            result.append(UInt8(word >> 8))
        }
        result.append(contentsOf: bytes[offset..<end])
        offset = end
    } while offset < bytes.count
    var crc: UInt32 = .max
    for byte in bytes {
        crc ^= UInt32(byte)
        for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xedb88320 : 0) }
    }
    for value in [~crc, UInt32(truncatingIfNeeded: bytes.count)] {
        for shift in stride(from: 0, to: 32, by: 8) {
            result.append(UInt8(truncatingIfNeeded: value >> shift))
        }
    }
    return result
}
