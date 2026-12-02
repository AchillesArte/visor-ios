import Foundation

// Port of Actions.kt (the registry and the core actions) plus the pieces of ActionsPlatform.kt that other files share:
// LOGGING, toast, timers and animations. ActionsPlatform.swift and ActionsTree.swift register the rest.

extension Bloks {
    /// One action call: who called it (screen, context), with what, and helpers to read its arguments and call back.
    final class ActionCall {
        let session: BloksSession
        let screen: BloksSession.Screen?
        let ctx: BloksContext
        let name: String
        let args: [RV]

        init(session: BloksSession, screen: BloksSession.Screen?, ctx: BloksContext, name: String, args: [RV]) {
            self.session = session; self.screen = screen; self.ctx = ctx; self.name = name; self.args = args
        }

        /// Kotlin `args.getOrNull(i)`.
        func at(_ i: Int) -> RV { i >= 0 && i < args.count ? args[i] : .null }
        func str(_ i: Int) -> String? { at(i).string }
        func node(_ i: Int) -> Node? { at(i).node }
        /// `(at(i) as? Number)?.toDouble() ?: 0.0`.
        func num(_ i: Int) -> Double { at(i).doubleValue ?? 0 }

        /// Calls a script value (a lambda), if there is one.
        @discardableResult
        func call(_ fn: RV, _ a: RV...) throws -> RV {
            guard case .lambda = fn else { return .null }
            return try session.interpreter.call(fn, a)
        }

        var interpreter: Interpreter { session.interpreter }

        /// Kotlin `at(i) as String`: ClassCastException, or NullPointerException for null.
        func string(_ i: Int) throws -> String {
            let v = at(i)
            if case .string(let s) = v { return s }
            throw cast(v, "java.lang.String", kotlin: "kotlin.String")
        }

        /// Kotlin `node(i)!!`.
        func requireNode(_ i: Int) throws -> Node {
            guard let n = node(i) else { throw JvmException(cls: "NullPointerException", message: nil) }
            return n
        }

        /// Kotlin `x as Map<*, *>`.
        func map(_ v: RV) throws -> RMap {
            if case .map(let m) = v { return m }
            throw cast(v, "java.util.Map", kotlin: "kotlin.collections.Map<*, *>")
        }
    }

    typealias Handler = (ActionCall) throws -> RV

    /// Every Bloks action this runtime answers, by name. A name that is not here is logged, traced and skipped.
    enum Actions {
        static let table: [String: Handler] = {
            var r = Registry()
            r.core()
            r.platform()
            r.tree()
            return r.handlers
        }()
    }

    /// Where each group of actions registers its handlers.
    struct Registry {
        var handlers: [String: Handler] = [:]
        mutating func on(_ names: String..., handler: @escaping Handler) { for n in names { handlers[n] = handler } }
    }

    /// The JVM class name of a value, for cast messages.
    static func javaClassName(_ v: RV) -> String {
        let pkg = "com.macedonga.visor.core.identity.bloks."
        switch v {
        case .null: return "null"
        case .bool: return "java.lang.Boolean"
        case .int: return "java.lang.Integer"
        case .long: return "java.lang.Long"
        case .double: return "java.lang.Double"
        case .string: return "java.lang.String"
        case .list(let l):
            switch l.cls {
            case .arrayList: return "java.util.ArrayList"
            case .unmodifiable: return "java.util.Collections$UnmodifiableRandomAccessList"
            case .empty: return "java.util.Collections$EmptyList"
            case .singleton: return "java.util.Collections$SingletonList"
            }
        case .map(let m): return m.cls == .linkedHashMap ? "java.util.LinkedHashMap" : "java.util.Collections$UnmodifiableMap"
        case .lambda: return pkg + "Lambda"
        case .ref: return pkg + "Ref"
        case .node: return pkg + "Node"
        case .script: return pkg + "Script"
        case .pattern: return pkg + "PatternMark"
        case .defaultMark: return pkg + "DefaultMark"
        case .opaque(let o):
            if o.object is BloksSession.Screen { return pkg + "BloksSession$Screen" }
            if o.object is BloksSession.Instance { return pkg + "BloksSession$Instance" }
            return pkg + o.kind
        }
    }

