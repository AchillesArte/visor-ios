import Foundation

let MT_SYNC_DATA = 2
let MT_ACK = 3

/// A Kotlin LinkedHashSet of keys: insertion order, no repeats.
public struct KSet: Equatable {
    public private(set) var items: [String] = []
    public init(_ items: [String] = []) { for i in items { insert(i) } }
    public func contains(_ k: String) -> Bool { items.contains(k) }
    @discardableResult public mutating func insert(_ k: String) -> Bool { if items.contains(k) { return false }; items.append(k); return true }
    public func minus(_ k: String) -> KSet { var s = self; s.items.removeAll { $0 == k }; return s }
    public func plus(_ ks: [String]) -> KSet { var s = self; for k in ks { s.insert(k) }; return s }
    public func plus(_ k: String) -> KSet { plus([k]) }
}

public struct SettingsState {
    /// Key to raw text, for every setting someone has set. Anything else is at its default.
    public var stored = KMap<String>()
    public var reading = false
    public var readAt: Int64? = nil
    /// Written and not yet seen on a read, key to the value asked for.
    public var pending = KMap<String>()
    /// Written, read back, and still the old value.
    public var kept = KSet()
    /// Written by writeQuietly: how the glasses answer is not shown.
    public var quiet = KSet()
    /// The Meta product id of the glasses last connected (266 for Ray-Ban Meta Gen 2), for what the catalogue offers.
    public var product: Int? = nil
    /// The serial of the pair these are, so a reader never takes them for another's.
    public var pair: String? = nil
    /// RLDrive refused before any read: no store for this pair until the app restarts.
    public var unserved = false
    public init(pair: String? = nil, product: Int? = nil) { self.pair = pair; self.product = product }
}

/// The settings responder: svc33 SYNC_MESSAGEs, reassembled, decoded and handed to `handler` on the connection loop
/// with a way to answer on the same link. `receive` is that loop-side half; `respond` (the session's) hops to it.
public final class RlDriveResponder: Responder {
    let assembler = RlDriveAssembler()
    var handler: ((SyncReply, _ send: @escaping (Int, Int, [UInt8]) -> Void) throws -> Void)?
    weak var connection: GlassesConnection?
    public init() {}

    /// On the loop. Throws where Kotlin's respond does (a malformed message, a version Wire refuses).
    public func receive(_ messageType: Int, _ payload: [UInt8], send: @escaping (Int, Int, [UInt8]) -> Void) throws {
        if messageType != MT_SYNC_MESSAGE { return }
        guard let whole = try assembler.assemble(payload) else { return }
        try handler?(try decodeSync(whole), send)
    }

    public func respond(_ message: DataXMessage, _ connection: DataXConnection) async throws {
        guard let loop = self.connection?.loop else { return }
        // Answers keep their order: each goes after the one before on this link.
        let sender = OrderedSender(connection)
        loop.run { [self] in try? receive(message.info.messageType, message.payload) { sender.send($0, $1, $2) } }
    }
    public func closed(_ channelId: Int, _ connection: DataXConnection) async throws {}
}

/// Sends on one link in the order asked, from synchronous code.
final class OrderedSender: @unchecked Sendable {
    private let connection: DataXConnection
    private var tail: Task<Void, Never>?
    private let lock = NSLock()
    init(_ connection: DataXConnection) { self.connection = connection }
    func send(_ svc: Int, _ mt: Int, _ p: [UInt8]) {
        lock.lock(); defer { lock.unlock() }
        let before = tail
        tail = Task { [connection] in _ = await before?.value; _ = try? await connection.sendOnService(svc, mt, p) }
    }
}

/// The glasses' settings: read over RLDrive (in full at connect, a delta after each write), written on svc31 or into
/// RLDrive. Everything runs on the connection's loop; call it from there.
public final class GlassesSettings {
    public let connection: GlassesConnection
    let drive: RlDriveResponder
    private let uuid: () -> String
    private let language: String

