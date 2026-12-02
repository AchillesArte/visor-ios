import Foundation

/// java.util.HashMap<String, Int> as far as its iteration order shows: a power-of-two table indexed by the spread
/// String hashCode, put appending to a bucket's chain and merge prepending, doubling at 0.75 load (a resize splits each chain keeping its order),
/// and `HashMap(map)` pre-sizing its table to tableSizeFor(ceil(size / 0.75)) (JDK 19+, checked on Temurin 25).
/// Bloks traces print built-in and action counts sorted by count with a stable sort, so ties keep this order.
/// Not modelled: treeified bins (8+ keys in one bucket of a 64+ table), which never occur at these sizes.
struct JavaHashMap {
    private var table: [[(key: String, value: Int)]] = []
    private var threshold = 0
    private(set) var count = 0

    init() {}

    /// `new HashMap<>(other)`.
    init(copying other: JavaHashMap) {
        let s = other.count
        if s > 0 {
            let t = Int((Double(s) / 0.75).rounded(.up))
            threshold = Self.tableSizeFor(t)
        }
        for e in other.entries { put(e.key, e.value) }
    }

    var isEmpty: Bool { count == 0 }

    /// Iteration order: bucket by bucket, each chain in order.
    var entries: [(key: String, value: Int)] { table.flatMap { $0 } }

    /// `merge(key, 1, Int::plus)`. Unlike put, HashMap.merge resizes BEFORE it looks (when size > threshold, so a
    /// table can sit over its load until the next merge), and links a new key at the HEAD of its bucket's chain.
    mutating func increment(_ key: String) {
        if count > threshold || table.isEmpty { resize() }
        if let (b, i) = find(key) { table[b][i].value += 1; return }
        table[Self.index(key, table.count)].insert((key, 1), at: 0)
        count += 1
    }

    mutating func clear() {
        // HashMap.clear keeps the table and nulls its buckets.
        for i in table.indices { table[i].removeAll() }
        count = 0
    }

    mutating func put(_ key: String, _ value: Int) {
        if table.isEmpty { resize() }
        if let (b, i) = find(key) { table[b][i].value = value; return }
        table[Self.index(key, table.count)].append((key, value))
        count += 1
        if count > threshold { resize() }
    }

    private func find(_ key: String) -> (Int, Int)? {
        guard !table.isEmpty else { return nil }
        let b = Self.index(key, table.count)
        guard let i = table[b].firstIndex(where: { $0.key == key }) else { return nil }
        return (b, i)
    }

    private mutating func resize() {
        let oldCap = table.count
        let newCap: Int
        if oldCap > 0 { newCap = oldCap * 2 } else if threshold > 0 { newCap = threshold } else { newCap = 16 }
        threshold = Int(Float(newCap) * 0.75)
        var fresh = [[(key: String, value: Int)]](repeating: [], count: newCap)
        for chain in table { for e in chain { fresh[Self.index(e.key, newCap)].append(e) } }
        table = fresh
    }

    private static func index(_ key: String, _ cap: Int) -> Int {
        let h = javaHashCode(.string(key))
        let spread = h ^ Int32(bitPattern: UInt32(bitPattern: h) >> 16)
        return Int(UInt32(bitPattern: spread)) & (cap - 1)
    }

    private static func tableSizeFor(_ c: Int) -> Int {
        var n = 1
        while n < c { n <<= 1 }
        return n
    }
}