    /// The exception a Kotlin `as` cast throws: NullPointerException for null, else ClassCastException with the JVM's
    /// module wording ("java.base of loader 'bootstrap'" for JDK classes, "unnamed module of loader 'app'" for ours).
    static func cast(_ v: RV, _ target: String, kotlin: String) -> JvmException {
        if v.isNull { return JvmException(cls: "NullPointerException", message: "null cannot be cast to non-null type \(kotlin)") }
        let from = javaClassName(v)
        func module(_ c: String) -> String { c.hasPrefix("java.") ? "module java.base of loader 'bootstrap'" : "unnamed module of loader 'app'" }
        let tail = module(from) == module(target)
            ? "\(from) and \(target) are in \(module(from))"
            : "\(from) is in \(module(from)); \(target) is in \(module(target))"
        return JvmException(cls: "ClassCastException", message: "class \(from) cannot be cast to class \(target) (\(tail))")
    }
}

// MARK: - Core actions: state, scripts, payloads, inputs, the server, dialogs, how the login ends

extension Bloks.Registry {
    typealias RV = Bloks.RV
    typealias BloksSession = Bloks.BloksSession

    mutating func core() {
        on("bk.action.bloks.GetVariable2", "bk.action.bloks.GetVariableWithScope") { c in c.session.variable(c.screen, try c.string(0)) }
        on("bk.action.bloks.WriteLocalState") { c in
            let id = try c.string(0)
            if let key = c.screen?.globalKeys[id] { c.session.globals[key] = c.at(1) } else { c.screen?.vars[id] = c.at(1) }
            return .null
        }
        on("bk.action.bloks.WriteGlobalConsistencyStore") { c in
            c.session.globals[try c.string(0)] = c.at(1)
            return .null
        }
        on("bk.action.bloks.UpdateGlobalConsistencyStore") { c in
            let key = try c.string(0)
            c.session.globals[key] = try c.call(c.at(1), c.session.globals[key] ?? .null)
            return .null
        }
        on("bk.action.bloks.GetScript") { c in .lambda(try c.ctx.script(try c.string(0))) }
        on("bk.action.bloks.GetParameter") { c in c.screen?.params.get(c.at(0)) ?? .null }
        on("bk.action.bloks.asynccomponents.GetClientParamV2") { c in
            (c.ctx as? BloksSession.Nested)?.clientParam(Bloks.Interpreter.javaToString(c.at(0))) ?? .null
        }
        on("bk.action.core.GetTemplateArg") { c in
            let n = try c.string(0)
            guard let nested = c.ctx as? BloksSession.Nested else { return .null }
            let v = nested.templateArg(n)
            return v.isNull ? nested.templateArg(n.hasPrefix("_") ? String(n.dropFirst()) : n) : v
        }
        on("bk.action.bloks.GetPayload") { c in .opaque(try c.instance(try c.string(0), c.at(1).map).opaque) }
        on("bk.action.bloks.ParseHoistedPayload") { c in .opaque(try c.instance(try c.string(0), nil).opaque) }
        on("bk.action.bloks.ParseEmbedded") { c in
            let text = try c.string(0)
            guard let json = try KJson.parse(text).object else { throw JvmException(cls: "ClassCastException", message: nil) }
            // Either a whole Bloks answer, or {"payload": "<the answer as a string>"}.
            let payload: Bloks.Payload
            if json["layout"] != nil {
                payload = try Bloks.Payload.of(json)
            } else {
                guard let inner = json["payload"]?.content else { throw JvmException(cls: "NullPointerException", message: nil) }
                payload = try Bloks.Payload.parse(inner)
            }
            let nested = BloksSession.Nested(session: c.session, payload: payload, screen: c.screen, parent: c.ctx)
            try c.session.declare(payload, nested)
            return .opaque(BloksSession.Instance(payload: payload, ctx: nested).opaque)
        }
        on("bk.action.template.Make") { c in
            let t = c.at(0)
            let payload: Bloks.Payload
            let source: String
            if case .opaque(let o) = t, let inst = o.object as? BloksSession.Instance {
                payload = inst.payload
                source = "\(ObjectIdentifier(inst.payload).hashValue)"
            } else if case .string(let id) = t {
                if let e = c.lookup({ $0.embedded[id] }) {
                    payload = e
                } else if let tree = c.lookup({ $0.templates[id] }), let cur = c.current {
                    payload = cur.withTree(tree)
                } else {
                    throw Bloks.RuntimeError.bloks("no template \(id)")
                }
                source = "\(c.current.map { ObjectIdentifier($0).hashValue } ?? 0):\(id)"
            } else {
                throw Bloks.RuntimeError.bloks("template \(Bloks.Interpreter.kind(t))")
            }
            let templateArgs = c.at(1).map ?? Bloks.RMap()
            // Keyed by the template's source: a template from the table is rebuilt into a new payload on every call.
            let key = "template:\(source):\(Bloks.Interpreter.javaToString(c.at(2)))"
            let nested: BloksSession.Nested
            if let s = c.screen {
                if let n = s.instances[key] { nested = n } else {
                    nested = BloksSession.Nested(session: c.session, payload: payload, screen: s, parent: c.ctx, templateArgs: templateArgs)
                    s.instances[key] = nested
                }
            } else {
                nested = BloksSession.Nested(session: c.session, payload: payload, screen: nil, parent: c.ctx, templateArgs: templateArgs)
            }
            nested.templateArgs = templateArgs
            try c.session.declare(payload, nested)
            return .opaque(BloksSession.Instance(payload: nested.payload, ctx: nested).opaque)
        }
        on("bk.action.bloks.GetValue") { c in
            let id = try c.string(0)
            guard let script = c.lookup({ $0.values[id] }) else { throw Bloks.RuntimeError.bloks("Value for referenced id \(id) not found!") }
            guard let s = c.screen else { return try c.interpreter.run(try BloksSession.parse(script), c.ctx) }
            if let v = s.values[id] { return v }
            let v = try c.interpreter.run(try BloksSession.parse(script), c.ctx)
            s.values[id] = v
            return v
        }
        on("bk.action.const.Get") { c in
            guard case .string(let k) = c.at(0) else { return .null }
            return c.lookup({ $0.constants[k].map(RV.init) }) ?? .null
        }
        on("bk.action.bloks.WithScope") { c in try c.call(c.at(0)) }
        on("bk.action.bloks.Reduce") { _ in .null }
        on("bk.action.tree.Make") { c in
            var keys: [Int] = []
            var values: [Int: RV] = [:]
            var i = 1
            while i + 1 < c.args.count {
                let k = Int(try Bloks.Interpreter.int(c.args[i]))
                if values[k] == nil { keys.append(k) }
                values[k] = c.args[i + 1]
                i += 2
            }
            return .node(Bloks.Node.runtime(type: Int(try Bloks.Interpreter.int(c.at(0))), keys: javaIntHashMapOrder(keys), values: values))
        }
        on("bk.action.ref.Make") { c in .ref(Bloks.Ref(c.at(0))) }
        on("bk.action.ref.Read") { c in
            if case .ref(let r) = c.at(0) { return r.value }
            return .null
        }
        on("bk.action.ref.Write") { c in
            if case .ref(let r) = c.at(0) { r.value = c.at(1) }
            return .null
        }
        on("bk.action.context.Get") { c in c.screen.map { .opaque($0.opaque) } ?? .null }
        // A callback object holds its lambda and the scope it was made in; a lambda already carries its context.
        on("bk.action.callback.Make", "bk.action.callback.MakeWithScopeOnly") { c in c.at(0) }
        on("bk.action.callback.Apply") { c in
            let f = c.at(0)
            if f.isNull { return .null }
            return try c.interpreter.call(f, Array(c.args.dropFirst()))
        }

        // ---- Text inputs ----
        on("bk.action.textinput.GetText") { c in
            guard let n = c.node(0) else { return .null }
            if case .bool(true) = n.runtimeAttr(BloksSession.INPUT_SENSITIVE) { return .null }
            return .string(c.session.text(c.screen, n))
        }
        on("bk.action.textinput.GetSensitiveText") { c in c.node(0).map { .string(c.session.text(c.screen, $0)) } ?? .null }
        on("bk.action.textinput.SetTextV2") { c in
            if let n = c.node(0) { c.screen?.texts[n] = c.at(1).isNull ? "" : Bloks.Interpreter.javaToString(c.at(1)) }
            return .null
        }
        on("bk.action.text_input.ClearText") { c in
            if let n = c.node(0) { c.screen?.texts[n] = "" }
            return .null
        }
        on("bk.action.text_input.AppendText", "bk.action.text_input.InsertTextAtCursor") { c in
            if let n = c.node(0) {
                let add = c.at(1).isNull ? "" : Bloks.Interpreter.javaToString(c.at(1))
                c.screen?.texts[n] = c.session.text(c.screen, n) + add
            }
            return .null
        }
        on("bk.action.text_input.KeyboardEventBackspace") { c in
            if let n = c.node(0), c.screen != nil {
                let drop = max(0, Int(javaD2I(c.num(1))))
                let u = Array(c.session.text(c.screen, n).utf16)
                c.screen?.texts[n] = String(decoding: u.dropLast(min(drop, u.count)), as: UTF16.self)
            }
            return .null
        }
        // The cursor of a field Visor draws stays at the end of its text.
        on("bk.action.textinput.GetSelectionStart", "bk.action.textinput.GetSelectionEnd") { c in
            c.node(0).map { .int(Int32(c.session.text(c.screen, $0).utf16.count)) } ?? .null
        }
        on("bk.action.bloks.DismissKeyboard", "bk.action.bloks.ClearFocus") { _ in .null }
        on("bk.action.bloks.ShowKeyboard", "bk.action.bloks.RequestFocus") { c in .bool(c.node(0) != nil) }

        // ---- The server ----
        on("bk.action.bloks.AsyncActionWithDataManifestV2") { c in
            let appId = try c.string(0)
            let callbacks = c.node(2)
            var props: Bloks.RMap?
            if let cb = callbacks?.runtimeAttr(40), case .lambda = cb { props = try c.interpreter.call(cb, []).map }
            let onError = callbacks?.runtimeAttr(35)
            let s = c.screen
            let session = c.session
            let params = c.at(1)
            var failed: ((Error) throws -> Void)?
            if let onError, case .lambda = onError { failed = { _ in try c.call(onError, s.map { .opaque($0.opaque) } ?? .null) } }
            // With no error callback, the request's own error dialog shows.
            try session.request("action \(appId)", { try session.client.action(appId, Bloks.flat(params)) }, then: { payload in
                try session.runAction(payload, s, props)
                try c.call(callbacks?.runtimeAttr(36) ?? .null, .null, s.map { .opaque($0.opaque) } ?? .null)
            }, failed: failed)
            return .null
        }
        // The first version sends its params as `{k:v,}`, not JSON, and calls back with plain lambdas.
        on("bk.action.bloks.AsyncActionWithDataManifest") { c in
            let appId = try c.string(0)
            let params = "{" + (c.at(1).map?.entries ?? []).map {
                "\(Bloks.Interpreter.javaToString($0.0)):\(Bloks.Interpreter.javaToString($0.1)),"
            }.joined() + "}"
            let success = c.at(2)
            let failure = c.at(3)
            let s = c.screen
            let session = c.session
            var failed: ((Error) throws -> Void)?
            if case .lambda = failure { failed = { _ in try c.call(failure) } }
            try session.request("action \(appId)", { try session.client.action(appId, params) }, then: { payload in
                try session.runAction(payload, s, nil)
                try c.call(success, .null, s.map { .opaque($0.opaque) } ?? .null)
            }, failed: failed)
            return .null
        }
        on("bk.action.bloks.FetchAsyncComponents", "bk.action.bloks.ClearCachedAsyncComponents", "bk.action.bloks.InvalidateCachedAsyncComponents",
           "bk.action.AsyncComponentCacheWrite", "bk.action.bloks.MarkerAnnotateAsyncComponentResponse", "bk.action.bloks.pando.PublishGraphQLJSON") { _ in .null }
        on("bk.action.bloks.ReadPandoField") { c in
            if case .map(let m) = c.at(0), let v = m.get(c.at(1)), !v.isNull { return v }
            throw Bloks.RuntimeError.bloks("ReadPandoField on \(Bloks.Interpreter.kind(c.at(0)))")
        }

        // ---- Dialogs and toasts ----
        on("bk.action.dialog.OpenDialog") { c in
            let d = try c.requireNode(0)
            func button(_ attr: Int) -> (String?, Bloks.Lambda?)? {
                guard let b = d.runtimeAttr(attr).node else { return nil }
                let label = b.runtimeAttr(36)
                return (label.isNull ? nil : Bloks.Interpreter.javaToString(label), b.runtimeAttr(35).lambda)
            }
            c.session.dialog = BloksSession.Dialog(title: d.runtimeAttr(40).string, message: d.runtimeAttr(35).string,
                                                   buttons: [button(38), button(44), button(36)].compactMap { $0 })
            return .null
        }
        on("bk.action.toast.ShowToastV2") { c in
            var text: String?
            if case .opaque(let o) = c.at(0), let inst = o.object as? BloksSession.Instance { text = try c.words(inst) }
            let millis = c.node(1)?.runtimeAttr(35).longValue ?? 4000
            return c.toast(text, millis)
        }
        on("bk.action.toast.DismissToast") { c in
            c.session.toast = nil
            return .null
        }

        // ---- How the login ends ----
        on("bk.mt.action.DeliverOidcAuthCode") { c in
            c.session.log("server delivered an OIDC code")
            c.session.finish(.code(try c.string(0)))
            return .null
        }
        on("bk.fx.action.CompleteMetaLogin", "bk.action.mwa.CompleteFRLLoginWithCallback") { c in
            c.session.log("server completed the login (\(c.name))")
            c.session.finish(.token(try c.string(0)))
            return .null
        }
        on("bk.action.mma.CompleteTokenExchangeV2") { c in
            let n = try c.requireNode(0)
            let raw = n.runtimeAttr(41)
            guard case .string(let json) = raw else { throw Bloks.cast(raw, "java.lang.String", kotlin: "kotlin.String") }
            let auth = try c.map(try Bloks.BloksJson.decode(json))
            c.session.log("server completed the login (token exchange v2)")
            let token = auth.get(.string("access_token")) ?? .null
            guard case .string(let t) = token else { throw Bloks.cast(token, "java.lang.String", kotlin: "kotlin.String") }
            c.session.finish(.token(t))
            try c.call(c.at(1))
            return .null
        }
    }
}