    public private(set) lazy var catalogue: [String: SettingInfo] = Dictionary(loadCatalogue(), uniquingKeysWith: { _, b in b })
    /// Label, group and control for each key, from settings_ui.json.
    public private(set) lazy var specs: [String: SettingSpec] = Dictionary(loadSpecs(language: language), uniquingKeysWith: { _, b in b })

    private let lock = NSLock()
    private var _state: SettingsState
    public var state: SettingsState { lock.lock(); defer { lock.unlock() }; return _state }
    private func update(_ f: (inout SettingsState) -> Void) { lock.lock(); f(&_state); let s = _state; lock.unlock(); stateUpdates.emit(s) }
    public let stateUpdates = Broadcast<SettingsState>()

    /// What was read and written, for the event log.
    public let notes = Broadcast<String>()

    // One sync at a time; the versions and stores below only change under it.
    private let reads: LoopMutex
    private var versions: [String: KMap<WriterVersions>] = [:]
    private var byNamespace = KMap<KMap<String>>()

    // Syncs the Display started, by request id: answered with round 1, waiting for round 2.
    private struct PeerSync { let namespace: String; let tag: String; let types: [String]; let at: Int64 }
    private var peers: [String: PeerSync] = [:]
    private var unanswered = Set<String>()

    private final class Sync {
        var waiting: [String: String]
        let push: [String: [PushObject]]
        var objects = JHashMap<[DriveObject]>()   // a ConcurrentHashMap: iteration in bucket order
        var versions: [String: KMap<WriterVersions>] = [:]
        let done: LoopDeferred
        // The glasses answered that they serve no RLDrive.
        var refused = false
        init(_ waiting: [String: String], push: [String: [PushObject]] = [:], _ loop: ConnectionLoop) {
            self.waiting = waiting; self.push = push; done = LoopDeferred(loop)
        }
    }
    private var sync: Sync?
    private var writtenAt: [String: Int64] = [:]
    // Keys already sent again over RLDrive after svc31 left them as they were.
    private var retried = Set<String>()
    // The last InternalObject seen per key, with the namespace it lives in.
    private var raw: [String: (String, [UInt8])] = [:]

    /// A key's namespace and InternalObject bytes as last read, for debugging the drive format.
    public func rawObject(_ key: String) -> (String, [UInt8])? { raw[key] }

    private var watches: [AnyObject] = []

    static let READ_TIMEOUT_MILLIS: Int64 = 8_000
    static let SETTLE_MILLIS: Int64 = 3_000
    static let ASSISTANT_ENABLED = "assistant_enabled"
    static let TWO_STAGE_EIS = "two_stage_eis"
    static let PEER_MILLIS: Int64 = 30_000
    static let NOT_SERVED = 0xC001
    // Ray-Ban Meta Optics, Meta glasses, Oakley Meta Vanguard and HSTN, Ray-Ban Meta Gen 2; not Gen 1 or the Display.
    static let TWO_STAGE_EIS_PRODUCTS: Set<Int> = [262, 263, 264, 265, 266]
    static let SCOPED_NAMESPACES = ["individual_device_settings", "individual_device_sensitive_settings"]
    static let DEVICE_NAMESPACES = ["local_device_settings", "shared_settings_namespace_1"]

