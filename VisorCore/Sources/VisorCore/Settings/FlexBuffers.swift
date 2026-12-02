import Foundation

/// The part of flatbuffers-java's FlexBuffersBuilder (25.2.10) that contacts and permissions use: one map of strings,
/// ints and booleans, keys shared. Byte for byte the same layout: same key sort, widths, padding and trailer.
final class FlexBuffersBuilder {
    static let BUILDER_FLAG_SHARE_KEYS = 1

    private static let FBT_NULL = 0, FBT_INT = 1, FBT_UINT = 2, FBT_FLOAT = 3, FBT_KEY = 4, FBT_STRING = 5
    private static let FBT_MAP = 9, FBT_VECTOR_KEY = 14, FBT_BOOL = 26
    private static let WIDTH_8 = 0, WIDTH_16 = 1, WIDTH_32 = 2, WIDTH_64 = 3

    private struct Value {
        let key: Int
        let type: Int
        let minBitWidth: Int
        let iValue: Int64

        static func isTypeInline(_ type: Int) -> Bool { type <= FBT_FLOAT || type == FBT_BOOL }

        func elemWidth(_ bufSize: Int, _ elemIndex: Int) -> Int {
            if Value.isTypeInline(type) { return minBitWidth }
            var byteWidth = 1
            while byteWidth <= 32 {
                let offsetLoc = bufSize + paddingBytes(bufSize, byteWidth) + elemIndex * byteWidth
                let offset = Int64(offsetLoc) - iValue
                let bitWidth = widthUInBits(offset)
                if (1 << bitWidth) == byteWidth { return bitWidth }
                byteWidth *= 2
            }
            return WIDTH_64
        }
        func storedWidth(_ parentBitWidth: Int) -> Int { Value.isTypeInline(type) ? Swift.max(minBitWidth, parentBitWidth) : minBitWidth }
        func storedPackedType(_ parentBitWidth: Int = WIDTH_8) -> UInt8 { UInt8(storedWidth(parentBitWidth) | (type << 2)) }
    }

    private static func paddingBytes(_ bufSize: Int, _ scalarSize: Int) -> Int { (~bufSize &+ 1) & (scalarSize - 1) }
    private static func widthUInBits(_ len: Int64) -> Int {
        if len <= 0xFF { return WIDTH_8 }
        if len <= 0xFFFF { return WIDTH_16 }
        if len <= 0xFFFF_FFFF { return WIDTH_32 }
        return WIDTH_64
    }

    private var bb: [UInt8] = []
    private var stack: [Value] = []
    private var keyPool: [String: Int] = [:]
    private let flags: Int

    init(flags: Int) { self.flags = flags }

    private func align(_ alignment: Int) -> Int {
        let byteWidth = 1 << alignment
        bb += [UInt8](repeating: 0, count: FlexBuffersBuilder.paddingBytes(bb.count, byteWidth))
        return byteWidth
    }
    private func writeInt(_ value: Int64, _ byteWidth: Int) {
        for i in 0..<byteWidth { bb.append(UInt8(truncatingIfNeeded: value >> (8 * Int64(i)))) }
    }
    private func writeOffset(_ val: Int64, _ byteWidth: Int) { writeInt(Int64(Int32(truncatingIfNeeded: Int64(bb.count) - val)), byteWidth) }
    private func writeAny(_ v: Value, _ byteWidth: Int) {
        switch v.type {
        case FlexBuffersBuilder.FBT_NULL, FlexBuffersBuilder.FBT_BOOL, FlexBuffersBuilder.FBT_INT, FlexBuffersBuilder.FBT_UINT: writeInt(v.iValue, byteWidth)
        default: writeOffset(v.iValue, byteWidth)
        }
    }

    private func putKey(_ key: String?) -> Int {
        guard let key else { return -1 }
        var pos = bb.count
        if flags & FlexBuffersBuilder.BUILDER_FLAG_SHARE_KEYS != 0, let pooled = keyPool[key] {
            pos = pooled
        } else {
            bb += Array(key.utf8); bb.append(0)
            if flags & FlexBuffersBuilder.BUILDER_FLAG_SHARE_KEYS != 0 { keyPool[key] = pos }
        }
        return pos
    }

    func putString(_ key: String, _ val: String) {
        let iKey = putKey(key)
        let blob = Array(val.utf8)
        let bitWidth = FlexBuffersBuilder.widthUInBits(Int64(blob.count))
        writeInt(Int64(blob.count), align(bitWidth))
        let sloc = bb.count
        bb += blob; bb.append(0)
        stack.append(Value(key: iKey, type: FlexBuffersBuilder.FBT_STRING, minBitWidth: bitWidth, iValue: Int64(sloc)))
    }