extension Bloks.ActionCall {
    /// The payload of the answer or embedded payload the call runs in, else the screen's.
    var current: Bloks.Payload? { (ctx as? Bloks.BloksSession.Nested)?.payload ?? screen?.payload }

    /// `pick` from the current payload, then from the screen's.
    func lookup<T>(_ pick: (Bloks.Payload) -> T?) -> T? {
        if let c = current, let v = pick(c) { return v }
        if let p = screen?.payload { return pick(p) }
        return nil
    }

    /// An embedded payload of the current answer or screen, made ready to draw, its variables declared.
    func instance(_ id: String, _ vars: Bloks.RMap?) throws -> Bloks.BloksSession.Instance {
        guard let embedded = lookup({ $0.embedded[id] }) else { throw Bloks.RuntimeError.bloks("no embedded payload \(id)") }
        let nested: Bloks.BloksSession.Nested
        if let s = screen {
            if let n = s.instances["payload:\(id)"] { nested = n } else {
                nested = Bloks.BloksSession.Nested(session: session, payload: embedded, screen: s, parent: ctx)
                s.instances["payload:\(id)"] = nested
            }
        } else {
            nested = Bloks.BloksSession.Nested(session: session, payload: embedded, screen: nil, parent: ctx)
        }
        try session.declare(embedded, nested)
        if let vars, let s = screen {
            for (k, v) in vars.entries {
                let key = Bloks.Interpreter.javaToString(k)
                if s.vars[key] == nil { s.vars[key] = v }
            }
        }
        return Bloks.BloksSession.Instance(payload: embedded, ctx: nested)
    }