    /// `uuid` makes request and chunk ids (Kotlin: `UUID.randomUUID().toString()`).
    public init(_ connection: GlassesConnection, _ drive: RlDriveResponder, language: String = "en",
                uuid: @escaping () -> String = { UUID().uuidString.lowercased() }) {
        self.connection = connection
        self.drive = drive
        self.uuid = uuid
        self.language = language
        reads = LoopMutex(connection.loop)
        _state = SettingsState(pair: connection.pair)
        drive.connection = connection
        drive.handler = { [unowned self] r, send in try onReply(r, send) }
        // Another pair's settings are not these: what was read goes, and the next read is a full one.
        watches.append(PairWatch(connection) { [unowned self] serial, done in
            reads.withLock { [self] unlock in
                if _state.pair != serial {
                    versions = [:]; byNamespace = KMap(); raw = [:]; retried = []; writtenAt = [:]; peers = [:]
                    let s = connection.state
                    let p = productId(s.target?.serial == serial ? s.info?.build : nil)
                    update { $0 = SettingsState(pair: serial, product: p) }
                }
                unlock()
                done()
            }
        })
        struct Build: Equatable { let serial: String?; let build: String? }
        watches.append(StateWatch(connection, { Build(serial: $0.target?.serial, build: $0.info?.build) }) { [unowned self] b in
            if let id = productId(b.build) { update { $0.product = id } }
        })
        watches.append(StateWatch(connection, { $0.link == .ready && $0.info != nil }) { [unowned self] ready in
            if ready { read(full: true) } else { update { $0.pending = KMap() } }
        })
        watches.append(LoopCollector(connection.loop, connection.serviceData) { [unowned self] d in
            if d.serviceId == SVC_SETTINGS && d.messageType == MT_ACK { read() }
        })
        // Glasses without RLDrive (audio-only ones, #80) refuse it: the read ends then, not at its timeout.
        watches.append(LoopCollector(connection.loop, connection.errors) { [unowned self] e in
            if e.serviceId != SVC_RLDRIVE || e.errorId != Self.NOT_SERVED { return }
            // Only a pair never read is taken to have no store; a one-off refusal ends just that read.
            if _state.readAt == nil && !_state.unserved {
                say("These glasses keep no settings store Visor can read (service \(SVC_RLDRIVE) refused)")
                update { $0.unserved = true; $0.reading = false; $0.stored = $0.stored.plus($0.pending); $0.pending = KMap() }
            } else {
                update { $0.reading = false }
            }
            if let s = sync { s.refused = true; s.done.complete() }
        })
    }

    private var now: Int64 { connection.clock() }

    /// The value in force: what is stored, else the firmware default. Nil when neither is known.
    public func value(_ key: String) -> String? { _state.stored[key] ?? catalogue[key]?.default }

    public func read(full: Bool = false) {
        connection.loop.run { [self] in reads.withLock { [self] unlock in readNow(full: full) { unlock() } } }
    }

    /// Write `value` as text: "true"/"false", a number, or a string. False when it cannot be sent.
    @discardableResult
    public func write(_ key: String, _ value: String) -> Bool {
        guard let info = catalogue[key], info.writable else { return false }
        if info.viaDrive { return writeDrive(key, value) }
        guard let payload = encodeWrite(info, value) else { return false }
        if connection.state.link != .ready { return false }
        writtenAt[key] = now
        retried.remove(key)
        // Without RLDrive there is no read-back: the value is taken as written, on the ack alone.
        update {
            if $0.unserved { $0.stored[key] = value } else { $0.pending[key] = value }
            $0.kept = $0.kept.minus(key); $0.quiet = $0.quiet.minus(key)
        }
        connection.submit { try await $0.sendOnService(SVC_SETTINGS, MT_SYNC_DATA, payload) }
        say("Wrote \(key) = \(shown(key, value))")
        // The ack starts a read too; this one settles the write if the ack never comes.
        _ = connection.launchDelay(Self.SETTLE_MILLIS + 500) { [weak self] in self?.read() }
        return true
    }

    /// A write whose outcome the screens do not show.
    @discardableResult
    public func writeQuietly(_ key: String, _ value: String) -> Bool {
        let sent = write(key, value)
        if sent { update { $0.quiet = $0.quiet.plus(key) } }
        return sent
    }

