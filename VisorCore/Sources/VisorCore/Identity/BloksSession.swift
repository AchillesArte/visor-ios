import Foundation

// Port of BloksSession.kt: Meta's native login. Runs the server's Bloks screens and scripts on one serial queue until a
// completion action ends it. Kotlin's two executors (the single "bloks" thread with its timers, and the network pool)
// are a BloksScheduler here, so tests can replay a login on a virtual clock (BloksSessionReplayTests).

/// What a login screen may ask of the phone itself, and what it may ask about it.
public protocol BloksHost: AnyObject {
    func openUrl(_ url: String)
    func haptic()
    func shareText(_ text: String)
    func dial(_ number: String)
    func copy(_ text: String)
    /// FLAG_SECURE on the login, while a screen with a secret asks for it.
    func secure(_ on: Bool)
    func keepScreenOn(_ on: Bool)
    /// A date (and maybe a time) picker; `done` gets unix seconds, or nil when the user cancels.
    func pickDate(initialSeconds: Int64?, withTime: Bool, done: @escaping (Int64?) -> Void)
    var apiLevel: Int32 { get }
    var fontScale: Float { get }
    var densityDpi: Int32 { get }
    var screenReader: Bool { get }
    var reduceMotion: Bool { get }
}

public extension BloksHost {
    func openUrl(_ url: String) {}
    func haptic() {}
    func shareText(_ text: String) {}
    func dial(_ number: String) {}
    func copy(_ text: String) {}
    func secure(_ on: Bool) {}
    func keepScreenOn(_ on: Bool) {}
    func pickDate(initialSeconds: Int64?, withTime: Bool, done: @escaping (Int64?) -> Void) { done(nil) }
    var apiLevel: Int32 { 35 }
    var fontScale: Float { 1 }
    var densityDpi: Int32 { 420 }
    var screenReader: Bool { false }
    var reduceMotion: Bool { false }
}

public final class DefaultBloksHost: BloksHost { public init() {} }

/// A timer the scheduler can still cancel (Kotlin `ScheduledFuture.cancel(false)`).
public protocol BloksCancellable: AnyObject { func cancel() }

/// Kotlin's `thread` (one serial queue with one-shot timers) and `network` (requests off that queue).
/// `post` and `schedule` throw `BloksSession.Rejected` once shut down, as a shut-down executor does.
public protocol BloksScheduler: AnyObject {
    func post(_ work: @escaping () -> Void) throws
    func schedule(afterMillis: Int64, _ work: @escaping () -> Void) throws -> BloksCancellable
    func network(_ work: @escaping () -> Void) throws
    func shutdown()
}

/// A JVM exception other than BloksException, by simple class name (nil message prints "null" as Kotlin does).
struct JvmException: Error {
    let cls: String
    let message: String?
}

extension Bloks {
    public final class BloksSession {
        public struct Rejected: Error {}

        public enum Outcome: Equatable {
            /// The server handed an OIDC code for the app's redirect (`DeliverOidcAuthCode`).
            case code(String)
            /// The server handed the Meta account token itself (`CompleteMetaLogin` and friends).
            case token(String)
            case failed(String)
            case cancelled
        }

        /// `failed`: a request failed with no error handler of its own; the UI says so in its words.
        public final class Dialog {
            public let title: String?
            public let message: String?
            public let buttons: [(String?, Lambda?)]
            public let failed: Bool
            init(title: String?, message: String?, buttons: [(String?, Lambda?)], failed: Bool = false) {
                self.title = title; self.message = message; self.buttons = buttons; self.failed = failed
            }
        }

        /// What the UI shows: the top screen drawn, a dialog, whether a request is out. `version` changes on every change.
        public struct State {
            public let ui: Ui?
            public let depth: Int
            public let dialog: Dialog?
            public let busy: Bool
            public let version: Int64
            /// A toast's text and how long it shows; `toastCount` moves on every new one.
            public let toast: String?
            public let toastMillis: Int64
            public let toastCount: Int32
            /// A bottom sheet's header title, which sits outside its tree.
            public let title: String?
        }