    /// The words of an embedded payload (a toast, a tooltip), as they would read on screen.
    func words(_ instance: Bloks.BloksSession.Instance) throws -> String? {
        guard let tree = instance.payload.tree, let s = screen else { return nil }
        let ui = try Bloks.UiBuilder(session: session, screen: s).build(tree, instance.ctx)
        return Bloks.Flat.of(ui).items.compactMap { item -> String? in
            switch item {
            case .heading(let t): return t
            case .paragraph: return item.paragraphText
            case .button(let label, _, _, _): return label
            case .field: return nil
            }
        }.joined(separator: " ")
    }

    func toast(_ text: String?, _ millis: Int64) -> Bloks.RV {
        if let text, !kotlinTrim(text).isEmpty {
            session.toast = text
            session.toastMillis = millis
            session.toastCount &+= 1
        }
        return .null
    }

    /// Kotlin ActionCall.schedule: the timer fires on the queue (one hop to post, as Kotlin's thread.schedule then post).
    func schedule(_ timer: Bloks.BloksTimer) throws {
        let s = session
        timer.future = try s.scheduler.schedule(afterMillis: timer.interval) { [self] in
            s.post {
                if timer.cancelled || timer.stopped { return }
                // A timer of a screen that has gone ticks no more.
                if let ts = timer.screen, !s.screens.contains(where: { $0 === ts }) {
                    if s.timers[timer.id] === timer { s.timers[timer.id] = nil }
                    return
                }
                try call(timer.callback, .string(timer.id), timer.screen.map { .opaque($0.opaque) } ?? .null)
                if timer.repeat && !timer.cancelled && !timer.stopped {
                    try schedule(timer)
                } else if !timer.repeat, s.timers[timer.id] === timer {
                    s.timers[timer.id] = nil
                }
            }
        }
    }

