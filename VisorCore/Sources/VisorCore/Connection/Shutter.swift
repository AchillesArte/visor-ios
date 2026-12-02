import Foundation

// core/connection/Shutter.kt.

/// What the glasses film when asked from the phone: the capture types their assistant's start_recording takes.
public enum VideoKind: String, CaseIterable {
    case video = "video"
    case hyperlapse = "hyperlapse"

    public static func of(_ name: String?) -> VideoKind { allCases.first { $0.rawValue == name } ?? .video }
}

/// The glasses' camera, worked from the phone as their capture button would: svc28 SNIntent (2300) {1 action, 2 extras}.
/// A video starts on AGENTIC_START_RECORDING, the broadcast their own assistant sends, and stops on CLOSE_APP_CAPTURE,
/// their "stop recording". A photo goes through action.robusta.capture, which opens the capture with a launch type.
/// Each answer is the camera state the glasses push on svc28.
public final class Shutter: @unchecked Sendable {
    private let connection: GlassesConnection
    /// What was asked and answered, for the event log.
    public let notes = Broadcast<String>(buffer: 16)

    static let answerMillis: Int64 = 5_000
    static let ROBUSTA_CAPTURE = "action.robusta.capture"
    static let AGENTIC_START_RECORDING = "com.meta.smartglass.app.intent.action.AGENTIC_START_RECORDING"
    static let CLOSE_APP_CAPTURE = "com.meta.smartglass.app.intent.action.CLOSE_APP_CAPTURE"
    static let LAUNCH_TYPE = "com.meta.smartglass.intent.action.LAUNCH_TYPE"
    static let REFERRER = "android.intent.extra.REFERRER_NAME"
    static let IS_MODAL = "IS_MODAL"
    static let CAPTURE_TYPE = "capture_type"

    public init(_ connection: GlassesConnection) { self.connection = connection }

    /// Kotlin's `recording` flow, collected: whether a video runs, the first value and then each change. Keep the
    /// returned watch; cancel it to stop.
    public func watchRecording(_ f: @escaping (Bool) -> Void) -> AnyObject {
        StateWatch(connection, { $0.device?.camera == CAMERA_VIDEO_STARTED }, f)
    }

    /// Take a photo. True once the glasses say the capture started.
    public func photo(_ done: @escaping (Bool) -> Void) {
        connection.onLoopNow { [self] in
            ask("photo", { $0 == CAMERA_PHOTO_STARTED }, {
                try SnApp.intent(Self.ROBUSTA_CAPTURE, [
                    SnApp.data(Self.LAUNCH_TYPE, "CAPTURE_EXTRA_LAUNCH_TYPE_PHOTO"), SnApp.data(Self.REFERRER, "SHORT_BUTTON"),
                    SnApp.data(Self.IS_MODAL, true),
                ])
            }, done)
        }
    }

    /// Start filming. True once the glasses say the video started.
    public func video(_ kind: VideoKind = .video, _ done: @escaping (Bool) -> Void) {
        connection.onLoopNow { [self] in
            ask(kind.rawValue, { $0 == CAMERA_VIDEO_STARTED }, {
                try SnApp.intent(Self.AGENTIC_START_RECORDING, [SnApp.data(Self.CAPTURE_TYPE, kind.rawValue)])
            }, done)
        }
    }

    /// Stop the video. True once the glasses say it stopped, or at once when none is running.
    public func stop(_ done: @escaping (Bool) -> Void) {
        connection.onLoopNow { [self] in
            if connection.state.device?.camera != CAMERA_VIDEO_STARTED { return done(true) }
            ask("stop", { $0 != CAMERA_VIDEO_STARTED }, { try SnApp.intent(Self.CLOSE_APP_CAPTURE) }, done)
        }
    }

    /// Stop a running video, or start one.
    public func toggle(_ kind: VideoKind = .video, _ done: @escaping (Bool) -> Void) {
        connection.onLoopNow { [self] in
            if connection.state.device?.camera == CAMERA_VIDEO_STARTED { stop(done) } else { video(kind, done) }
        }
    }

    public func photo() async -> Bool { await withCheckedContinuation { c in photo { c.resume(returning: $0) } } }
    public func video(_ kind: VideoKind = .video) async -> Bool { await withCheckedContinuation { c in video(kind) { c.resume(returning: $0) } } }
    public func stop() async -> Bool { await withCheckedContinuation { c in stop { c.resume(returning: $0) } } }
    public func toggle(_ kind: VideoKind = .video) async -> Bool { await withCheckedContinuation { c in toggle(kind) { c.resume(returning: $0) } } }

    private func ask(_ what: String, _ isDone: @escaping (String?) -> Bool, _ intent: @escaping () throws -> [UInt8],
                     _ result: @escaping (Bool) -> Void) {
        guard connection.state.link == .ready else {
            notes.emit("\(what): not connected")
            return result(false)
        }
        // Kotlin: withTimeoutOrNull sets its timer, then the watcher reads the state at hand (dropped, it is not an
        // answer) and waits for the next; then the intent goes out. A matched camera of null reads as no answer.
        var watch: StateCollector?
        var timer: LoopTimer?
        var finished = false
        func finish(_ answered: String?) {
            if finished { return }
            finished = true
            timer?.cancel()
            watch?.cancel()
            notes.emit(answered.map { "\(what): \($0)" } ?? "\(what): no answer from the glasses")
            result(answered != nil)
        }
        timer = connection.loop.after(Self.answerMillis) { finish(nil) }
        var first = true
        watch = StateCollector(connection, now: true) { s in
            if first { first = false; return }
            let camera = s.device?.camera
            if isDone(camera) { finish(camera) }
        }
        connection.submit { try await $0.sendOnService(SVC_STATUS, SnApp.MT_SNINTENT, intent()) }
    }
}
