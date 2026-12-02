// RFC 1950/1951 decoding for Oxide's compressed event body. Java Inflater
// returns accumulated output on truncated input and throws on invalid data.
enum OxideInflater {
    private enum Fault: Error { case exhausted, invalid }

    private struct Reader {
        let bytes: [UInt8]
        var bit = 0
        mutating func read(_ width: Int) throws -> Int {
            var result = 0
            for i in 0..<width {
                guard bit / 8 < bytes.count else { throw Fault.exhausted }
                result |= Int((bytes[bit / 8] >> (bit % 8)) & 1) << i
                bit += 1
            }
            return result
        }
    }

    private struct Tree {
        let codes: [Int: Int]
        init(_ lengths: [Int], allowIncomplete: Bool = false, allowEmpty: Bool = false) throws {
            var counts = [Int](repeating: 0, count: 16)
            for n in lengths where n > 0 { counts[n] += 1 }
            var left = 1
            for width in 1...15 {
                left = (left << 1) - counts[width]
                guard left >= 0 else { throw Fault.invalid }
            }
            guard left == 0 || (allowIncomplete && counts[1] == 1 && lengths.max() == 1)
                    || (allowEmpty && lengths.max() == 0) else { throw Fault.invalid }
            var next = [Int](repeating: 0, count: 16)
            for width in 1...15 { next[width] = (next[width - 1] + counts[width - 1]) << 1 }
            var table = [Int: Int]()
            for (symbol, width) in lengths.enumerated() where width > 0 {
                table[(1 << width) | next[width]] = symbol
                next[width] += 1
            }
            codes = table
        }
        func symbol(_ input: inout Reader) throws -> Int {
            var code = 1
            for _ in 1...15 {
                code = (code << 1) | (try input.read(1))
                if let symbol = codes[code] { return symbol }
            }
            throw Fault.invalid
        }
    }

    private static func trees(_ type: Int, _ input: inout Reader) throws -> (Tree, Tree) {
        if type == 1 {
            let lengths = [Int](repeating: 8, count: 144) + [Int](repeating: 9, count: 112)
                + [Int](repeating: 7, count: 24) + [Int](repeating: 8, count: 8)
            return try (Tree(lengths), Tree([Int](repeating: 5, count: 32)))
        }
        let literals = try input.read(5) + 257, distances = try input.read(5) + 1
        guard literals <= 286, distances <= 30 else { throw Fault.invalid }
        let count = try input.read(4) + 4
        let order = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15]
        var lengths = [Int](repeating: 0, count: 19)
        for i in 0..<count { lengths[order[i]] = try input.read(3) }
        let dictionary = try Tree(lengths)
        var sizes = [Int]()
        while sizes.count < literals + distances {
            let symbol = try dictionary.symbol(&input)
            switch symbol {
            case 0...15: sizes.append(symbol)
            case 16:
                guard let previous = sizes.last else { throw Fault.invalid }
                sizes += Array(repeating: previous, count: try input.read(2) + 3)
            case 17: sizes += Array(repeating: 0, count: try input.read(3) + 3)
            default: sizes += Array(repeating: 0, count: try input.read(7) + 11)
            }
        }
        guard sizes.count == literals + distances, sizes[256] > 0 else { throw Fault.invalid }
        return try (Tree(Array(sizes.prefix(literals)), allowIncomplete: true),
                    Tree(Array(sizes.suffix(distances)), allowIncomplete: true, allowEmpty: true))
    }

    static func decode(_ bytes: [UInt8]) throws -> [UInt8] {
        var input = Reader(bytes: bytes), output = [UInt8]()
        do {
            let cm = try input.read(8), flags = try input.read(8)
            guard (cm & 15) == 8, cm >> 4 <= 7, (cm * 256 + flags) % 31 == 0 else { throw Fault.invalid }
            if flags & 32 != 0 { return [] }
            var final = false
            repeat {
                final = try input.read(1) == 1
                let type = try input.read(2)
                if type == 0 {
                    input.bit = ((input.bit + 7) / 8) * 8
                    let n = try input.read(16), complement = try input.read(16)
                    guard (n ^ complement) == 65535 else { throw Fault.invalid }
                    for _ in 0..<n { output.append(UInt8(try input.read(8))) }
                    continue
                }
                guard type != 3 else { throw Fault.invalid }
                let (values, offsets) = try trees(type, &input)
                while true {
                    let symbol = try values.symbol(&input)
                    if symbol < 256 { output.append(UInt8(symbol)); continue }
                    if symbol == 256 { break }
                    guard symbol < 286 else { throw Fault.invalid }
                    let bases = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258]
                    let i = symbol - 257
                    let length = try bases[i] + input.read(i == 28 ? 0 : max(0, i / 4 - 1))
                    let code = try offsets.symbol(&input)
                    guard code < 30 else { throw Fault.invalid }
                    let extra = max(0, code / 2 - 1)
                    let base = code < 2 ? code + 1 : ((2 + (code & 1)) << extra) + 1
                    let distance = try base + input.read(extra)
                    guard distance <= output.count else { throw Fault.invalid }
                    for _ in 0..<length { output.append(output[output.count - distance]) }
                }
            } while !final
            input.bit = ((input.bit + 7) / 8) * 8
            var expected = 0
            for _ in 0..<4 { expected = try (expected << 8) | input.read(8) }
            var a = 1, b = 0
            for byte in output { a = (a + Int(byte)) % 65521; b = (b + a) % 65521 }
            guard expected == ((b << 16) | a) else { throw Fault.invalid }
        } catch Fault.exhausted { return output }
        return output
    }
}