    /// Its last value, its update callback once, then its end listeners: `(animation, cancelled, ctx)`, or one arg for linear.
    func finish(_ animation: Bloks.Animation) throws {
        if animation.done { return }
        animation.done = true
        if let v = animation as? Bloks.ValueAnimation {
            v.value = v.to
            try call(v.onUpdate, .opaque(v.opaque))
        } else if let set = animation as? Bloks.AnimationSet {
            for child in set.children { try finish(child) }
        }
        for listener in animation.listeners {
            if let v = animation as? Bloks.ValueAnimation, v.linear {
                try call(listener, .opaque(v.opaque))
            } else {
                try call(listener, .opaque(animation.opaque), .bool(false), screen.map { .opaque($0.opaque) } ?? .null)
            }
        }
    }
}

extension Bloks {
    /// A timer of a screen: ticks `cb(id, ctx)` every interval, or once.
    final class BloksTimer {
        let id: String
        let interval: Int64
        let `repeat`: Bool
        let callback: RV
        let screen: BloksSession.Screen?
        var future: BloksCancellable?
        var stopped = false
        var cancelled = false
        private(set) lazy var opaque = Opaque(kind: "Timer", object: self)
        init(id: String, interval: Int64, repeat: Bool, callback: RV, screen: BloksSession.Screen?) {
            self.id = id; self.interval = interval; self.repeat = `repeat`; self.callback = callback; self.screen = screen
        }
        func cancel() {
            cancelled = true
            future?.cancel()
        }
    }

