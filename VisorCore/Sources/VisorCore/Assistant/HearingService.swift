import Foundation

/// Register this responder for service 31337 when creating a glasses session.
public actor Hearing: Responder {
    public typealias Route = (ObjectIdentifier) async -> Int?
    public typealias Submit = (HearingRequest, @escaping Route) -> Void
    public private(set) var state = HearingState()
    public nonisolated let changes = Broadcast<HearingState>(buffer: 1)
    public nonisolated let notes = Broadcast<String>(buffer: 16)
    public private(set) var reportNumber = 0
    public private(set) var tuningRefused = false
    private let submit: Submit
    private let uuid: () -> String
    private let toneId: () -> Int32
    private let now: () -> Int64
    private var channel: (ObjectIdentifier, Int)?
    private var channelOwner: AnyObject?
    private var toneAnswer, fitAnswer: Deferred<Bool>?

    public init(submit: @escaping Submit, uuid: @escaping () -> String = { UUID().uuidString.lowercased() },
                toneId: @escaping () -> Int32 = { Int32.random(in: 1..<Int32.max) },
                clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.submit = submit
        self.uuid = uuid
        self.toneId = toneId
        self.now = clock
    }

    public init(connection: GlassesConnection) {
        submit = { [weak connection] request, route in
            connection?.submit { mux in
                if let open = await route(ObjectIdentifier(mux)) {
                    try await mux.send(DataXConnection.mirror(open), request.payload, messageType: request.type)
                } else {
                    try await mux.sendOnService(request.service, request.type, request.payload)
                }
            }
        }
        uuid = { UUID().uuidString.lowercased() }
        toneId = { Int32.random(in: 1..<Int32.max) }
        now = connection.clock
    }

    public func resetConnection() {
        state = HearingState()
        tuningRefused = false
        channel = nil
        channelOwner = nil
        changes.emit(state)
    }

    public func respond(_ message: DataXMessage, _ connection: DataXConnection) async throws {
        try receive(message.info.messageType, message.payload, from: connection, channelId: message.info.channelId)
    }

    func receive(_ type: Int, _ payload: [UInt8], from peer: AnyObject, channelId: Int) throws {
        channelOwner = peer
        channel = (ObjectIdentifier(peer), channelId)
        let old = state
        let effects = try state.receive(type, payload, at: now())
        if [1, 7, 18].contains(type), !effects.isEmpty {
            reportNumber += 1
            tuningRefused = type == 18
        }
        if old != state { changes.emit(state) }
        for effect in effects {
            switch effect {
            case .note(let text): notes.emit(text)
            case .toneAnswer(let ok): toneAnswer?.complete(ok)
            case .fitAnswer(let ok): fitAnswer?.complete(ok)
            }
        }
    }

    public func closed(_ channelId: Int, _ connection: DataXConnection) async throws {
        close(channelId, from: connection)
    }

    func close(_ channelId: Int, from peer: AnyObject) {
        if channel?.0 == ObjectIdentifier(peer), channel?.1 == channelId {
            channel = nil
            channelOwner = nil
        }
    }

    private func openChannel(_ peer: ObjectIdentifier, for service: Int) -> Int? {
        service == 31337 && channel?.0 == peer ? channel?.1 : nil
    }

    private func send(_ request: HearingRequest) {
        submit(request) { [weak self] peer in await self?.openChannel(peer, for: request.service) }
    }

    private func start(_ mode: HearingMode, _ style: FocusStyle?) throws {
        if state.refusal != nil { state.refusal = nil; changes.emit(state) }
        send(try .start(mode: mode, style: style, uuid: uuid()))
        notes.emit("Starting \(mode)")
    }

    public func start(style: FocusStyle? = nil) throws { try start(.focus, style) }

    public func startCorrection(test: Bool = false) throws { try start(test ? .correction_setup : .correction, nil) }

    public func stop() throws {
        send(try .stop())
        notes.emit("Stopping the hearing app")
    }

    public func resume() throws { send(try .resume(uuid: uuid())) }

    public func requestTune(style: FocusStyle, volume: Int32) throws {
        send(try .tune(style: style, volume: volume, uuid: uuid()))
    }

    public func tune(style: FocusStyle, volume: Int32) throws {
        try requestTune(style: style, volume: volume)
        let old = state
        state.style = style
        state.volume = min(2,max(-2,volume))
        if state != old { changes.emit(state) }
    }

    public func tuneCorrection(_ tone: CorrectionTone) throws {
        send(try .correction(tone))
        let adjusted = CorrectionTone(volume: min(3,max(-3,tone.volume)), sharpness: min(3,max(-3,tone.sharpness)),
                                      balance: min(3,max(-3,tone.balance)), noisy: tone.noisy)
        if state.correction != adjusted { state.correction = adjusted; changes.emit(state) }
    }

    public func playTone(_ ear: HearingEar, hz: Int32, dbHl: Int32, on: Bool = true, timeoutMs: Int64 = 5000) async throws -> Bool {
        let answer = Deferred<Bool>()
        toneAnswer = answer
        send(try .tone(ear, hz: hz, dbHl: dbHl, on: on, id: toneId()))
        return try await withTimeoutOrNil(timeoutMs) { try await answer.await() } ?? false
    }

    public func fit(left: HearingThresholds, right: HearingThresholds, timeoutMs: Int64 = 15000) async throws -> Bool {
        let answer = Deferred<Bool>()
        fitAnswer = answer
        send(try .fit(left: left, right: right, uuid: uuid()))
        notes.emit("Hearing test sent")
        return try await withTimeoutOrNil(timeoutMs) { try await answer.await() } ?? false
    }

    public func awaitRunning(_ mode: HearingMode, ms: Int64 = 5000) async throws -> Bool {
        try await wait(ms) { s in
            if s.refusal != nil { return false }
            return s.mode == mode && s.run == .on ? true : nil
        }
    }

    public func awaitStopped(ms: Int64 = 5000) async throws {
        _ = try await wait(ms) { s in s.run == .off || s.run == .unknown ? true : nil }
    }

    private func wait(_ ms: Int64, _ result: @escaping (HearingState) -> Bool?) async throws -> Bool {
        guard ms > 0 else { return false }
        if let ready = result(state) { return ready }
        let answer = Deferred<Bool>()
        let token = changes.observe { s in if let ready = result(s) { answer.complete(ready) } }
        defer { changes.unobserve(token) }
        return try await withTimeoutOrNil(ms) { try await answer.await() } ?? false
    }
}