    /// Write a key that has no svc31 field straight into its RLDrive namespace, as another replica of it would: the
    /// object goes out in round 2 of a sync, under our own writer. False when the namespace is not known.
    @discardableResult
    public func writeDrive(_ key: String, _ value: String, namespace namespaceName: String? = nil) -> Bool {
        if isProtected(key) { return false }
        guard let base = namespaceName ?? catalogue[key]?.driveNamespace else { return false }
        let uuid = connection.state.info?.deviceUuid ?? ""
        if connection.state.link != .ready || _state.unserved { return false }
        let namespace = Self.SCOPED_NAMESPACES.contains(base) && !uuid.isEmpty ? "\(uuid)@\(base)" : base
        writtenAt[key] = now
        update { $0.pending[key] = value; $0.kept = $0.kept.minus(key); $0.quiet = $0.quiet.minus(key) }
        say("Writing \(key) = \(shown(key, value)) into \(namespace)")
        connection.loop.run { [self] in
            reads.withLock { [self] unlock in
                readNow(full: false, push: [namespace: [PushObject(key, TYPE_KV, Array(value.utf8))]]) { [self] in
                    unlock()
                    _ = connection.loop.after(1_000) { [weak self] in self?.read() }
                }
            }
        }
        return true
    }

    /// Every object the glasses hold in `namespace`, read once, handing them `objects` on the way as another replica
    /// would; for namespaces beyond the settings ones (contacts). Nil when the glasses do not answer.
    public func readNamespace(_ namespace: String, _ objects: [PushObject] = [], _ k: @escaping ([DriveObject]?) -> Void) {
        reads.withLock { [self] unlock in
            if connection.state.link != .ready || _state.unserved { unlock(); k(nil); return }
            let id = uuid()
            let s = Sync([id: namespace], push: [namespace: objects], connection.loop)
            sync = s
            connection.submit { link in
                try await link.sendOnService(SVC_RLDRIVE, MT_SYNC_MESSAGE, try buildSync(namespace, id, 0, types: [TYPE_KV, TYPE_CONTACT, "contact_ranks", "sync_metadata"]))
            }
            s.done.await(timeout: Self.READ_TIMEOUT_MILLIS) { [self] completed in
                let finished = completed && !s.refused
                sync = nil
                // Round 1 holds every object; without it what they hold is not known.
                if !finished && s.versions[namespace] == nil { unlock(); k(nil); return }
                let result = s.objects[namespace] ?? []
                unlock()
                k(result)
            }
        }
    }

    private func readNow(full: Bool, push: [String: [PushObject]] = [:], _ done: @escaping () -> Void) {
        let glasses = connection.state
        if glasses.link != .ready || _state.unserved { done(); return }
        let uuid = glasses.info?.deviceUuid ?? ""
        let namespaces = namespacesOf(uuid)
        let known = full ? [:] : versions
        let requests = namespaces.map { (self.uuid(), $0) }
        let s = Sync(Dictionary(requests, uniquingKeysWith: { _, b in b }), push: push, connection.loop)
        sync = s
        update { $0.reading = true }
        connection.submit { link in
            for (id, namespace) in requests {
                try await link.sendOnService(SVC_RLDRIVE, MT_SYNC_MESSAGE, try buildSync(namespace, id, 0, known: known[namespace] ?? KMap()))
            }
        }
        s.done.await(timeout: Self.READ_TIMEOUT_MILLIS) { [self] finished in
            sync = nil
            // The error collector has said why, once.
            if s.refused { done(); return }
            let changed = s.objects.ordered.reduce(0) { $0 + $1.value.count }
            let now = self.now
            let objects = KMap(s.objects.ordered.map { ($0.key, $0.value) })
            let stored = merge(objects, s.versions, full: full) {
                $0.reading = false
                if finished || changed > 0 { $0.readAt = now }
            }
            say((full ? "Read" : "Re-read") + " settings: \(changed) objects from \(s.objects.count) of \(namespaces.count) namespaces" +
                (finished ? "" : ", timed out"))
            // The glasses leave the factory with Meta AI off and nothing in RLDrive; the Meta app's setup turns it on.
            if full && finished && !uuid.isEmpty && stored[Self.ASSISTANT_ENABLED] == nil {
                say("Meta AI was never turned on on these glasses; turning it on")
                writeDrive(Self.ASSISTANT_ENABLED, "true")
            }
            // The Meta app turns two-stage stabilization on at every connect for these models; off, video is not stabilized.
            if full && finished, let p = _state.product, Self.TWO_STAGE_EIS_PRODUCTS.contains(p), !asBool(value(Self.TWO_STAGE_EIS)) {
                say("Turning on two-stage video stabilization, as the Meta app does")
                writeQuietly(Self.TWO_STAGE_EIS, "true")
            }
            done()
        }
    }

