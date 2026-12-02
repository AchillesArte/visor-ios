import Foundation

/// One configuration table. A nil slot means absent and has a metadata flag of 1.
public struct MediaConfigTable {
    public var bools: [Bool?]
    public var integers: [Int64?]
    public var doubles: [Double?]
    public var strings: [String?]

    public init(bools: [Bool?], integers: [Int64?], doubles: [Double?], strings: [String?]) {
        self.bools = bools
        self.integers = integers
        self.doubles = doubles
        self.strings = strings
    }

    /// Writes the flatbuffer in the same field and object order as McTable.build.
    public func encode(schemaHash: String) -> [UInt8] {
        var offsets = [Int](repeating: 0, count: 29)
        var size = 4
        for slot in offsets.indices where slot != 13 {
            if slot == 16 { size = (size + 7) & ~7 }
            offsets[slot] = size
            size += slot == 16 ? 8 : 4
        }
        size = (size + 7) & ~7

        var writer = TableWriter()
        writer.zeros(8)
        writer.append(4 + 2 * offsets.count, width: 2)
        writer.append(size, width: 2)
        for field in offsets { writer.append(field, width: 2) }
        writer.align(8)
        let table = writer.bytes.count
        writer.zeros(size)
        writer.put(table, at: 0)
        writer.bytes.replaceSubrange(4..<8, with: "MCTB".utf8)
        writer.put(table - 8, at: table)

        for slot in offsets.indices where slot != 13 {
            let at = table + offsets[slot]
            let start: Int
            switch slot {
            case 12, 16, 22, 27: continue
            case 15:
                writer.put(123456, at: at)
                continue
            case 0, 20, 21, 28: start = writer.string(slot == 0 ? schemaHash : "")
            case 1: start = writer.vector(bools.map { $0 == true ? 128 : 0 }, width: 1)
            case 2: start = writer.flags(bools)
            case 3: start = writer.vector(integers.map { $0 ?? 0 }, width: 8)
            case 4: start = writer.flags(integers)
            case 7: start = writer.vector(doubles.map { ($0 ?? 0).bitPattern }, width: 8)
            case 8: start = writer.flags(doubles)
            case 9:
                start = writer.vectorHeader(strings.count)
                let refs = writer.bytes.count
                writer.zeros(strings.count * 4)
                for (i, string) in strings.enumerated() {
                    let addr = refs + i * 4
                    let target = writer.string(string ?? "")
                    writer.put(target - addr, at: addr)
                }
            case 10: start = writer.flags(strings)
            default: start = writer.vectorHeader(0)
            }
            writer.put(start - at, at: at)
        }
        writer.align(4)
        return writer.bytes
    }

    public func container(schemaHash: String) -> [UInt8] {
        let body = encode(schemaHash: schemaHash)
        var writer = TableWriter()
        writer.bytes = [0x3c, 0xf1, 1, 8]
        writer.append(body.count + 10, width: 4)
        writer.bytes.append(contentsOf: body)
        writer.bytes += [0x3c, 0xf1]
        return writer.bytes
    }
}

private struct TableWriter {
    var bytes = [UInt8]()

    mutating func zeros(_ count: Int) { bytes.append(contentsOf: repeatElement(0, count: count)) }

    mutating func align(_ alignment: Int, extra: Int = 0) {
        zeros((-(bytes.count + extra)) & (alignment - 1))
    }

    mutating func append<T: FixedWidthInteger>(_ value: T, width: Int) {
        for i in 0..<width { bytes.append(UInt8(truncatingIfNeeded: value >> (i * 8))) }
    }

    mutating func put(_ value: Int, at offset: Int) {
        for i in 0..<4 { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
    }

    mutating func string(_ value: String) -> Int {
        align(4)
        let start = bytes.count
        append(value.utf8.count, width: 4)
        bytes.append(contentsOf: value.utf8)
        bytes.append(0)
        return start
    }

    mutating func vectorHeader(_ count: Int, wide: Bool = false) -> Int {
        align(wide ? 8 : 4, extra: wide ? 4 : 0)
        let start = bytes.count
        append(count, width: 4)
        return start
    }

    mutating func vector<T: FixedWidthInteger>(_ values: [T], width: Int) -> Int {
        let start = vectorHeader(values.count, wide: width == 8)
        for value in values { append(value, width: width) }
        return start
    }

    mutating func flags<T>(_ slots: [T?]) -> Int { vector(slots.map { $0 == nil ? 1 : 0 }, width: 4) }
}
