import Foundation

/// The Bloks runtime that Meta's login screens run on (core/identity/bloks).
public enum Bloks {
    /// BloksException.
    public struct Failure: Error, Equatable, CustomStringConvertible {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var description: String { message }
    }

    /// A value in a payload or a script: Kotlin's `Any?` there (String, Script, Boolean, Int, Long, Double, List,
    /// Map<String, Any?>, Node, or null).
    public indirect enum Value {
        case null
        case string(String)
        case script(Script)
        case bool(Bool)
        case int(Int32)
        case long(Int64)
        case double(Double)
        case list([Value])
        case map(KMap<Value>)
        case node(Node)
    }

    /// A Bloks script: `(e24 (e1w "a" 1))`, where each head is a function id in base 36.
    public indirect enum Expr {
        /// A call to function `fn`, or to the payload's own script `local` (fn -1) when the head is `#id`.
        case call(fn: Int, args: [Expr], local: String?)
        /// A string, an Int, a Long, a Double, a Boolean or null.
        case lit(Value)
    }

    /// A script attribute or table entry, parsed on first use (Kotlin's `by lazy`: a failed parse is retried).
    public final class Script {
        public let source: String
        private var parsed: Expr?
        private let lock = NSLock()

        public init(_ source: String) { self.source = source }

        public func expr() throws -> Expr {
            lock.lock(); defer { lock.unlock() }
            if let e = parsed { return e }
            let e = try Lispy.parse(source)
            parsed = e
            return e
        }
    }

    public enum Lispy {
        /// A string attribute holds a script when it starts with a tab and an opening parenthesis.
        public static func isScript(_ text: String) -> Bool {
            let u = text.utf16
            return u.count >= 2 && u.first == 0x09 && u[u.index(after: u.startIndex)] == 0x28
        }

        public static func parse(_ source: String) throws -> Expr {
            var r = Reader(Array(source.utf16))
            r.skipSpace()
            let expr = try r.read()
            r.skipSpace()
            guard r.at >= r.text.count else { throw Failure("trailing text at \(r.at)") }
            return expr
        }

        /// Over UTF-16 units, as the Kotlin indexes its String.
        struct Reader {
            let text: [UInt16]
            var at = 0
            init(_ text: [UInt16]) { self.text = text }

            static func isSpace(_ c: UInt16) -> Bool {
                c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x2C || c == 0x0C || c == 0xFEFF
            }

            mutating func skipSpace() { while at < text.count, Self.isSpace(text[at]) { at += 1 } }

            mutating func read() throws -> Expr {
                skipSpace()
                guard at < text.count else { throw Failure("unexpected end") }
                switch text[at] {
                case 0x28: return try readCall()
                case 0x22, 0x27: return .lit(.string(try readString(text[at])))
                default: return .lit(Lispy.atom(try readAtom()))
                }
            }

            mutating func readCall() throws -> Expr {
                at += 1
                skipSpace()
                let head = try readAtom()
                var args: [Expr] = []
                while true {
                    skipSpace()
                    guard at < text.count else { throw Failure("unclosed call to \(head)") }
                    if text[at] == 0x29 {
                        at += 1
                        if head.utf16.first == 0x23 { return .call(fn: -1, args: args, local: String(head.dropFirst())) }
                        if head == "null" || head.utf16.contains(0x2E) { return .call(fn: try Functions.id(head), args: args, local: nil) }
                        guard let fn = kotlinToInt(head, radix: 36) else { throw Failure("bad function id \(head)") }
                        return .call(fn: Int(fn), args: args, local: nil)
                    }
                    args.append(try read())
                }
            }

            mutating func readAtom() throws -> String {
                let start = at
                while at < text.count, !Self.isSpace(text[at]), text[at] != 0x28, text[at] != 0x29 { at += 1 }
                guard at > start else { throw Failure("empty atom at \(start)") }
                return String(decoding: text[start..<at], as: UTF16.self)
            }

            mutating func readString(_ quote: UInt16) throws -> String {
                var out: [UInt16] = []
                at += 1
                while true {
                    guard at < text.count else { throw Failure("unclosed string") }
                    let c = text[at]
                    at += 1
                    if c == quote { return String(decoding: out, as: UTF16.self) }
                    guard c == 0x5C else { out.append(c); continue }
                    guard at < text.count else { throw Failure("unclosed escape") }   // Kotlin: index out of bounds
                    let e = text[at]
                    at += 1
                    switch e {
                    case 0x6E: out.append(0x0A)
                    case 0x74: out.append(0x09)
                    case 0x72: out.append(0x0D)
                    case 0x62: out.append(0x08)
                    case 0x66: out.append(0x0C)
                    case 0x75:
                        // `substring(at, at + 4).toInt(16).toChar()`: Kotlin's toInt takes a sign and any digit
                        // Character.digit takes, and toChar keeps the low 16 bits.
                        guard at + 4 <= text.count,
                              let v = kotlinToInt(String(decoding: text[at..<at + 4], as: UTF16.self), radix: 16)
                        else { throw Failure("bad \\u escape") }
                        out.append(UInt16(truncatingIfNeeded: v))
                        at += 4
                    default: out.append(e)
                    }
                }
            }
        }

        static func atom(_ word: String) -> Value {
            if word == "null" { return .null }
            if word == "true" { return .bool(true) }
            if word == "false" { return .bool(false) }
            if word.utf16.contains(where: { $0 == 0x2E || $0 == 0x65 || $0 == 0x45 }) {
                return kotlinToDouble(word).map(Value.double) ?? .string(word)
            }
            guard let n = kotlinParseInteger(word) else { return .string(word) }
            if let i = Int32(exactly: n) { return .int(i) }
            return .long(n)
        }
    }

    /// Function ids and names of the Meta AI 294 runtime (functions.txt, "id name" per line).
    public enum Functions {
        static let table: (byId: [Int: String], byName: [String: Int]) = {
            guard let url = Bundle.module.url(forResource: "functions", withExtension: "txt"),
                  let text = try? String(contentsOf: url, encoding: .utf8) else { return ([:], [:]) }
            var byId: [Int: String] = [:]
            var byName: [String: Int] = [:]
            var order: [Int] = []
            for line in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" })
            where !line.allSatisfy(\.isWhitespace) {
                let s = String(line)
                let parts = s.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                guard let id = Int(parts[0]) else { continue }
                if byId[id] == nil { order.append(id) }
                byId[id] = parts.count > 1 ? String(parts[1]) : s
            }
            // `byId.entries.associate { name to id }`: a name that repeats keeps the last id in byId's order.
            for id in order { byName[byId[id]!] = id }
            return (byId, byName)
        }()

        public static var count: Int { table.byId.count }

        public static func name(_ id: Int) -> String { table.byId[id] ?? "#\(id)" }

        public static func id(_ name: String) throws -> Int {
            guard let id = table.byName[name] else { throw Failure("unknown function \(name)") }
            return id
        }
    }
}