        public static let START = "com.bloks.www.meta.access.aymh_with_nta_fallback.async"
        /// The attribute every component carries its id in, what bloks.Find matches.
        public static let ID = 33
        /// A text input's initial text, and its "sensitive" flag (a password: GetText answers null).
        public static let INPUT_TEXT = 50
        public static let INPUT_SENSITIVE = 99

        let client: BloksClient
        let deviceId: String
        let darkMode: Bool
        let log: (String) -> Void
        let trace: (String) -> Void
        let host: BloksHost
        let scheduler: BloksScheduler
        /// java.util.UUID.randomUUID().toString(); injectable for tests (the corpus replaces UUIDs by placeholders).
        let uuid: () -> String

        let interpreter: Interpreter
        var globals: [String: RV] = [:]
        var screens: [Screen] = []
        var dialog: Dialog?
        private var pending = 0
        private var version: Int64 = 0
        private var done = false

        var toast: String?
        var toastMillis: Int64 = 0
        var toastCount: Int32 = 0

        /// State the Meta app keeps in its preferences between logins; here for the length of one.
        var prefs: [String: RV] = [:]
        var timers: [String: BloksTimer] = [:]
        var animations: [String: AnyObject] = [:]
        private var quiet = JavaHashMap()

        /// `session_store.Get`: one mutable map the scripts share for the whole login.
        let sessionStore = RMap()

        /// Every text the user typed this login, kept out of the trace.
        private var typed = IdentityMap<Node, String>()

        /// Component types already reported as not drawn.
        var undrawn = Set<Int>()

        public var onState: (State) -> Void = { _ in }
        public var onOutcome: (Outcome) -> Void = { _ in }

        private static let machineIdLock = NSLock()
        private static var processMachineId: String?

        /// Kotlin's MACHINE_ID is shared by all login sessions in the process.
        var machineId: String {
            Self.machineIdLock.lock()
            defer { Self.machineIdLock.unlock() }
            if let id = Self.processMachineId { return id }
            let id = uuid()
            Self.processMachineId = id
            return id
        }

        public init(client: BloksClient, deviceId: String, darkMode: Bool, log: @escaping (String) -> Void,
                    trace: @escaping (String) -> Void = { _ in }, host: BloksHost = DefaultBloksHost(),
                    scheduler: BloksScheduler, interpreter: Interpreter = Interpreter(),
                    uuid: @escaping () -> String = { UUID().uuidString.lowercased() }) {
            self.client = client; self.deviceId = deviceId; self.darkMode = darkMode; self.log = log; self.trace = trace
            self.host = host; self.scheduler = scheduler; self.interpreter = interpreter; self.uuid = uuid
        }

        // MARK: - Entry points (the UI's)

        /// Opens the login: the same first request the Meta AI app makes, with `next` the OIDC authorize URL.
        public func start(_ next: String) {
            post { [self] in
                let first = RMap()
                first.set(.string("logging_session_id"), .string(uuid()))
                first.set(.string("logging_user_intent"), .string("meta_ai"))
                first.set(.string("spi_profile_pic_url"), .null)
                first.set(.string("spi_frl_email"), .null)
                first.set(.string("spi_name"), .null)
                first.set(.string("id_for_aymh"), .null)
                first.set(.string("should_show_explicit_oxygen_preload_tos"), .bool(false))
                first.set(.string("waterfall_id"), .string(uuid()))
                first.set(.string("next"), .string(next))
                let body = BloksJson.encode(.map(first), boolsAsInts: false)
                // With no first screen there is nothing to show the error on, so the login ends with it.
                try request("action \(Self.START)", { [client] in try client.action(Self.START, body) }, then: { payload in
                    try self.runAction(payload, nil, nil)
                }, failed: { error in
                    let (cls, message) = Self.jvm(error)
                    self.finish(.failed(message ?? cls))
                })
            }
        }