    /// Folds `objects` (namespace to objects) into the stores, takes `seen` as the versions now known and settles the
    /// writes the result answers, `more` adding to the state. Under `reads`. Returns the settings as they now stand.
    @discardableResult
    private func merge(_ objects: KMap<[DriveObject]>, _ seen: [String: KMap<WriterVersions>], full: Bool,
                       _ more: (inout SettingsState) -> Void) -> KMap<String> {
        var stores = byNamespace
        for (namespace, list) in objects.entries {
            var m = full ? KMap<String>() : (stores[namespace] ?? KMap())
            for o in list {
                raw[o.uri] = (namespace, o.raw)
                if o.type != TYPE_KV { continue }
                if o.deleted { m[o.uri] = nil } else { m[o.uri] = o.data }
            }
            stores[namespace] = m
        }
        byNamespace = stores
        versions.merge(seen) { _, b in b }
        let stored = stores.entries.reduce(KMap<String>()) { $0.plus($1.value) }

        let now = self.now
        let pending = _state.pending
        var settled = KMap<String>()
        for (key, want) in pending.entries where same(catalogue[key]?.kind, stored[key] ?? catalogue[key]?.default, want) { settled[key] = want }
        let kept = pending.keys.filter { settled[$0] == nil && now - (writtenAt[$0] ?? now) > Self.SETTLE_MILLIS }
        for (key, want) in settled.entries { say("\(key) is now \(shown(key, want))") }
        for key in kept { say("The glasses kept \(key) at \(shown(key, stored[key] ?? catalogue[key]?.default))") }
        // An svc31 write the settings service took and did not apply goes once more straight into the store.
        let retry = kept.filter { catalogue[$0]?.viaDrive == false && retried.insert($0).inserted }.map { ($0, pending[$0]!) }
        update {
            $0.stored = stored
            for k in settled.keys { $0.pending[k] = nil }
            for k in kept { $0.pending[k] = nil }
            $0.kept = $0.kept.plus(kept)
            more(&$0)
        }
        for (key, want) in retry { writeDrive(key, want) }
        return stored
    }

    // Two namespaces are named after the device. Asking for one that does not exist creates it.
    private func namespacesOf(_ uuid: String) -> [String] {
        (uuid.isEmpty ? [] : Self.SCOPED_NAMESPACES.map { "\(uuid)@\($0)" }) + Self.DEVICE_NAMESPACES
    }
    private func tracked(_ namespace: String) -> Bool { namespacesOf(connection.state.info?.deviceUuid ?? "").contains(namespace) }

    private func ordered(_ v: JHashMap<WriterVersions>) -> KMap<WriterVersions> { KMap(v.ordered.map { ($0.key, $0.value) }) }

    /// Round 0 of a sync the Display started: claim what Visor last saw, so round 2 brings what changed since.
    private func answerPeer(_ round0: SyncReply, _ send: (Int, Int, [UInt8]) -> Void) throws {
        let namespace = round0.namespace
        if !tracked(namespace) {
            if unanswered.insert(namespace).inserted { say("Left the glasses' sync of \(namespace) unanswered") }
            return
        }
        let theirsAll = ordered(round0.versions)
        peers[round0.requestId] = PeerSync(namespace: namespace, tag: round0.usecaseTag, types: theirsAll.keys, at: now)
        let seen = versions[namespace] ?? KMap()
        // Never their own vector: equal versions leave nothing to send. Never above it either.
        let claim = theirsAll.mapValues { type, theirs -> WriterVersions in
            var m = WriterVersions()
            for (writer, n) in (seen[type] ?? WriterVersions()).entries { if let t = theirs[writer] { m[writer] = Swift.min(n, t) } }
            return m.plus(LOCAL_WRITER, theirs[LOCAL_WRITER] ?? 0)
        }
        let round1 = try buildSync(namespace, round0.requestId, 1, known: claim, types: theirsAll.keys, usecaseTag: round0.usecaseTag)
        for c in try chunks(round1, newId: uuid) { send(SVC_RLDRIVE, MT_SYNC_MESSAGE, c) }
        say("Answered the glasses' sync of \(namespace)")
    }

