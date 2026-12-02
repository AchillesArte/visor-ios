import Foundation

public struct MediaConfigSchema {
    public struct Parameter {
        public let type: Int
        public let slot: Int
        public let sessionless: Bool
    }
    public enum Value {
        case bool(Bool), integer(Int64), number(Double), text(String)
    }
    public enum InvalidInput: Error { case truncatedMap, malformedName }
    public let hash: String
    public let counts: [Int]
    public let parameters: [String: Parameter]

    public init(map: [UInt8], namesJSON: Data) throws {
        guard map.count >= 62 else { throw InvalidInput.truncatedMap }
        counts = stride(from: 10, through: 16, by: 2).map { Int(map[$0]) | (Int(map[$0+1]) << 8) }
        hash = map[30..<62].map { $0 < 128 ? String(UnicodeScalar($0)) : "\u{fffd}" }.joined()
        let records = try JSONDecoder().decode([String].self, from: namesJSON)
        var names = [UInt64: String]()
        for record in records {
            let fields = record.split(separator: ":", omittingEmptySubsequences: false)
            guard let id = fields.first.flatMap({ Int64($0) }) else { throw InvalidInput.malformedName }
            var k = 2
            while k + 1 < fields.count {
                guard let sub = Int64(fields[k]) else { throw InvalidInput.malformedName }
                names[UInt64(bitPattern: id << 12 | sub)] = fields[1] + "." + fields[k+1]
                k += 2
            }
        }
        var params = [String: Parameter]()
        var pos = 62
        while pos + 8 <= map.count {
            var x: UInt64 = 0
            for i in 0..<8 { x |= UInt64(map[pos+i]) << (i * 8) }
            pos += 8
            let key = (x >> 44) << 12 | ((x >> 32) & 0xfff)
            if let name = names[key] {
                params[name] = Parameter(type: Int((x >> 11) & 7), slot: Int((x >> 16) & 0xffff),
                                         sessionless: x & 0x400 != 0)
            }
        }
        parameters = params
    }

    /// Creates the named entries of the configuration archive, before compression.
    public func archiveEntries(values: [(String, Value)]) -> [(path: String, bytes: [UInt8])] {
        [true, false].map { sessionless in
            var table = MediaConfigTable(bools: Array(repeating: nil, count: counts[0]),
                                         integers: Array(repeating: nil, count: counts[1]),
                                         doubles: Array(repeating: nil, count: counts[2]),
                                         strings: Array(repeating: nil, count: counts[3]))
            var populated = false
            for (name, value) in values {
                guard let p = parameters[name], p.sessionless == sessionless else { continue }
                switch (p.type, value) {
                case (1, .bool(let v)):
                    if p.slot < counts[0] { table.bools[p.slot] = v }
                case (2, .integer(let v)):
                    if p.slot < counts[1] { table.integers[p.slot] = v }
                case (3, .text(let v)):
                    if p.slot < counts[3] { table.strings[p.slot] = v }
                case (4, .number(let v)):
                    if p.slot < counts[2] { table.doubles[p.slot] = v }
                case (4, .integer(let v)):
                    if p.slot < counts[2] { table.doubles[p.slot] = Double(v) }
                default: continue
                }
                // Kotlin tracks all assigned slots, even outside the schema count.
                populated = true
            }
            if !populated {
                let fillers = [("smartglasses_test_config.test_1", true),
                               ("smartglasses_test_config_sessioned.gw_test_1", false)]
                for (name, value) in fillers {
                    if let p = parameters[name], p.type == 1, p.sessionless == sessionless {
                        if p.slot < counts[0] { table.bools[p.slot] = value }
                        break
                    }
                }
            }
            return (sessionless ? "sessionless.data/0.mctable" : "params.data/0.mctable",
                    table.container(schemaHash: hash))
        }
    }
}