        /// A script handler from the UI: a click, a text change. Runs on the Bloks queue.
        public func invoke(_ handler: Lambda, _ args: [RV]) {
            post { [self] in _ = try interpreter.call(.lambda(handler), args) }
        }

        public func setText(_ node: Node, _ text: String) {
            post { [self] in
                screens.last?.texts[node] = text
                typed[node] = text
            }
        }

        public func dismissDialog() { post { [self] in dialog = nil } }

        /// The system back: a screen's own back handler if it set one, else the top screen goes, and with the last one the login.
        public func back() {
            post { [self] in
                let top = screens.last
                if dialog != nil {
                    dialog = nil
                } else if let top {
                    if let handler = top.backOverride {
                        trace("back: \(top.appId) handles it")
                        _ = try interpreter.call(.lambda(handler), [.opaque(top.opaque)])
                    } else {
                        trace("back: closing \(top.appId)")
                        try pop()
                    }
                } else {
                    finish(.cancelled)
                }
            }
        }

        /// The page waited and the top screen still has nothing to draw, with nothing on its way: name it in the log.
        public func stuck() {
            if done { return }
            try? scheduler.post { [self] in
                let top = screens.last?.appId ?? "null"
                log("\(top) shows nothing to draw")
                trace("STUCK \(top): nothing to draw, nothing pending")
            }
        }

        public func close() {
            done = true
            scheduler.shutdown()
        }

        // MARK: - The queue

        /// Kotlin `post`: run on the queue, report a failure in its words, then publish the state and flush the counts.
        func post(_ block: @escaping () throws -> Void) {
            if done { return }
            try? scheduler.post { [self] in
                do {
                    try block()
                } catch {
                    let why = Self.why(error)
                    log("script failed: \(why)")
                    trace("SCRIPT FAILED: \(why)")
                }
                publish()
                flushCounts()
            }
        }

        private func publish() {
            version += 1
            let top = screens.last
            onState(State(ui: render(), depth: screens.count, dialog: dialog, busy: pending > 0, version: version, toast: toast,
                          toastMillis: toastMillis, toastCount: toastCount, title: top?.title))
        }

        /// Built-ins and chatty actions run by the thousand: one line of counts per run, not one line each.
        private func flushCounts() {
            let counts = interpreter.drainCounts()
            if !counts.isEmpty { trace("built-ins: " + Self.tally(counts)) }
            if !quiet.isEmpty {
                trace("quiet actions: " + Self.tally(quiet.entries))
                quiet.clear()
            }
        }

        /// `sortedByDescending { it.value }` (stable) of a Java HashMap's entries, `bk.action.` dropped.
        private static func tally(_ entries: [(key: String, value: Int)]) -> String {
            let sorted = entries.enumerated().sorted { $0.element.value != $1.element.value ? $0.element.value > $1.element.value : $0.offset < $1.offset }
            return sorted.map { e in
                let k = e.element.key.hasPrefix("bk.action.") ? String(e.element.key.dropFirst("bk.action.".count)) : e.element.key
                return "\(k)x\(e.element.value)"
            }.joined(separator: " ")
        }

        /// The top screen as Ui. Lifecycle scripts change state as they run, so the walk repeats until they are done.
        private func render() -> Ui? {
            guard let screen = screens.last, let tree = screen.payload.tree else { return nil }
            var ui: Ui?
            for _ in 0..<4 {
                let builder = UiBuilder(session: self, screen: screen)
                do {
                    ui = try builder.build(tree, screen)
                } catch {
                    let (cls, message) = Self.jvm(error)
                    log("drawing \(screen.appId) failed: \(cls): \(message ?? "null")")
                    trace("RENDER FAILED \(screen.appId): \(cls): \(message ?? "null")")
                    return ui
                }
                if !builder.ranLifecycle { break }
            }
            return ui
        }

        func finish(_ outcome: Outcome) {
            if done { return }
            let name: String
            switch outcome { case .code: name = "Code"; case .token: name = "Token"; case .failed: name = "Failed"; case .cancelled: name = "Cancelled" }
            trace("OUTCOME \(name)")
            done = true
            onOutcome(outcome)
        }