    /// An animation, run to its end the moment it starts.
    class Animation {
        var listeners: [RV] = []
        var done = false
        private(set) lazy var opaque = Opaque(kind: String(describing: type(of: self)), object: self)
    }

    final class ValueAnimation: Animation {
        let onUpdate: RV
        var to: RV
        let seconds: Double
        let linear: Bool
        var value: RV
        init(onUpdate: RV, onEnd: RV, from: RV, to: RV, seconds: Double, linear: Bool) {
            self.onUpdate = onUpdate; self.to = to; self.seconds = seconds; self.linear = linear; self.value = from
            super.init()
            if !onEnd.isNull { listeners.append(onEnd) }
        }
    }

    final class AnimationSet: Animation {
        let children: [Animation]
        init(children: [Animation]) { self.children = children; super.init() }
    }

    /// A Lispy map as JSON, every key and value through String.valueOf (Kotlin `associate`: a later equal key wins
    /// but keeps the first one's place).
    static func flat(_ map: RV) -> String {
        guard case .map(let m) = map else { return "{}" }
        let out = RMap()
        for (k, v) in m.entries { out.set(.string(Interpreter.javaToString(k)), .string(Interpreter.javaToString(v))) }
        return BloksJson.encode(.map(out), boolsAsInts: false)
    }
}

