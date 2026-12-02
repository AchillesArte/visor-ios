import Foundation

// core/connection/GlassesWifi.kt.

/// svc47, cloud configuration: the Wi-Fi networks the glasses keep. Its answers come on [GlassesConnection.serviceData].
public let SVC_CLOUD_CONFIG = 47
/// The status of a save or remove: done.
public let WIFI_STATUS_OK: Int32 = 0
/// The status of a save: the glasses could not join with that passphrase.
public let WIFI_STATUS_WRONG_PASSWORD: Int32 = 6

/// Lists, saves and removes the Wi-Fi networks the glasses keep. One request at a time. Every answer is a Result: a
/// reply that does not decode fails the request, as the Kotlin call throws.
public final class GlassesWifi: @unchecked Sendable {
    static let MT_REMOVE_NETWORK = 3
    static let MT_REMOVE_NETWORK_RESULT = 4
    static let MT_QUERY_NETWORKS = 5
    static let MT_QUERY_NETWORKS_RESULT = 6
    static let MT_SAVE_NETWORK = 1
    static let MT_SAVE_NETWORK_LIST = 18
    static let MT_SAVE_NETWORK_RESULT = 2
    static let APP_CLOUD_CONFIGURATION: Int64 = 6
    static let SECURITY_OPEN: Int64 = 1
    static let SECURITY_WPA_PSK: Int64 = 3
    static let RANDOMIZATION_PUBLIC: Int64 = 1
    static let REQUEST_CONNECT: Int64 = 2
    static let answerMillis: Int64 = 15_000

    private let connection: GlassesConnection
    private let lock: LoopMutex
    // The glasses' cloud configuration app, started before the first request of a connection.
    private var started = false
    private var readyWatch: StateWatch<Bool>?

    /// What was asked and answered, for the event log.
    public let notes = Broadcast<String>(buffer: 64)

    public init(_ connection: GlassesConnection) {
        self.connection = connection
        lock = LoopMutex(connection.loop)
        readyWatch = StateWatch(connection, { $0.link == .ready }) { [weak self] up in if !up { self?.started = false } }
    }

    /// The saved network names, or nil without an answer.
    public func saved(_ done: @escaping (Result<[String]?, Error>) -> Void) {
        locked(done) { [self] finish in
            ask(Self.MT_QUERY_NETWORKS, [], Self.MT_QUERY_NETWORKS_RESULT) { r in
                finish(r.flatMap { a in Result { try a.map(self.readList) ?? nil } })
            }
        }
    }

    /// The passphrase the glasses keep for [ssid] (QueryNetworksResult.Result 11), or nil. A secret: never logged.
    public func keyOf(_ ssid: String, _ done: @escaping (Result<String?, Error>) -> Void) {
        locked(done) { [self] finish in
            ask(Self.MT_QUERY_NETWORKS, [], Self.MT_QUERY_NETWORKS_RESULT) { r in
                finish(r.flatMap { a in
                    Result {
                        guard let a else { return nil }
                        let fields = try Wire.parse(a)
                        if fields.varint(1) != 0 { return nil }
                        let entries = try fields.repeatedBytes(2).map(Wire.parse)
                        guard let e = entries.first(where: { kotlinDecodeToString($0.bytes(1)) == ssid }), e.has(11) else { return nil }
                        return kotlinDecodeToString(e.bytes(11))
                    }
                })
            }
        }
    }

    private func readList(_ answer: [UInt8]) throws -> [String]? {
        let fields = try Wire.parse(answer)
        if fields.varint(1) != 0 {
            note("list refused, status \(fields.varint(1))")
            return nil
        }
        var out: [String] = []
        for entry in fields.repeatedBytes(2) {
            let network = try Wire.parse(entry)
            if network.has(1) {
                let name = kotlinDecodeToString(network.bytes(1))
                if !kotlinIsBlank(name) { out.append(name) }
            }
        }
        return out
    }

    /// Save a WPA2 network, or an [open] one, and have the glasses check it. Its status; nil without an answer.
    public func save(_ ssid: String, _ passphrase: String, open: Bool, _ done: @escaping (Result<Int32?, Error>) -> Void) {
        locked(done) { [self] finish in
            let network: [UInt8]
            do {
                network = try Wire.fieldString(1, ssid) +
                    (open ? [] : Wire.fieldString(2, passphrase)) +
                    Wire.fieldVarint(3, open ? Self.SECURITY_OPEN : Self.SECURITY_WPA_PSK) +
                    Wire.fieldVarint(5, 1) +
                    Wire.fieldVarint(6, Self.RANDOMIZATION_PUBLIC) +
                    Wire.fieldVarint(9, Self.REQUEST_CONNECT)
            } catch { return finish(.failure(error)) }
            func status(_ r: Result<[UInt8]?, Error>) {
                finish(r.flatMap { a in
                    Result {
                        guard let a else { return nil }
                        let s = Int32(truncatingIfNeeded: try Wire.parse(a).varint(1))
                        self.note("save: status \(s)")
                        return s
                    }
                })
            }
            // The Display's firmware knows only the single SaveNetwork (type 1) and answers the list (18) with 0xD001.
            ask(Self.MT_SAVE_NETWORK, network, Self.MT_SAVE_NETWORK_RESULT) { r in
                if case .success(nil) = r {
                    self.ask(Self.MT_SAVE_NETWORK_LIST, (try? Wire.fieldBytes(1, network)) ?? [], Self.MT_SAVE_NETWORK_RESULT, status)
                } else {
                    status(r)
                }
            }
        }
    }