        /// A server call off the queue; its answer (or failure) comes back onto it.
        func request(_ label: String, _ call: @escaping () throws -> Payload, then: @escaping (Payload) throws -> Void,
                     failed: ((Error) throws -> Void)? = nil) throws {
            pending += 1
            log("asking \(label)")
            trace("REQUEST \(label)")
            try scheduler.network { [self] in
                let result = Result { try call() }
                post { [self] in
                    pending -= 1
                    switch result {
                    case .success(let p):
                        trace("ANSWER \(label): tree \(p.tree.map { String($0.type) } ?? "none"), action \(p.action != nil ? "yes" : "no"), "
                              + "\(p.scripts.count) scripts, \(p.variables.count) variables, \(p.embedded.count) embedded")
                        try then(p)
                    case .failure(let error):
                        let (cls, message) = Self.jvm(error)
                        log("\(label) failed: \(message ?? "null")")
                        trace("ANSWER \(label) FAILED: \(cls): \(message ?? "null")")
                        if let failed { try failed(error) } else { dialog = Dialog(title: nil, message: nil, buttons: [(nil, nil)], failed: true) }
                    }
                }
            }
        }

        // MARK: - Screens and contexts

        /// A screen on the stack: its payload, the parameters it was opened with, and its state.
        public final class Screen: BloksContext {
            unowned let session: BloksSession
            let appId: String
            let payload: Payload
            let params: RMap
            var vars: [String: RV] = [:]
            var globalKeys: [String: String] = [:]
            var texts = IdentityMap<Node, String>()
            /// Lifecycle scripts already run, and template or embedded instances by key, so a redraw reuses them.
            var started = Set<StartKey>()
            var instances: [String: Nested] = [:]
            /// Children put in by `ReplaceEmbeddedChildren`, by component id.
            var replaced: [String: [RV]] = [:]
            /// Children put in by the other tree actions (append, insert, remove), by the parent node itself.
            var children = IdentityMap<Node, [RV]>()
            /// Attributes set by `component.SetAttr`, by node.
            var attrs = IdentityMap<Node, [Int: RV]>()
            /// Whether it is a bottom sheet, a sheet's header title, its dismiss callback, and a back handler it set for itself.
            var sheet = false
            var title: String?
            var onClose: Lambda?
            var backOverride: Lambda?
            /// A legacy-stack screen's back-stack name, which CloseScreenV2 pops to.
            var name: String?
            /// `bloks.GetValue` results: each value is computed once per screen.
            var values: [String: RV] = [:]
            /// The value scripts hold for this screen (Kotlin passes the Screen object itself).
            private(set) lazy var opaque = Opaque(kind: "Screen", object: self)

            init(session: BloksSession, appId: String, payload: Payload, params: RMap) throws {
                self.session = session; self.appId = appId; self.payload = payload; self.params = params
                try session.declare(payload, self)
            }

            /// The children a node shows now: what a tree action put there, else `own`.
            func childrenOf(_ node: Node, _ own: RV? = nil) -> [RV] {
                if let c = children[node] { return c }
                let id = node.runtimeAttr(BloksSession.ID)
                if !id.isNull, let r = replaced[Interpreter.javaToString(id)] { return r }
                let value = own ?? node.runtimeAttr(BloksSession.primaryChildren(node.type))
                if let l = value.list { return l.items }
                return value.isNull ? [] : [value]
            }

            public func script(_ id: String) throws -> Lambda { try session.scriptIn(payload, id, self) }

            public func callExtension(_ interpreter: Interpreter, _ name: String, _ args: [RV]) throws -> RV {
                try session.traced(self, self, name, args)
            }
        }

        /// Scripts from an action's answer or an embedded payload: their own table first, the screen's after.
        public final class Nested: BloksContext {
            unowned let session: BloksSession
            let payload: Payload
            let screen: Screen?
            private let parent: BloksContext?
            var templateArgs: RMap
            /// An async component's client params, read by `asynccomponents.GetClientParamV2`.
            private let clientParams: RMap