extension Bloks.Node {
    /// A node built by a script (`tree.Make`): attributes are runtime values already. `keys` in java.util.HashMap
    /// iteration order, which is what `node.attrs` walks see.
    static func runtime(type: Int, keys: [Int], values: [Int: Bloks.RV]) -> Bloks.Node {
        var attrs = Bloks.IntMap<Bloks.Value>()
        for k in keys { attrs[k] = .null }
        let n = Bloks.Node(type: type, attrs: attrs)
        for k in keys { n.runtimeCache[k] = values[k] ?? .null }
        return n
    }
}

/// Iteration order of a java.util.HashMap<Int, V> filled by put in `keys` order: bucket = spread Integer hash.
func javaIntHashMapOrder(_ keys: [Int]) -> [Int] {
    var cap = 16, threshold = 12
    var table = [[Int]](repeating: [], count: cap)
    func index(_ k: Int, _ cap: Int) -> Int {
        let h = Int32(truncatingIfNeeded: k)
        let spread = h ^ Int32(bitPattern: UInt32(bitPattern: h) >> 16)
        return Int(UInt32(bitPattern: spread)) & (cap - 1)
    }
    var count = 0
    for k in keys {
        table[index(k, cap)].append(k)
        count += 1
        if count > threshold {
            cap *= 2; threshold = cap * 3 / 4
            var fresh = [[Int]](repeating: [], count: cap)
            for chain in table { for x in chain { fresh[index(x, cap)].append(x) } }
            table = fresh
        }
    }
    return table.flatMap { $0 }
}

/// Logging, metrics and tracing calls: no-ops, counted in the trace rather than listed.
let LOGGING: Set<String> = [
    "bk.action.logging.LogEvent", "bk.action.qpl.MarkerStartV2", "bk.action.qpl.MarkerAnnotate", "bk.action.qpl.MarkerPoint",
    "bk.action.qpl.MarkerEndV2", "bk.action.qpl.MarkerDrop", "bk.action.qpl.userflow.StartFlowV2", "bk.action.qpl.userflow.AnnotateV2",
    "bk.action.qpl.userflow.MarkPointV2", "bk.action.qpl.userflow.MarkErrorV2", "bk.action.qpl.userflow.EndFlowSuccessV2",
    "bk.action.qpl.userflow.EndFlowFailureV2", "bk.action.qpl.userflow.EndFlowCancelV2", "bk.action.trace.BeginSection",
    "bk.action.trace.EndSection", "bk.action.ttrc.AddAnnotation", "bk.action.ttrc.AddPoint", "bk.action.ttrc.AddPointV2",
    "bk.action.ttrc.AddQuery", "bk.action.ttrc.AddStep", "bk.action.ttrc.CachedContentDisplayed", "bk.action.ttrc.CompleteStep",
    "bk.action.ttrc.InteractionFailed", "bk.action.ttrc.MarkerStart", "bk.action.ttrc.NetworkContentDisplayed",
    "bk.action.ttrc.SurfaceLeft", "bk.action.accessibility.SetFocus", "bk.action.accessibility.Announcement",
]
