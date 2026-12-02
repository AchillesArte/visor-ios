import Foundation

public let NAMESPACE_MEDIA = "namespace_media"
public let NAMESPACE_BUGREPORT = "bugreport"
public let NAMESPACE_SHARING = "Sharing"

public struct AirshipOffer {
    public let idBytes: [UInt8]
    public let size: Int64
    public let namespace: String
    public var uuid: String { uuidText(idBytes) }
    var standard: Bool { namespace == NAMESPACE_MEDIA || namespace == NAMESPACE_BUGREPORT }
}

public struct AirshipReceived {
    public let offer: AirshipOffer
    public let file: URL
    public let verified: Bool
}

public protocol AirshipExtraFiles: AnyObject {
    func wants(_ offer: AirshipOffer) throws -> Bool
    func take(_ received: AirshipReceived) throws
    func peek(_ received: AirshipReceived) throws
}

public extension AirshipExtraFiles {
    func peek(_ received: AirshipReceived) throws {}
}

public struct AirshipTransfer: Equatable {
    public let uuid: String
    public let received, size, bytesPerSecond: Int64
}

private struct AirshipAdler {
    var a: UInt32 = 1
    var b: UInt32 = 0
    var value: Int64 { Int64(b << 16 | a) }

    mutating func update(_ data: [UInt8]) {
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
    }
}

public func airshipSizeWords(_ bytes: Int64) -> String {
    if bytes >= 1_000_000 {
        // Java Formatter rounds halfway up; calculate the single decimal digit directly.
        let tenths = bytes / 100_000 + (bytes % 100_000 >= 50_000 ? 1 : 0)
        return "\(tenths / 10).\(tenths % 10) MB"
    }
    return bytes >= 1000 ? "\(bytes / 1000) KB" : "\(bytes) B"
}

public protocol AirshipLink {
    func openChannel(_ serviceId: Int) -> Int
    func send(_ channelId: Int, _ payload: [UInt8], messageType: Int?, serviceId: Int?) async throws
}

extension DataXConnection: AirshipLink {}