            init(session: BloksSession, payload: Payload, screen: Screen?, parent: BloksContext?, templateArgs: RMap = RMap(), clientParams: RMap = RMap()) {
                self.session = session; self.payload = payload; self.screen = screen; self.parent = parent
                self.templateArgs = templateArgs; self.clientParams = clientParams
            }

            public func script(_ id: String) throws -> Lambda {
                if let s = payload.scripts[id] { return Lambda(body: try BloksSession.parse(s), bound: nil, ctx: self) }
                if let parent { return try parent.script(id) }
                throw RuntimeError.bloks("no script \(id)")
            }

            public func callExtension(_ interpreter: Interpreter, _ name: String, _ args: [RV]) throws -> RV {
                try session.traced(screen, self, name, args)
            }

            /// Kotlin `templateArgs[name] ?: parent?.templateArg(name)`: a stored null falls through to the parent.
            func templateArg(_ name: String) -> RV {
                let v = templateArgs.get(.string(name)) ?? .null
                if !v.isNull { return v }
                return (parent as? Nested)?.templateArg(name) ?? .null
            }

            func clientParam(_ name: String) -> RV {
                let v = clientParams.get(.string(name)) ?? .null
                if !v.isNull { return v }
                return (parent as? Nested)?.clientParam(name) ?? .null
            }
        }

        /// A payload made ready for a tree: by `GetPayload` or a template, with the context its scripts run in.
        public final class Instance {
            let payload: Payload
            let ctx: BloksContext
            private(set) lazy var opaque = Opaque(kind: "Instance", child: true, object: self)
            init(payload: Payload, ctx: BloksContext) { self.payload = payload; self.ctx = ctx }
        }

