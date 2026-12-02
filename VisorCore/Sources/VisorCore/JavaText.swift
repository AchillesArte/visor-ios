/// Kotlin/JVM `ByteArray.decodeToString()`, byte for byte: a port of OpenJDK 25 `String.decodeUTF8_UTF16`
/// with replacement on. Its malformed-input rules differ from Swift's `String(decoding:as:)`: a UTF-8 encoded
/// surrogate (ED A0 80) is one U+FFFD, not three, and a truncated sequence at the end ends the string after one U+FFFD.
/// The glasses' Android app decodes with ART, which may differ again on malformed input; this matches the JVM
/// reference the port is tested against. Well-formed UTF-8 decodes the same everywhere.
public func kotlinDecodeToString(_ bytes: [UInt8]) -> String {
    let REPL: UInt16 = 0xFFFD
    var out: [UInt16] = []
    out.reserveCapacity(bytes.count)
    let sl = bytes.count
    var sp = 0
    @inline(__always) func s(_ i: Int) -> Int { Int(Int8(bitPattern: bytes[i])) }   // Java's signed byte
    @inline(__always) func notCont(_ b: Int) -> Bool { (b & 0xc0) != 0x80 }
    func malformed3(_ b1: Int, _ b2: Int, _ b3: Int) -> Bool { (b1 == -32 && (b2 & 0xe0) == 0x80) || notCont(b2) || notCont(b3) }
    func malformed3_2(_ b1: Int, _ b2: Int) -> Bool { (b1 == -32 && (b2 & 0xe0) == 0x80) || notCont(b2) }
    func malformed4_2(_ b1: Int, _ b2: Int) -> Bool {   // both unsigned
        (b1 == 0xf0 && (b2 < 0x90 || b2 > 0xbf)) || (b1 == 0xf4 && (b2 & 0xf0) != 0x80) || notCont(b2)
    }
    func skip3(_ at: Int) -> Int {
        let b1 = s(at), b2 = s(at + 1)
        return ((b1 == -32 && (b2 & 0xe0) == 0x80) || notCont(b2)) ? 1 : 2
    }
    func skip4(_ at: Int) -> Int {
        let b1 = Int(bytes[at]), b2 = Int(bytes[at + 1])
        if b1 > 0xf4 || (b1 == 0xf0 && (b2 < 0x90 || b2 > 0xbf)) || (b1 == 0xf4 && (b2 & 0xf0) != 0x80) || notCont(b2) { return 1 }
        if notCont(s(at + 2)) { return 2 }
        return 3
    }
    while sp < sl {
        let b1 = s(sp); sp += 1
        if b1 >= 0 {
            out.append(UInt16(b1))
        } else if (b1 >> 5) == -2 && (b1 & 0x1e) != 0 {
            if sp < sl {
                let b2 = s(sp); sp += 1
                if notCont(b2) { out.append(REPL); sp -= 1 } else { out.append(UInt16(((b1 & 0x1f) << 6) | (b2 & 0x3f))) }
                continue
            }
            out.append(REPL); break
        } else if (b1 >> 4) == -2 {
            if sp + 1 < sl {
                let b2 = s(sp), b3 = s(sp + 1); sp += 2
                if malformed3(b1, b2, b3) {
                    out.append(REPL); sp -= 3; sp += skip3(sp)
                } else {
                    let c = UInt16(((b1 & 0x0f) << 12) | ((b2 & 0x3f) << 6) | (b3 & 0x3f))
                    out.append((0xD800...0xDFFF).contains(c) ? REPL : c)
                }
                continue
            }
            if sp < sl && malformed3_2(b1, s(sp)) { out.append(REPL); continue }
            out.append(REPL); break
        } else if (b1 >> 3) == -2 {
            if sp + 2 < sl {
                let b2 = s(sp), b3 = s(sp + 1), b4 = s(sp + 2); sp += 3
                let uc = ((b1 & 0x07) << 18) | ((b2 & 0x3f) << 12) | ((b3 & 0x3f) << 6) | (b4 & 0x3f)
                if notCont(b2) || notCont(b3) || notCont(b4) || !(0x10000...0x10FFFF).contains(uc) {
                    out.append(REPL); sp -= 4; sp += skip4(sp)
                } else {
                    let v = uc - 0x10000
                    out.append(UInt16(0xD800 + (v >> 10))); out.append(UInt16(0xDC00 + (v & 0x3ff)))
                }
                continue
            }
            let u1 = b1 & 0xff
            if u1 > 0xf4 || (sp < sl && malformed4_2(u1, Int(bytes[sp]))) { out.append(REPL); continue }
            sp += 1
            out.append(REPL)
            if sp < sl && notCont(s(sp)) { continue }
            break
        } else {
            out.append(REPL)
        }
    }
    return String(decoding: out, as: UTF16.self)
}