public actor AirshipReceiver: Responder {
    public struct Reply {
        public let type: Int
        public let payload: [UInt8]
    }

    private final class Incoming {
        let offer: AirshipOffer
        let file: URL
        let handle: FileHandle
        let first: AirshipExtraFiles?
        let sequence: UInt64
        var adler = AirshipAdler()
        var received: Int64 = 0
        var started: UInt64 = 0
        var percent: Int64 = -1

        init(_ offer: AirshipOffer, spool: URL, first: AirshipExtraFiles?, sequence: UInt64) throws {
            self.offer = offer
            self.first = first
            self.sequence = sequence
            file = spool.appendingPathComponent(offer.uuid)
            try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: file.path) {
                try Data().write(to: file)
            }
            handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 0)
        }

        func discard() throws {
            try handle.close()
            try? FileManager.default.removeItem(at: file)
        }
    }

    public nonisolated let received = AsyncChannel<AirshipReceived>()
    public nonisolated let notes = AsyncChannel<String>()
    public private(set) var transfers: [AirshipTransfer] = []
    public private(set) var queueEmptyAt: UInt64 = 0
    public private(set) var lastActivity: UInt64 = 0
    private var saidEmpty = false
    private let spool: URL
    private let clock: () -> UInt64
    private var incoming: [Int: Incoming] = [:]
    private var tableCapacity = 16
    private var sequence: UInt64 = 0
    private var observers: [UUID: AsyncStream<[AirshipTransfer]>.Continuation] = [:]
    private var outgoing: [Int: AsyncChannel<Reply>] = [:]
    private var extras: [AirshipExtraFiles] = []
    private var describe: (String) -> String = { _ in "" }

    public init(spool: URL, clock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.spool = spool
        self.clock = clock
    }

    public func setExtras(_ extras: [AirshipExtraFiles]) { self.extras = extras }
    public func observeTransfers() -> AsyncStream<[AirshipTransfer]> {
        let token = UUID()
        let (stream, continuation) = AsyncStream<[AirshipTransfer]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[token] = continuation
        continuation.yield(transfers)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(token) }
        }
        return stream
    }
    private func removeObserver(_ token: UUID) { observers.removeValue(forKey: token) }
    public func setDescription(_ describe: @escaping (String) -> String) { self.describe = describe }

    public func abandon() throws {
        for transfer in incoming.values { try transfer.discard() }
        incoming.removeAll()
        publish()
    }

    private func publish() {
        let now = clock()
        // Java HashMap iterates by bucket, with insertion order within a chain.
        let ordered = incoming.sorted { lhs, rhs in
            let l = lhs.key & (tableCapacity - 1), r = rhs.key & (tableCapacity - 1)
            return l == r ? lhs.value.sequence < rhs.value.sequence : l < r
        }
        let snapshot = ordered.map { (_, item) in
            let elapsed = now > item.started ? Double(now - item.started) / 1e9 : 0
            let rate = item.started == 0 || elapsed == 0 ? 0 : Double(item.received) / elapsed
            return AirshipTransfer(uuid: item.offer.uuid, received: item.received, size: item.offer.size,
                                   bytesPerSecond: rate >= Double(Int64.max) ? .max : Int64(rate))
        }
        if snapshot != transfers {
            transfers = snapshot
            for observer in observers.values { observer.yield(snapshot) }
        }
    }

    private static func cursor(_ offset: Int64, _ sum: Int64) throws -> [UInt8] {
        try Wire.fieldVarintNonZero(1, offset) + Wire.fieldVarintNonZero(2, sum)
    }

    private func report(_ operation: () throws -> Void) {
        do { try operation() } catch { notes.send("A file taker failed: \(errorMessage(error) ?? String(describing: error))") }
    }

    public func respond(_ message: DataXMessage, _ connection: DataXConnection) async throws {
        let channel = message.info.channelId
        if let result = try handle(channel: channel, type: message.info.messageType, payload: message.payload) {
            try await connection.send(DataXConnection.mirror(channel), result.payload, messageType: result.type)
        }
    }

    public func handle(channel: Int, type: Int, payload: [UInt8]) throws -> Reply? {
        lastActivity = clock() / 1_000_000
        if channel & 0x8000 == 0, let answers = outgoing[channel] {
            answers.send(Reply(type: type, payload: payload))
            return nil
        }
        switch type {
        case 1, 12:
            saidEmpty = false
            let f = try? Wire.parse(payload)
            let offer = AirshipOffer(idBytes: f?.bytes(1) ?? [], size: f?.varint(2) ?? 0,
                                     namespace: String(decoding: f?.bytes(3) ?? [], as: UTF8.self))
            try incoming.removeValue(forKey: channel)?.discard()
            let first = offer.standard ? nil : extras.first { (try? $0.wants(offer)) == true }
            guard offer.standard || first != nil else {
                if !["parfait", "telemetry"].contains(offer.namespace) {
                    notes.send("Refused \(airshipSizeWords(offer.size)) in namespace \"\(offer.namespace)\"")
                }
                return try Reply(type: 7, payload: Wire.fieldBytes(1, offer.idBytes))
            }
            sequence &+= 1
            incoming[channel] = try Incoming(offer, spool: spool, first: first, sequence: sequence)
            if incoming.count > tableCapacity * 3 / 4 { tableCapacity *= 2 }
            notes.send("Receiving \(airshipSizeWords(offer.size))\(describe(offer.uuid))")
            publish()
            return try Reply(type: 2, payload: Self.cursor(0, 1))
        case 4:
            guard let item = incoming[channel] else { break }
            if item.started == 0 { item.started = clock() }
            try item.handle.write(contentsOf: Data(payload))
            item.adler.update(payload)
            item.received += Int64(payload.count)
            let pct = item.offer.size > 0 ? (item.received &* 100) / item.offer.size : 0
            if pct != item.percent {
                item.percent = pct
                publish()
                if item.offer.size > 5_000_000 && (1...99).contains(pct) && pct % 25 == 0 {
                    notes.send("\(pct)% of \(airshipSizeWords(item.offer.size))")
                }
            }
        case 3:
            if let item = incoming[channel] {
                try item.handle.truncate(atOffset: 0)
                try item.handle.seek(toOffset: 0)
                item.adler = AirshipAdler()
                item.received = 0
            }
        case 5:
            if let item = incoming[channel] { return try Reply(type: 2, payload: Self.cursor(item.received, item.adler.value)) }
        case 6:
            guard let item = incoming.removeValue(forKey: channel) else { break }
            try item.handle.close()
            let fields = try? Wire.parse(payload)
            let ok = (fields?.varint(1) ?? 0) == item.received && (fields?.varint(2) ?? 0) == item.adler.value
            let whole = AirshipReceived(offer: item.offer, file: item.file, verified: ok)
            if item.offer.standard {
                if item.offer.namespace == NAMESPACE_MEDIA {
                    for x in extras { report { try x.peek(whole) } }
                }
                received.send(whole)
            } else if let first = item.first {
                let others = extras.filter { $0 !== first && (try? $0.wants(item.offer)) == true }
                for taker in [first] + others { report { try taker.take(whole) } }
                try? FileManager.default.removeItem(at: item.file)
            }
            publish()
            return try Reply(type: 7, payload: Wire.fieldBytes(1, item.offer.idBytes))
        case 8, 11:
            if let item = incoming.removeValue(forKey: channel) {
                try item.discard()
                let size = airshipSizeWords(item.offer.size)
                if type == 8 { notes.send("The glasses withdrew a file of \(size)") }
                else {
                    let reason = (try? Wire.parse(payload).varint(2)) ?? 0
                    notes.send("The glasses paused a file of \(size) (reason \(reason)). Over Bluetooth they usually send it again in about five minutes.")
                }
                publish()
            }
        case 10:
            queueEmptyAt = clock() / 1_000_000
            if !saidEmpty { notes.send("The glasses have nothing more queued") }
            saidEmpty = true
        default: break
        }
        return nil
    }

    public func send(_ connection: AirshipLink, namespace: String, baseName: String, data: [UInt8],
                     chunk: Int = 1024, uuid: [UInt8]? = nil) async throws -> String? {
        try await send(connection, namespace: namespace, baseName: baseName, size: Int64(data.count),
                       chunk: chunk, uuid: uuid, progress: { _ in }) { at, count in
            Array(data[Int(at)..<(Int(at) + count)])
        }
    }

    public func send(_ connection: AirshipLink, namespace: String, baseName: String, file: URL,
                     chunk: Int = 1024, uuid: [UInt8]? = nil,
                     progress: (Int64) -> Void = { _ in }) async throws -> String? {
        let fileHandle = try FileHandle(forReadingFrom: file)
        defer { try? fileHandle.close() }
        let size = try fileHandle.seekToEnd()
        guard let length = Int64(exactly: size) else { throw ProtocolError.invalidArgument("file too large") }
        return try await send(connection, namespace: namespace, baseName: baseName, size: length,
                              chunk: chunk, uuid: uuid, progress: progress) { at, n in
            try fileHandle.seek(toOffset: UInt64(at))
            var block = Data()
            while block.count < n {
                guard let part = try fileHandle.read(upToCount: n - block.count), !part.isEmpty else {
                    throw ProtocolError.format("file ended during transfer")
                }
                block.append(part)
            }
            return Array(block)
        }
    }

    private func send(_ connection: AirshipLink, namespace: String, baseName: String, size: Int64,
                      chunk: Int, uuid: [UInt8]?, progress: (Int64) -> Void,
                      read: (Int64, Int) throws -> [UInt8]) async throws -> String? {
        guard chunk > 0 else { throw ProtocolError.invalidArgument("chunk must be positive") }
        let id = uuid ?? (0..<16).map { _ in UInt8.random(in: .min ... .max) }
        let ch = connection.openChannel(SVC_AIRSHIP)
        let key = DataXConnection.mirror(ch)
        let answers = AsyncChannel<Reply>()
        outgoing[key] = answers
        defer { outgoing.removeValue(forKey: key) }
        let offer = try Wire.fieldBytes(1, id) + Wire.fieldVarintNonZero(2, size)
            + Wire.fieldString(3, namespace) + Wire.fieldString(4, baseName)
        try await connection.send(ch, offer, messageType: 1, serviceId: SVC_AIRSHIP)
        guard var answer = try await withTimeoutOrNil(15_000, { try await answers.receive() }) else {
            return "no answer to the offer"
        }
        func checksum(to end: Int64) throws -> AirshipAdler {
            var sum = AirshipAdler()
            var at: Int64 = 0
            while at < end {
                let n = Int(min(65_536, end - at))
                sum.update(try read(at, n))
                at += Int64(n)
            }
            return sum
        }
        while true {
            if answer.type == 7 { return "refused" }
            guard answer.type == 2 else { return "unexpected answer type \(answer.type)" }
            let requested = (try? Wire.parse(answer.payload).varint(1)) ?? 0
            var at = max(0, min(size, requested))
            var sum = try checksum(to: at)
            var sinceCheck = 0
            while at < size {
                let n = Int(min(Int64(chunk), size - at))
                let bytes = try read(at, n)
                try await connection.send(ch, bytes, messageType: 4, serviceId: nil)
                sum.update(bytes)
                at += Int64(n)
                sinceCheck += n
                if sinceCheck >= 65_536 && at < size {
                    sinceCheck = 0
                    progress(at)
                    try await connection.send(ch, Self.cursor(at, sum.value), messageType: 5, serviceId: nil)
                }
                if let check = answers.tryReceive() {
                    if check.type == 7 { return "dropped mid-transfer" }
                    let theirs = (try? Wire.parse(check.payload).varint(1)) ?? 0
                    if check.type == 2 && theirs < at {
                        guard theirs >= 0 else { throw ProtocolError.format("negative rewind offset") }
                        at = theirs
                        sum = try checksum(to: at)
                    }
                }
            }
            try await connection.send(ch, Self.cursor(size, sum.value), messageType: 6, serviceId: nil)
            guard let end = try await withTimeoutOrNil(15_000, { try await answers.receive() }) else {
                return "no answer to the complete"
            }
            if end.type == 7 { return nil }
            answer = end
        }
    }
}