        /// Kotlin `Pair(ext, ctx)` in `started`: both compare by identity.
        struct StartKey: Hashable {
            let node: Node
            let ctx: AnyObject
            init(_ node: Node, _ ctx: BloksContext) { self.node = node; self.ctx = ctx }
            static func == (a: StartKey, b: StartKey) -> Bool { a.node === b.node && a.ctx === b.ctx }
            func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(node)); h.combine(ObjectIdentifier(ctx)) }
        }

        func scriptIn(_ payload: Payload, _ id: String, _ ctx: BloksContext) throws -> Lambda {
            guard let s = payload.scripts[id] else { throw RuntimeError.bloks("no script \(id)") }
            return Lambda(body: try Self.parse(s), bound: nil, ctx: ctx)
        }

        func declare(_ payload: Payload, _ ctx: BloksContext) throws {
            guard let screen = (ctx as? Screen) ?? (ctx as? Nested)?.screen else { return }
            for v in payload.variables {
                if v.type == "gs" {
                    guard let key = v.key else { continue }
                    screen.globalKeys[v.id] = key
                    if v.mode == "p" || globals[key] == nil { globals[key] = RV(v.initial) }
                } else if screen.vars[v.id] == nil {
                    if let s = v.initialScript {
                        let r = try interpreter.run(try Self.parse(s), ctx)
                        // Kotlin `run(...) ?: v.initial`: a null result falls back to the declared value.
                        screen.vars[v.id] = r.isNull ? RV(v.initial) : r
                    } else {
                        screen.vars[v.id] = RV(v.initial)
                    }
                }
            }
        }

        func variable(_ screen: Screen?, _ id: String) -> RV {
            guard let screen else { return .null }
            if let key = screen.globalKeys[id] { return globals[key] ?? .null }
            return screen.vars[id] ?? .null
        }

        /// Puts a screen on top; `setup` configures it before its action runs.
        func push(_ appId: String, _ payload: Payload, _ params: RMap, setup: (Screen) throws -> Void = { _ in }) throws {
            let screen = try Screen(session: self, appId: appId, payload: payload, params: params)
            screens.append(screen)
            try setup(screen)
            log("screen \(appId)")
            trace("SCREEN \(appId) (depth \(screens.count))")
            if let a = payload.action { _ = try interpreter.run(try Self.parse(a), screen, [.opaque(screen.opaque)]) }
            try fetchComponents(payload, screen, screen)
        }

        /// Takes the top screen off; with the last one the login is cancelled.
        func pop() throws {
            guard let top = screens.last else { return }
            try remove(top)
            if screens.isEmpty { finish(.cancelled) }
        }

        /// Takes `screen` off the stack: its timers stop, its dismiss callback runs.
        func remove(_ screen: Screen) throws {
            if let i = screens.firstIndex(where: { $0 === screen }) { screens.remove(at: i) }
            for (id, t) in timers where t.screen === screen {
                t.cancel()
                timers[id] = nil
            }
            if let close = screen.onClose { _ = try interpreter.call(.lambda(close), []) }
        }

        /// Fetches each async component and puts it in place of its target's skeleton.
        private func fetchComponents(_ payload: Payload, _ screen: Screen, _ ctx: BloksContext) throws {
            for q in payload.componentQueries {
                guard let target = q.target else { continue }
                guard case .string(let appId) = try q.appId.map({ try interpreter.run(try Self.parse($0), ctx) }) ?? .null else { continue }
                let params = try q.params.map { try interpreter.run(try Self.parse($0), ctx) }?.map ?? RMap()
                let clientParams = try q.clientParams.map { try interpreter.run(try Self.parse($0), ctx) }?.map ?? RMap()
                let wrapper = RMap()
                wrapper.set(.string("params"), .map(params))
                let query = BloksJson.encode(.map(wrapper), boolsAsInts: false)
                try request("component \(appId)", { [client] in try client.component(appId, query) }, then: { [self] answer in
                    let nested = Nested(session: self, payload: answer, screen: screen, parent: ctx, clientParams: clientParams)
                    try declare(answer, nested)
                    screen.replaced[target] = [.opaque(Instance(payload: answer, ctx: nested).opaque)]
                    if let a = answer.action { _ = try interpreter.run(try Self.parse(a), nested, [.opaque(screen.opaque)]) }
                    try fetchComponents(answer, screen, nested)
                })
            }
        }

        /// An action's answer: its data and props go into the screen, then its script runs with the screen as context.
        func runAction(_ payload: Payload, _ screen: Screen?, _ props: RMap?) throws {
            let ctx = Nested(session: self, payload: payload, screen: screen, parent: screen)
            try declare(payload, ctx)
            if let screen, let props {
                for (k, v) in props.entries {
                    let key = Interpreter.javaToString(k)
                    screen.vars[payload.props[key] ?? key] = v
                }
            }
            if let a = payload.action { _ = try interpreter.run(try Self.parse(a), ctx, screen.map { [.opaque($0.opaque)] } ?? []) }
        }

        // MARK: - Actions

        /// Every action call goes through here: what was called, with what, and how it ended.
        func traced(_ screen: Screen?, _ ctx: BloksContext, _ name: String, _ args: [RV]) throws -> RV {
            let handler = Actions.table[name]
            if Self.QUIET.contains(name) {
                quiet.increment(name)
                guard let handler else { return .null }
                return try handler(ActionCall(session: self, screen: screen, ctx: ctx, name: name, args: args))
            }
            // What the user typed (an email, a code, a password) is copied around by the scripts: never shown.
            var hidden = Set<String>()
            for t in typed.values where !t.isEmpty { hidden.insert(t) }
            for t in screen?.texts.values ?? [] where !t.isEmpty { hidden.insert(t) }
            let shown = Self.SECRET_ARGS.contains(name) ? "<hidden>" : args.map { brief($0, hidden) }.joined(separator: ", ")
            guard let handler else {
                // Skipped rather than stopping the script, so what follows (a loading flag, the next screen) still runs.
                log("unsupported \(name), skipped")
                trace("call \(name)(\(shown)) UNSUPPORTED, skipped")
                return .null
            }
            let result: RV
            do {
                result = try handler(ActionCall(session: self, screen: screen, ctx: ctx, name: name, args: args))
            } catch let error where !Self.isFatal(error) {
                let (cls, message) = Self.jvm(error)
                trace("call \(name)(\(shown)) FAILED: \(cls): \(message ?? "null")")
                throw error
            }
            trace("call \(name)(\(shown)) ok -> \(Self.SECRET_RESULT.contains(name) ? "<hidden>" : brief(result, hidden))")
            return result
        }

        /// A value in a trace line: short, and with no secret in it (long strings cut, maps by their keys only).
        private func brief(_ x: RV, _ hidden: Set<String>) -> String {
            switch x {
            case .null: return "null"
            case .bool, .int, .long, .double: return Interpreter.javaToString(x)
            case .string(let s):
                // A password the scripts carry is tagged #PWD; long strings (tokens, server context) keep only their start.
                if s.contains("#PWD") || hidden.contains(s) { return "<typed>" }
                if Self.looksLikeEmail(s) { return "<email>" }
                let u = Array(s.utf16)
                if u.count > 40 { return "\"\(String(decoding: u.prefix(8), as: UTF16.self))...\"(\(u.count))" }
                return "\"\(s)\""
            case .node(let n): return "node \(n.type)"
            case .lambda: return "fn"
            case .ref: return "ref"
            case .list(let l): return "[\(l.items.count)]"
            case .map(let m):
                let keys = m.keys.prefix(8).map { Interpreter.javaToString($0) }.joined(separator: ",")
                return "{" + keys + (m.count > 8 ? ",+\(m.count - 8)" : "") + "}"
            case .opaque(let o):
                if o.object is Instance { return "payload" }
                if o.object is Screen { return "ctx" }
                return o.kind
            default: return Interpreter.kind(x)
            }
        }

        /// Kotlin `Regex("""[^@\s]+@[^@\s]+\.[^@\s]+""").containsMatchIn` (\s: Java's ASCII whitespace).
        static func looksLikeEmail(_ s: String) -> Bool {
            let u = Array(s.utf16)
            func ok(_ c: UInt16) -> Bool { c != 0x40 && !(c == 0x20 || (c >= 0x09 && c <= 0x0D)) }
            for (p, c) in u.enumerated() where c == 0x40 {
                guard p > 0, ok(u[p - 1]) else { continue }
                var end = p + 1
                while end < u.count, ok(u[end]) { end += 1 }
                let seg = u[(p + 1)..<end]
                // Some '.' with at least one character before it and one after it in the run.
                for (i, ch) in seg.enumerated() where ch == 0x2E && i >= 1 && i <= seg.count - 2 { return true }
            }
            return false
        }

        public func text(_ screen: Screen?, _ node: Node) -> String {
            if let t = screen?.texts[node] { return t }
            if case .string(let s) = node.runtimeAttr(Self.INPUT_TEXT) { return s }
            return ""
        }

        /// The node with component id `id` in a screen's tree, tree actions included.
        func find(_ screen: Screen, _ node: Node, _ id: String) -> Node? {
            walk(screen, node) { n in
                let v = n.runtimeAttr(Self.ID)
                return !v.isNull && Interpreter.javaToString(v) == id
            }
        }

        /// The node whose children hold the one with component id `id`.
        func parentOf(_ screen: Screen, _ node: Node, _ id: String) -> Node? {
            walk(screen, node) { n in
                screen.childrenOf(n).contains { c in
                    guard case .node(let k) = c else { return false }
                    let v = k.runtimeAttr(Self.ID)
                    return !v.isNull && Interpreter.javaToString(v) == id
                }
            }
        }

        private func walk(_ screen: Screen, _ node: Node, _ test: (Node) -> Bool) -> Node? {
            if test(node) { return node }
            let primary = Self.primaryChildren(node.type)
            // The children the screen shows now, then every other attribute (Kotlin: `node.attrs.filter`, a
            // LinkedHashMap, so payload attribute order).
            var values: [RV] = [.list(RList(screen.childrenOf(node)))]
            for k in node.attrs.keys where k != primary { values.append(node.runtimeAttr(k)) }
            for value in values {
                let items = value.list?.items ?? [value]
                for item in items {
                    switch item {
                    case .node(let n):
                        if let hit = walk(screen, n, test) { return hit }
                    case .opaque(let o):
                        if let inst = o.object as? Instance, let tree = inst.payload.tree, let hit = walk(screen, tree, test) { return hit }
                    default: break
                    }
                }
            }
            return nil
        }

        /// Where a component keeps the children tree actions edit.
        static func primaryChildren(_ type: Int) -> Int {
            switch type {
            case 13327: return 35
            case 13708: return 41
            case UiBuilder.SCREEN, UiBuilder.SCREEN_QUERY: return 36
            case 16444: return 42
            default: return 32
            }
        }

        /// Calls whose arguments are a password, a code or a token.
        private static let SECRET_ARGS: Set<String> = [
            "bk.mt.action.DeliverOidcAuthCode", "bk.fx.action.CompleteMetaLogin", "bk.action.mwa.CompleteFRLLoginWithCallback",
            "bk.action.mma.CompleteTokenExchangeV2", "bk.action.textinput.SetTextV2", "bk.action.text_input.AppendText",
            "bk.action.text_input.InsertTextAtCursor",
        ]
        private static let SECRET_RESULT: Set<String> = ["bk.action.textinput.GetText", "bk.action.textinput.GetSensitiveText", "bk.action.text.GetText"]

        /// Logging, metrics and plain reads, run by the hundred: counted, not listed.
        static let QUIET: Set<String> = LOGGING.union([
            "bk.action.bloks.GetVariable2", "bk.action.bloks.GetVariableWithScope", "bk.action.core.GetTemplateArg",
            "bk.action.bloks.GetScript", "bk.action.tree.Make", "bk.action.ref.Read", "bk.action.bloks.GetParameter",
            "bk.action.mwa.IsDarkModeEnabled",
        ])

        // MARK: - Errors as the JVM names them

        /// A script's expression; Kotlin Lispy fails with IllegalArgumentException (`require`) when it cannot parse.
        static func parse(_ s: Script) throws -> Expr {
            do { return try s.expr() } catch let f as Failure { throw JvmException(cls: "IllegalArgumentException", message: f.message) }
        }

        /// (simple class name, message) of an error as Kotlin would see it.
        static func jvm(_ error: Error) -> (String, String?) {
            switch error {
            case let f as Failure: return ("BloksException", f.message)
            case let j as JvmException: return (j.cls, j.message)
            case let r as RuntimeError:
                switch r {
                case .bloks(let m): return ("BloksException", m)
                case .java(let c), .fatal(let c): return (c, nil)
                }
            default: return (String(describing: type(of: error)), "\(error)")
            }
        }

        /// Kotlin post's report: a BloksException by its message, anything else as "Class: message".
        static func why(_ error: Error) -> String {
            let (cls, message) = jvm(error)
            return cls == "BloksException" ? (message ?? "null") : "\(cls): \(message ?? "null")"
        }

        /// Kotlin `error.message` (nullable) where only the message is shown.
        static func message(_ error: Error) -> String { jvm(error).1 ?? "null" }

        /// A JVM Error (StackOverflowError) is not an Exception: `catch (error: Exception)` lets it through untraced.
        static func isFatal(_ error: Error) -> Bool { if case RuntimeError.fatal = error { return true }; return false }
    }
}

/// Kotlin IdentityHashMap<K, V>: keys by identity, kept alive by the map.
struct IdentityMap<K: AnyObject, V> {
    private var d: [ObjectIdentifier: (K, V)] = [:]
    subscript(_ k: K) -> V? {
        get { d[ObjectIdentifier(k)]?.1 }
        set { d[ObjectIdentifier(k)] = newValue.map { (k, $0) } }
    }
    var values: [V] { d.values.map(\.1) }
    var isEmpty: Bool { d.isEmpty }
}