    /// Forget a saved network. Its status; nil without an answer.
    public func remove(_ ssid: String, _ done: @escaping (Result<Int32?, Error>) -> Void) {
        locked(done) { [self] finish in
            let payload: [UInt8]
            do { payload = try Wire.fieldString(1, ssid) } catch { return finish(.failure(error)) }
            ask(Self.MT_REMOVE_NETWORK, payload, Self.MT_REMOVE_NETWORK_RESULT) { r in
                finish(r.flatMap { a in
                    Result {
                        guard let a else { return nil }
                        let s = Int32(truncatingIfNeeded: try Wire.parse(a).varint(1))
                        self.note("remove: status \(s)")
                        return s
                    }
                })
            }
        }
    }

    public func saved() async -> Result<[String]?, Error> { await withCheckedContinuation { c in saved { c.resume(returning: $0) } } }
    public func keyOf(_ ssid: String) async -> Result<String?, Error> { await withCheckedContinuation { c in keyOf(ssid) { c.resume(returning: $0) } } }
    public func save(_ ssid: String, _ passphrase: String, open: Bool) async -> Result<Int32?, Error> {
        await withCheckedContinuation { c in save(ssid, passphrase, open: open) { c.resume(returning: $0) } }
    }
    public func remove(_ ssid: String) async -> Result<Int32?, Error> { await withCheckedContinuation { c in remove(ssid) { c.resume(returning: $0) } } }

    /// `lock.withLock { body }`: the lock is let go before the caller hears the answer.
    private func locked<T>(_ done: @escaping (Result<T, Error>) -> Void, _ body: @escaping (_ finish: @escaping (Result<T, Error>) -> Void) -> Void) {
        connection.onLoopNow { [self] in
            lock.withLock { unlock in
                body { r in unlock(); done(r) }
            }
        }
    }

    /// Sends one svc47 message and answers the reply's payload, or nil after [answerMillis].
    private func ask(_ type: Int, _ payload: [UInt8], _ answer: Int, _ done: @escaping (Result<[UInt8]?, Error>) -> Void) {
        guard connection.state.link == .ready else { return done(.success(nil)) }
        let send = { [self] in
            first(SVC_CLOUD_CONFIG, answer, send: { try await $0.sendOnService(SVC_CLOUD_CONFIG, type, payload) }) { reply in
                if reply == nil {
                    // The app may have stopped with the link; the next request starts it again.
                    self.started = false
                    self.note("no answer to type \(type)")
                }
                done(.success(reply))
            }
        }
        if started { return send() }
        startApp { r in
            switch r {
            case let .failure(e): done(.failure(e))
            case .success(false): done(.success(nil))
            case .success(true): send()
            }
        }
    }

    /// Starts the cloud configuration app on svc28, as the Meta app does first. True when it runs.
    private func startApp(_ done: @escaping (Result<Bool, Error>) -> Void) {
        first(SVC_STATUS, SnApp.MT_START_APP_RESPONSE, send: {
            try await $0.sendOnService(SVC_STATUS, SnApp.MT_START_APP, SnApp.app(Self.APP_CLOUD_CONFIGURATION))
        }) { [self] reply in
            var code: Int64?
            if let reply {
                do { code = try Wire.parse(reply).varint(1) } catch { return done(.failure(error)) }
            }
            started = SnApp.started(code)
            if !started { note("cloud configuration did not start, code \(code.map { String($0) } ?? "none")") }
            done(.success(started))
        }
    }

    /// `withTimeoutOrNull(answerMillis) { serviceData.onSubscription { submit(send) }.first { svc, type }.payload }`.
    private func first(_ service: Int, _ type: Int, send: @escaping (DataXConnection) async throws -> Void,
                       _ done: @escaping ([UInt8]?) -> Void) {
        var finished = false
        var watch: LoopCollector<(serviceId: Int, messageType: Int, payload: [UInt8])>?
        var timer: LoopTimer?
        func finish(_ p: [UInt8]?) {
            if finished { return }
            finished = true
            timer?.cancel()
            watch?.cancel()
            done(p)
        }
        timer = connection.loop.after(Self.answerMillis) { finish(nil) }
        watch = LoopCollector(connection.loop, connection.serviceData) { d in
            if d.serviceId == service && d.messageType == type { finish(d.payload) }
        }
        connection.submit(send)
    }

    private func note(_ text: String) { notes.emit(text) }
}