    func putInt(_ key: String, _ val: Int64) {
        let iKey = putKey(key)
        let w: Int
        if Int64(Int8.min)...Int64(Int8.max) ~= val { w = FlexBuffersBuilder.WIDTH_8 }
        else if Int64(Int16.min)...Int64(Int16.max) ~= val { w = FlexBuffersBuilder.WIDTH_16 }
        else if Int64(Int32.min)...Int64(Int32.max) ~= val { w = FlexBuffersBuilder.WIDTH_32 }
        else { w = FlexBuffersBuilder.WIDTH_64 }
        stack.append(Value(key: iKey, type: FlexBuffersBuilder.FBT_INT, minBitWidth: w, iValue: val))
    }

    func putBoolean(_ key: String, _ val: Bool) {
        stack.append(Value(key: putKey(key), type: FlexBuffersBuilder.FBT_BOOL, minBitWidth: FlexBuffersBuilder.WIDTH_8, iValue: val ? 1 : 0))
    }

    func startMap() -> Int { stack.count }

    // Java's comparator: the keys' bytes as signed bytes, up to the first zero.
    private func compareKeys(_ a: Int, _ b: Int) -> Int {
        var ia = a, ib = b
        while true {
            let c1 = Int(Int8(bitPattern: bb[ia])), c2 = Int(Int8(bitPattern: bb[ib]))
            if c1 == 0 { return c1 - c2 }
            if c1 != c2 { return c1 - c2 }
            ia += 1; ib += 1
        }
    }

    func endMap(_ key: String?, _ start: Int) {
        let iKey = putKey(key)
        // Collections.sort is stable.
        let sorted = stack[start...].enumerated().sorted { x, y in
            let c = compareKeys(x.element.key, y.element.key)
            return c != 0 ? c < 0 : x.offset < y.offset
        }.map(\.element)
        stack.replaceSubrange(start..., with: sorted)
        let keys = createKeyVector(start, stack.count - start)
        let vec = createMap(iKey, start, stack.count - start, keys)
        stack.removeSubrange(start...)
        stack.append(vec)
    }

    private func createKeyVector(_ start: Int, _ length: Int) -> Value {
        var bitWidth = Swift.max(FlexBuffersBuilder.WIDTH_8, FlexBuffersBuilder.widthUInBits(Int64(length)))
        let prefixElems = 1
        for i in start..<stack.count {
            let w = Value(key: -1, type: FlexBuffersBuilder.FBT_KEY, minBitWidth: FlexBuffersBuilder.WIDTH_8, iValue: Int64(stack[i].key))
                .elemWidth(bb.count, i + prefixElems)
            bitWidth = Swift.max(bitWidth, w)
        }
        let byteWidth = align(bitWidth)
        writeInt(Int64(length), byteWidth)
        let vloc = bb.count
        for i in start..<stack.count { writeOffset(Int64(stack[i].key), byteWidth) }
        return Value(key: -1, type: FlexBuffersBuilder.FBT_VECTOR_KEY, minBitWidth: bitWidth, iValue: Int64(vloc))
    }

    private func createMap(_ key: Int, _ start: Int, _ length: Int, _ keys: Value) -> Value {
        var bitWidth = Swift.max(FlexBuffersBuilder.WIDTH_8, FlexBuffersBuilder.widthUInBits(Int64(length)))
        let prefixElems = 3
        bitWidth = Swift.max(bitWidth, keys.elemWidth(bb.count, 0))
        for i in start..<stack.count { bitWidth = Swift.max(bitWidth, stack[i].elemWidth(bb.count, i + prefixElems)) }
        let byteWidth = align(bitWidth)
        writeOffset(keys.iValue, byteWidth)
        writeInt(1 << Int64(keys.minBitWidth), byteWidth)
        writeInt(Int64(length), byteWidth)
        let vloc = bb.count
        for i in start..<stack.count { writeAny(stack[i], byteWidth) }
        for i in start..<stack.count { bb.append(stack[i].storedPackedType(bitWidth)) }
        return Value(key: key, type: FlexBuffersBuilder.FBT_MAP, minBitWidth: bitWidth, iValue: Int64(vloc))
    }

    func finish() -> [UInt8] {
        precondition(stack.count == 1)
        let byteWidth = align(stack[0].elemWidth(bb.count, 0))
        writeAny(stack[0], byteWidth)
        bb.append(stack[0].storedPackedType())
        bb.append(UInt8(byteWidth))
        return bb
    }
}