    /// Round 2 carries the objects newer than the claim: round 3 ends the sync, the merge redraws the screens.
    private func finishPeer(_ peer: PeerSync, _ round2: SyncReply, _ send: (Int, Int, [UInt8]) -> Void) throws {
        if !round2.terminated {
            let theirs = ordered(round2.versions)
            let types = theirs.isEmpty ? peer.types : theirs.keys
            let round3 = try buildSync(peer.namespace, round2.requestId, 3, known: theirs, types: types, terminated: true, usecaseTag: peer.tag)
            for c in try chunks(round3, newId: uuid) { send(SVC_RLDRIVE, MT_SYNC_MESSAGE, c) }
        }
        connection.loop.run { [self] in reads.withLock { [self] unlock in mergePeer(peer.namespace, round2); unlock() } }
    }

    private func mergePeer(_ namespace: String, _ round2: SyncReply) {
        // Round 2 names only this sync's types; the others stay as last seen.
        let seen = [namespace: (versions[namespace] ?? KMap()).plus(ordered(round2.versions))]
        let before = _state.stored
        let now = self.now
        let stored = merge(KMap([(namespace, round2.objects)]), seen, full: false) { $0.readAt = now }
        var keys: [String] = []
        for o in round2.objects where o.type == TYPE_KV && !keys.contains(o.uri) { keys.append(o.uri) }
        for key in keys where stored[key] != before[key] {
            say("Glasses changed \(key) = \(shown(key, stored[key] ?? catalogue[key]?.default))")
        }
    }

    private func onReply(_ reply: SyncReply, _ send: @escaping (Int, Int, [UInt8]) -> Void) throws {
        // The Display starts syncs of its own after a change on it; Visor answers them as the responder.
        if isDisplayBuild(connection.state.info?.build) {
            let now = self.now
            peers = peers.filter { now - $0.value.at <= Self.PEER_MILLIS }
            if reply.round == 0 && sync?.waiting[reply.requestId] == nil { return try answerPeer(reply, send) }
            if reply.round == 2, let peer = peers.removeValue(forKey: reply.requestId) { return try finishPeer(peer, reply, send) }
        }
        guard let s = sync, let namespace = s.waiting[reply.requestId] else { return }
        if reply.round == 1 {
            s.objects[namespace] = (s.objects[namespace] ?? []) + reply.objects
            let theirs = ordered(reply.versions)
            s.versions[namespace] = theirs
            // Round 2 echoes their versions back. Stopping at round 1 leaves the sync open on their side.
            var types = theirs.keys
            if !types.contains(TYPE_KV) { types.append(TYPE_KV) }
            let round2 = try buildSync(namespace, reply.requestId, 2, known: theirs, types: types, objects: s.push[namespace] ?? [])
            for c in try chunks(round2, newId: uuid) { send(SVC_RLDRIVE, MT_SYNC_MESSAGE, c) }
        } else if reply.terminated && !reply.versions.isEmpty {
            s.versions[namespace] = ordered(reply.versions)
        }
        if reply.terminated {
            s.waiting[reply.requestId] = nil
            if s.waiting.isEmpty { s.done.complete() }
        }
    }

    private func say(_ text: String) { notes.emit(text) }

    // Passwords stay out of the event log.
    private func shown(_ key: String, _ value: String?) -> String {
        if case let .text(_, what)? = specs[key]?.control, what == "password" { return "***" }
        return value ?? "null"
    }
}
