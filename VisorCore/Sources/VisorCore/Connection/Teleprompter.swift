import Foundation

// core/connection/Teleprompter.kt.

public enum PrompterPhase: String { case IDLE, STARTING, SHOWING, CLOSING }

/// How the script shows: its size in sp on the glasses, its scroll speed (the glasses' default is 32), paged or scrolled.
public struct PrompterLook: Equatable {
    public var sizeSp: Double = 35.0
    public var speed: Double = 32.0
    public var paged = false
    public var followVoice = false
    public init(sizeSp: Double = 35.0, speed: Double = 32.0, paged: Bool = false, followVoice: Bool = false) {
        self.sizeSp = sizeSp; self.speed = speed; self.paged = paged; self.followVoice = followVoice
    }
}

/// [refusal] is the app manager's code when the glasses would not open it; [shown] and [look] what they have.
public struct PrompterState: Equatable {
    public var phase: PrompterPhase = .IDLE
    public var refusal: Int64? = nil
    public var shown: String? = nil
    public var look: PrompterLook? = nil
    public init(phase: PrompterPhase = .IDLE, refusal: Int64? = nil, shown: String? = nil, look: PrompterLook? = nil) {
        self.phase = phase; self.refusal = refusal; self.shown = shown; self.look = look
    }
}

/// The Display's teleprompter, run from the phone as the Meta app runs it: svc28 StartApp (2000) for app 35 with the
/// script and its look as intent data, answered by 2001; a start while it shows replaces the text. StopApp (2002)
/// closes it, answered by 2003. Following the voice is the glasses' own `asr_enabled`, which the Meta app never sends.
/// The glasses do not say when the wearer closes it there; captions opening is seen, on svc72.
public final class Teleprompter: @unchecked Sendable {
    private let connection: GlassesConnection
    private var _state = PrompterState()
    private let lock = NSLock()
    /// Every change of [state].
    public let stateUpdates = Broadcast<PrompterState>()
    private var wait: LoopJob?
    private var dataWatch: LoopCollector<(serviceId: Int, messageType: Int, payload: [UInt8])>?
    private var readyWatch: StateWatch<Bool>?

    static let MT_INVITE_TO_JOIN = 2
    static let APP_TELEPROMPTER: Int64 = 35
    static let LAYOUT_SCROLL: Int32 = 0
    static let LAYOUT_PAGED: Int32 = 1
    static let APP_TYPE_NATIVE: Int32 = 0
    static let answerMillis: Int64 = 7_000

    public init(_ connection: GlassesConnection) {
        self.connection = connection
        connection.loop.run { [weak self] in
            guard let self else { return }
            self.dataWatch = LoopCollector(connection.loop, connection.serviceData) { [weak self] d in self?.onData(d.serviceId, d.messageType, d.payload) }
        }
        readyWatch = StateWatch(connection, { $0.link == .ready }) { [weak self] up in
            if !up { self?.set(PrompterState()) }
        }
    }

    public var state: PrompterState { lock.lock(); defer { lock.unlock() }; return _state }

    private func update(_ change: (inout PrompterState) -> Void) {
        lock.lock()
        var s = _state
        change(&s)
        let changed = s != _state
        _state = s
        lock.unlock()
        if changed { stateUpdates.emit(s) }
    }
    private func set(_ s: PrompterState) { update { $0 = s } }

    private func onData(_ serviceId: Int, _ messageType: Int, _ payload: [UInt8]) {
        // Captions or translation opening on the glasses takes the screen from it.
        if serviceId == SVC_TRANSLATION && messageType == Self.MT_INVITE_TO_JOIN && state.phase == .SHOWING {
            wait?.cancel()
            set(PrompterState())
        }
        if serviceId != SVC_STATUS { return }
        switch messageType {
        // Other apps' starts are answered here too; only the one being waited for counts.
        case SnApp.MT_START_APP_RESPONSE:
            if state.phase == .STARTING {
                let code = (try? Wire.parse(payload))?.varint(1) ?? 0
                wait?.cancel()
                update {
                    if SnApp.started(code) { $0.phase = .SHOWING; $0.refusal = nil } else { $0 = PrompterState(refusal: code) }
                }
            }
        case SnApp.MT_STOP_APP_RESPONSE:
            if state.phase == .CLOSING {
                wait?.cancel()
                set(PrompterState())
            }
        default: break
        }
    }

    /// Put [text] on the glasses, or replace what they show.
    public func show(_ text: String, _ look: PrompterLook) {
        connection.onLoopNow { [self] in
            guard connection.state.link == .ready else { return }
            var data = [
                try! SnApp.data("text", text), try! SnApp.data("layout_type", look.paged ? Self.LAYOUT_PAGED : Self.LAYOUT_SCROLL),
                try! SnApp.data("text_size_sp", look.sizeSp), try! SnApp.data("scroll_speed", look.speed),
                try! SnApp.data("session_id", connection.randomUuidText()), try! SnApp.data("app_type", Self.APP_TYPE_NATIVE),
            ]
            if look.followVoice { data.append(try! SnApp.data("asr_enabled", Int32(1))) }
            update { $0.phase = .STARTING; $0.refusal = nil; $0.shown = text; $0.look = look }
            connection.submit { try await $0.sendOnService(SVC_STATUS, SnApp.MT_START_APP, SnApp.app(Self.APP_TELEPROMPTER, data)) }
            // No answer: the start went out, and the glasses may still be drawing it.
            settleAfter { if $0.phase == .STARTING { $0.phase = .SHOWING } }
        }
    }

    public func close() {
        connection.onLoopNow { [self] in
            if state.phase == .IDLE { return }
            update { $0.phase = .CLOSING }
            connection.submit { try await $0.sendOnService(SVC_STATUS, SnApp.MT_STOP_APP, SnApp.app(Self.APP_TELEPROMPTER)) }
            settleAfter { if $0.phase == .CLOSING { $0 = PrompterState() } }
        }
    }

    private func settleAfter(_ change: @escaping (inout PrompterState) -> Void) {
        wait?.cancel()
        wait = connection.launchDelay(Self.answerMillis) { [weak self] in self?.update(change) }
    }
}
