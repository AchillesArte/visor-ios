/// Ported from core/identity token/Token.kt: the parts that need no network.

/// [unreachable]: Meta was not reached at all, so the login itself may well be fine.
public class TokenError: Error, CustomStringConvertible {
    public let message: String
    public let unreachable: Bool
    public init(_ message: String, unreachable: Bool = false) { self.message = message; self.unreachable = unreachable }
    public var description: String { message }
}

/// Meta answered OAuthException 190 to the token: the session behind it has ended.
public final class SessionEnded: TokenError {
    public init() { super.init("Meta ended the login session; log in again if this repeats") }
}

public struct Token: CustomStringConvertible {
    let instance = TokenInstance()
    public let value: String
    public init(_ value: String) { self.value = value }
    /// Never the value. This ends up in logs.
    public var description: String { "Token(hidden)" }
}

final class TokenInstance {}

/// Throws [SessionEnded] when a Meta answer carries error 190.
public func checkSession(_ json: KMap<KJson>) throws {
    guard case .object(let error)? = json["error"], let code = error["code"], code.isPrimitive,
          let content = code.contentOrNull, let value = kotlinxLong(content), value == 190 else { return }
    throw SessionEnded()
}

/// Runs [block] with the token. When Meta ended its session, forgets the token and runs [block] once more with a
/// fresh one.
public func withToken<T>(get: () throws -> Token, forget: (Token) -> Void, _ block: (Token) throws -> T) throws -> T {
    let token = try get()
    do {
        return try block(token)
    } catch is SessionEnded {
        forget(token)
        return try block(try get())
    }
}

/// Meta's `error` as text: its message, else the raw value; nil when there is none.
public func errorMessage(_ json: KMap<KJson>) -> String? {
    guard let e = json["error"] else { return nil }
    switch e {
    case .object(let o):
        if let m = o["message"], m.isPrimitive { return m.content }
        return kotlinxToString(e)
    case .array: return kotlinxToString(e)
    default: return e.content
    }
}

/// The keys, sorted as Kotlin sorts strings (by UTF-16 unit), as `['a', 'b']`.
public func sortedKeys(_ json: KMap<KJson>) -> String {
    let keys = json.keys.sorted { Array($0.utf16).lexicographicallyPrecedes(Array($1.utf16)) }
    return "[" + keys.map { "'\($0)'" }.joined(separator: ", ") + "]"
}

/// `JsonElement.toString()`: compact, strings quoted as kotlinx prints them, literals as written.
public func kotlinxToString(_ e: KJson) -> String {
    switch e {
    case .null: return "null"
    case .literal(let s): return s
    case .string(let s): return kotlinxQuoted(s)
    case .array(let a): return "[" + a.map(kotlinxToString).joined(separator: ",") + "]"
    case .object(let o): return "{" + o.keys.map { kotlinxQuoted($0) + ":" + kotlinxToString(o[$0]!) }.joined(separator: ",") + "}"
    }
}
