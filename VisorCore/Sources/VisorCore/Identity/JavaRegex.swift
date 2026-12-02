import Foundation

/// kotlin.text.Regex (java.util.regex) on ICU's NSRegularExpression. The two engines share the common syntax;
/// Java's ASCII predefined classes are rewritten by `javaToICU`. Other Java-only constructs (possessive classes
/// inside character-class unions, \p{javaX}) are not translated.
struct JavaRegex {
    let re: NSRegularExpression

    func matchesWhole(_ s: String) -> Bool {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, options: [.anchored], range: NSRange(location: 0, length: ns.length)) else { return false }
        if m.range.length == ns.length { return true }
        // Java's matches() requires the whole input; retry with an explicit end anchor (alternations may prefer a shorter branch).
        guard let whole = try? NSRegularExpression(pattern: "(?:" + re.pattern + ")\\z", options: re.options) else { return false }
        return whole.firstMatch(in: s, options: [.anchored], range: NSRange(location: 0, length: ns.length)) != nil
    }

    func replaceAll(_ s: String, _ replacement: String) -> String {
        re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: replacement)
    }

    func replaceFirst(_ s: String, _ replacement: String) -> String {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return s }
        let r = re.replacementString(for: m, in: s, offset: 0, template: replacement)
        return ns.replacingCharacters(in: m.range, with: r)
    }
}

/// `Regex(pattern)`; PatternSyntaxException where Java (here: ICU) rejects the pattern.
func javaRegex(_ pattern: String) throws -> JavaRegex {
    guard let re = try? NSRegularExpression(pattern: pattern.isEmpty ? "(?:)" : javaToICU(pattern)) else { throw Bloks.RuntimeError.java("PatternSyntaxException") }
    return JavaRegex(re: re)
}

/// Java's predefined classes are ASCII-only without UNICODE_CHARACTER_CLASS (and since JDK 19 \b follows \w);
/// ICU's are Unicode. Rewrite them to explicit ASCII sets. \Q...\E runs and other escapes are copied unchanged.
func javaToICU(_ p: String) -> String {
    let w = "a-zA-Z_0-9"
    let s = " \\t\\n\\x0B\\f\\r"
    let wordBoundary = "(?:(?<=[\(w)])(?![\(w)])|(?<![\(w)])(?=[\(w)]))"
    let notWordBoundary = "(?:(?<=[\(w)])(?=[\(w)])|(?<![\(w)])(?![\(w)]))"
    let cs = Array(p.unicodeScalars)
    var out = String.UnicodeScalarView()
    func emit(_ t: String) { out.append(contentsOf: t.unicodeScalars) }
    var i = 0, depth = 0
    while i < cs.count {
        let c = cs[i]
        if c == "\\" && i + 1 < cs.count {
            let n = cs[i + 1]
            if n == "Q" {
                var j = i + 2
                while j < cs.count && !(cs[j] == "\\" && j + 1 < cs.count && cs[j + 1] == "E") { j += 1 }
                let end = min(j + 2, cs.count)
                out.append(contentsOf: cs[i..<end]); i = end; continue
            }
            let inClass = depth > 0
            switch n {
            case "w": emit(inClass ? w : "[\(w)]")
            case "W": emit("[^\(w)]")
            case "d": emit(inClass ? "0-9" : "[0-9]")
            case "D": emit("[^0-9]")
            case "s": emit(inClass ? s : "[\(s)]")
            case "S": emit("[^\(s)]")
            case "b" where !inClass: emit(wordBoundary)
            case "B" where !inClass: emit(notWordBoundary)
            default: out.append(c); out.append(n)
            }
            i += 2; continue
        }
        if c == "[" { depth += 1 } else if c == "]" && depth > 0 { depth -= 1 }
        out.append(c); i += 1
    }
    return String(out)
}
