import Foundation

// core/connection/Captions.kt.

public enum CaptionsPhase: String { case IDLE, STARTING, LIVE, STOPPING }

public enum CaptionsMode: String, CaseIterable { case CAPTIONS, TRANSLATION }

/// One speech turn as the glasses last sent it: [text] to read, [source] what was said when it is a translation.
/// [time] is when it arrived (epoch millis).
public struct CaptionLine: Equatable {
    public var id: String
    public var text: String
    public var source: String?
    public var done: Bool
    public var time: Int64
}

/// [refusal] is the app manager's code when the glasses would not start it. [earlier] is the turns of the session
/// before. [session] names this session's turns, by when it began.
public struct CaptionsState: Equatable {
    public var phase: CaptionsPhase = .IDLE
    public var mode: CaptionsMode = .CAPTIONS
    public var refusal: Int64? = nil
    public var lines: [CaptionLine] = []
    public var earlier: [CaptionLine] = []
    public var session: Int64
}

/// The Display's live captions and translation, started as the Meta app starts them: svc28 StartApp (2000) for app 31,
/// TRANSLATION, with `action.lst_lc.action` and the two languages as intent data, closed with StopApp (2002) and the
/// matching stop action. The glasses recognise the speech themselves and send each turn back on svc72 as a
/// TwoWayTranslation; they say so when the wearer stops it there.
public final class Captions: @unchecked Sendable {
    private let connection: GlassesConnection
    private var _state: CaptionsState
    private let lock = NSLock()
    /// Every change of [state].
    public let stateUpdates = Broadcast<CaptionsState>()
    private var wait: LoopJob?
    private var dataWatch: LoopCollector<(serviceId: Int, messageType: Int, payload: [UInt8])>?
    private var readyWatch: StateWatch<Bool>?

    static let MT_TWO_WAY_TRANSLATION = 1
    static let MT_INVITE_TO_JOIN = 2
    static let MT_END_FROM_FRAME = 4
    static let MT_SESSION_STATUS = 17
    static let MT_STOPPING_FROM_FRAME = 24
    static let STATUS_IDLE: Int64 = 0
    static let APP_TRANSLATION: Int64 = 31
    static let MAX_LINES = 300
    static let PENDING = "..."
    static let answerMillis: Int64 = 7_000

    public init(_ connection: GlassesConnection) {
        self.connection = connection
        _state = CaptionsState(session: connection.clock())
        // Both collectors are launched: they start on the next loop closure, the data one first.
        connection.loop.run { [weak self] in
            guard let self else { return }
            self.dataWatch = LoopCollector(connection.loop, connection.serviceData) { [weak self] d in
                guard let self else { return }
                if d.serviceId == SVC_STATUS { self.fromAppManager(d.messageType, d.payload) }
                else if d.serviceId == SVC_TRANSLATION, let fields = try? Wire.parse(d.payload) { self.fromSession(d.messageType, fields) }
            }
        }
        readyWatch = StateWatch(connection, { $0.link == .ready }) { [weak self] up in
            if !up { self?.update { $0.phase = .IDLE } }
        }
    }

    public var state: CaptionsState { lock.lock(); defer { lock.unlock() }; return _state }

    private func update(_ change: (inout CaptionsState) -> Void) {
        lock.lock()
        var s = _state
        change(&s)
        let changed = s != _state
        _state = s
        lock.unlock()
        if changed { stateUpdates.emit(s) }
    }

    /// Start [mode] for a wearer speaking [selfLang] with others speaking [other], codes such as "en"; the same for captions.
    public func start(_ mode: CaptionsMode, _ selfLang: String, _ other: String) {
        connection.onLoopNow { [self] in
            guard connection.state.link == .ready else { return }
            let data = [
                try! SnApp.data("action.lst_lc.self_lang", selfLang), try! SnApp.data("action.lst_lc.other_lang", other),
                try! SnApp.data("action.lst_lc.request_id", connection.randomUuidText()),
                try! SnApp.data("action.lst_lc.action", action(mode, "start")),
            ]
            let now = connection.clock()
            update { $0 = restart($0, .STARTING, mode, now) }
            connection.submit { try await $0.sendOnService(SVC_STATUS, SnApp.MT_START_APP, SnApp.app(Self.APP_TRANSLATION, data)) }
            settleAfter { if $0.phase == .STARTING { $0.phase = .LIVE } }
        }
    }

