import Foundation

/// All calls and completions run on one serial executor. The host owns the speech,
/// camera, event transport and answer implementations.
public protocol LiveAiHost: AnyObject {
    func event(_ id: Int, _ body: [UInt8], completion: @escaping () -> Void)
    func answer(_ id: String, _ words: String, completion: @escaping () -> Void)
    func camera(_ enabled: Bool)
    func note(_ text: String)
    func startEars(locale: String, utterance: @escaping (String, Int64, Int64) -> Void, problem: @escaping (String) -> Void)
    func stopEars()
    func hear(_ chunk: [UInt8])
}

public protocol LiveAiClock: AnyObject {
    var nowMs: Int64 { get }
    func uuid() -> UUID
    func launch(_ job: @escaping () -> Void)
    func after(_ ms: Int64, _ job: @escaping () -> Void)
}

public final class LiveAi {
    public enum Phase: String { case off = "OFF", starting = "STARTING", listening = "LISTENING", thinking = "THINKING" }
    public private(set) var phase: Phase = .off
    public private(set) var sessionID = "", interaction = ""
    public var active: Bool { phase != .off }
    private let host: LiveAiHost, clock: LiveAiClock
    private let display: () -> Bool
    private var nonce: Int32 = 1, micChunks = 0, generation: UInt64 = 0
    private var heardAudio = false, ears = false

    public init(host: LiveAiHost, clock: LiveAiClock, display: @escaping () -> Bool) {
        self.host = host; self.clock = clock; self.display = display
    }
    public func mode(_ session: String, fieldsDescription: String) {
        host.note("Live AI: session mode LIVE_AI for \(session) (\(fieldsDescription))")
        if active && session == sessionID { return }
        sessionID = session; phase = .starting; host.camera(true)
    }
    /// Assistant.kt startInteraction accepts an explicit Live AI use case even before a mode update.
    public func acceptsInteraction(useCase: ThriftValue?) -> Bool {
        phase == .starting || useCase == .int(3)
    }

    public func start(_ id: String, useCase: String, method: String, fieldsDescription: String, locale: String,
                      completion: @escaping () -> Void = {}) {
        host.note("Live AI: start interaction \(id), use case \(useCase), method \(method) (\(fieldsDescription))")
        guard !id.isEmpty else { completion(); return }
        interaction = id; heardAudio = false; micChunks = 0; phase = .starting
        let hello = Oxide.serverHello(id, now: { self.clock.nowMs }, uuid: clock.uuid)
        func send(_ index: Int) {
            guard index == hello.count else {
                host.event(hello[index].0, hello[index].1) { self.clock.after(20) { send(index + 1) } }
                return
            }
            keepAir("AsrStartListening", id) {
                if self.ears { self.host.stopEars() }
                self.host.startEars(locale: locale, utterance: { [weak self] in self?.heard($0, $1, $2) },
                                    problem: { [weak self] in self?.host.note("Live AI: \($0)") })
                self.ears = true
                self.generation &+= 1
                let token = self.generation
                self.clock.launch { self.keepAlive(token) }
                completion()
            }
        }
        send(0)
    }
    public func micHeader(_ fields: String) { host.note("Live AI: microphone stream \(fields)") }
    public func mic(_ chunk: [UInt8]) {
        guard active else { return }
        if micChunks < 3 { host.note("Live AI: microphone chunk \(chunk.count) bytes " + Thrift.hex(Array(chunk.prefix(24)))) }
        micChunks += 1
        if !heardAudio && !interaction.isEmpty {
            heardAudio = true; clock.launch { self.firstPayload(1) }
        }
        if ears { host.hear(chunk) }
    }
    public func firstFrame() {
        if active && !interaction.isEmpty { clock.launch { self.firstPayload(2) } }
    }
    private func firstPayload(_ type: Int32) {
        let id = interaction
        host.event(Oxide.EV_LIVE_AI_CLIENT_RECEIVED_FIRST_FRAME, ThriftWriter().str(1,id).i32(2,type).i32(3,0).done()) {
            self.clock.after(20) {
                let now = self.clock.nowMs
                let ack = ThriftWriter().i32(1,type).i64(2,now).i64(3,now).str(4,id).str(5,Oxide.SERVER_HOST + ":tsp_lla/assistant/sgserver").done()
                self.host.event(Oxide.EV_LIVE_AI_STREAM_INITIATION_ACK,ack) {
                    self.host.note("Live AI: acknowledged the first " + (type == 1 ? "audio" : "video"))
                    if type == 1 && self.active && self.interaction == id { self.phase = .listening }
                }
            }
        }
    }
    private func heard(_ words: String, _ start: Int64, _ end: Int64) {
        guard active else { return }
        let sub = clock.uuid().uuidString.lowercased(), id = interaction
        host.note("Live AI: heard \"\(words)\" (\(start) to \(end) ms)")
        clock.launch {
            self.host.event(Oxide.EV_START_OF_USER_SPEECH,ThriftWriter().str(1,sub).i64(2,start).done()) {
                let frame = ThriftWriter().str(1,words).i32(2,0).str(4,"").bool(7,false).str(8,sub).i64(13,end).done()
                self.host.event(Oxide.EV_FINAL_TRANSCRIPTION,frame) {
                    guard self.active && self.interaction == id else { return }
                    self.phase = .thinking
                    self.host.answer(sub, words) {
                        if self.active && self.interaction == id { self.phase = .listening }
                    }
                }
            }
        }
    }
    private func nextNonce() -> Int32 { defer { nonce &+= 1 }; return nonce }
    private func keepAir(_ reason: String, _ id: String, completion: @escaping () -> Void) {
        let keep = ThriftWriter().str(1,reason).i32(2,20_000).i32(3,nextNonce())
        if display() { keep.str(4,id) }
        host.event(Oxide.EV_KEEP_AIR_SESSION_ALIVE, keep.done(), completion: completion)
    }
    private func keepAlive(_ token: UInt64) {
        guard token == generation && active else { return }
        clock.after(5_000) { [weak self] in
            guard let self, token == self.generation else { return }
            let body = ThriftWriter().i64(1,self.clock.nowMs).i32(2,self.nextNonce()).done()
            self.host.event(Oxide.EV_FRAME_KEEP_ALIVE,body) {
                guard token == self.generation else { return }
                self.keepAir("LiveAiSession",self.interaction) { self.keepAlive(token) }
            }
        }
    }
    public func end(_ why: String) {
        guard active else { return }
        host.note("Live AI: ended (\(why))")
        phase = .off; generation &+= 1
        if ears { host.stopEars(); ears = false }
        interaction = ""; sessionID = ""; host.camera(false)
    }
}