    public func stop() {
        connection.onLoopNow { [self] in
            let now = state
            if now.phase == .IDLE { return }
            update { $0.phase = .STOPPING }
            let data = [
                try! SnApp.data("action.lst_lc.action", action(now.mode, "stop")),
                try! SnApp.data("action.lst_lc.request_id", connection.randomUuidText()),
            ]
            connection.submit { try await $0.sendOnService(SVC_STATUS, SnApp.MT_STOP_APP, SnApp.app(Self.APP_TRANSLATION, data)) }
            settleAfter { if $0.phase == .STOPPING { $0.phase = .IDLE } }
        }
    }

    // Other apps' starts and stops are answered here too; only the one being waited for counts.
    private func fromAppManager(_ type: Int, _ payload: [UInt8]) {
        let phase = state.phase
        if type == SnApp.MT_START_APP_RESPONSE && phase == .STARTING {
            let code = (try? Wire.parse(payload))?.varint(1) ?? 0
            wait?.cancel()
            update {
                if SnApp.started(code) { $0.phase = .LIVE } else { $0.phase = .IDLE; $0.refusal = code }
            }
        } else if type == SnApp.MT_STOP_APP_RESPONSE && phase == .STOPPING {
            wait?.cancel()
            update { $0.phase = .IDLE }
        }
    }

    private func fromSession(_ type: Int, _ fields: Wire.Fields) {
        switch type {
        case Self.MT_TWO_WAY_TRANSLATION:
            guard let line = turn(fields, state.mode) else { return }
            update { now in
                if let at = now.lines.lastIndex(where: { $0.id == line.id }) {
                    var l = line
                    l.time = now.lines[at].time
                    now.lines[at] = l
                } else {
                    now.lines = Array((now.lines + [line]).suffix(Self.MAX_LINES))
                }
                if now.phase == .IDLE { now.phase = .LIVE }
            }
        // Also how a session the wearer started on the glasses shows here. Its category is 1 for captions as well.
        case Self.MT_INVITE_TO_JOIN:
            let t = connection.clock()
            update { if $0.phase == .IDLE { $0 = restart($0, .LIVE, .CAPTIONS, t) } else { $0.phase = .LIVE } }
        case Self.MT_SESSION_STATUS:
            if fields.varint(1) == Self.STATUS_IDLE { ended() }
        case Self.MT_END_FROM_FRAME, Self.MT_STOPPING_FROM_FRAME:
            ended()
        default: break
        }
    }

    // The turns so far become the earlier session's, so a restart keeps the transcript.
    private func restart(_ s: CaptionsState, _ phase: CaptionsPhase, _ mode: CaptionsMode, _ now: Int64) -> CaptionsState {
        CaptionsState(phase: phase, mode: mode, earlier: s.lines.isEmpty ? s.earlier : s.lines, session: now)
    }

    // A start makes the glasses end the session before it first; that end is not this one's.
    private func ended() {
        if state.phase == .STARTING { return }
        wait?.cancel()
        update { $0.phase = .IDLE }
    }

    /// Fields 12 and 11 are what was heard, final then partial, as it is recognised; 10 and 9 (and 4 and 5) what the
    /// Display shows, formatted or translated, with "..." while that catches up. A partial goes on with its own space.
    private func turn(_ f: Wire.Fields, _ mode: CaptionsMode) -> CaptionLine? {
        func s(_ fn: Int) -> String { kotlinDecodeToString(f.bytes(fn)) }
        func shown(_ done: Int, _ partial: Int) -> String {
            let p = s(partial)
            return kotlinTrim(s(done) + (kotlinTrim(p) == Self.PENDING ? "" : p))
        }
        let heard = kotlinTrim(s(12) + s(11))
        var shownText = shown(10, 9)
        if shownText.isEmpty { shownText = shown(4, 5) }
        if shownText.isEmpty { shownText = kotlinTrim(s(2)) }
        // As the glasses show it; what was heard stands in until their text comes.
        let text = shownText.isEmpty ? (mode == .CAPTIONS ? heard : Self.PENDING) : shownText
        if text.isEmpty || text == Self.PENDING && heard.isEmpty { return nil }
        let id1 = s(1)
        let id = id1.isEmpty ? "t\(f.varint(6))" : id1
        let done = f.varint(13) != 0 || s(11).isEmpty && s(9).isEmpty && s(5).isEmpty
        let source = mode == .TRANSLATION && !heard.isEmpty && heard != text ? heard : nil
        return CaptionLine(id: id, text: text, source: source, done: done, time: connection.clock())
    }

    private func settleAfter(_ change: @escaping (inout CaptionsState) -> Void) {
        wait?.cancel()
        wait = connection.launchDelay(Self.answerMillis) { [weak self] in self?.update(change) }
    }

    private func action(_ mode: CaptionsMode, _ verb: String) -> String {
        mode == .TRANSLATION ? "action.speech_translation.\(verb)" : "action.speech_caption.\(verb)"
    }
}
