import Foundation

// Port of BloksUi.kt: walks a screen's component tree (Meta AI 294 ids) into boxes, text and inputs.

extension Bloks {
    /// What Flat reads of a node's look: its fill, its alpha, and whether it is hidden.
    public struct Style {
        public let background: Int64?
        public let alpha: Float
        public let invisible: Bool
    }

    public final class Event {
        public let handler: Lambda
        public let args: [RV]
        init(handler: Lambda, args: [RV]) { self.handler = handler; self.args = args }
    }

    public class Ui {
        public let style: Style
        init(style: Style) { self.style = style }
    }

    public final class Box: Ui {
        public let children: [Ui]
        public let onClick: Event?
        public let enabled: Bool
        init(style: Style, children: [Ui], onClick: Event?, enabled: Bool) {
            self.children = children; self.onClick = onClick; self.enabled = enabled
            super.init(style: style)
        }
    }

    public final class Span {
        public let text: String
        public let sizeSp: Float?
        public let color: Int64?
        public let onClick: Event?
        init(text: String, sizeSp: Float?, color: Int64?, onClick: Event?) {
            self.text = text; self.sizeSp = sizeSp; self.color = color; self.onClick = onClick
        }
    }

    public final class Text: Ui {
        public let spans: [Span]
        public let onClick: Event?
        public var text: String { spans.map(\.text).joined() }
        init(style: Style, spans: [Span], onClick: Event?) {
            self.spans = spans; self.onClick = onClick
            super.init(style: style)
        }
    }

    public final class Input: Ui {
        public let node: Node
        public let text: String
        public let hint: String
        /// What the field is, from its accessibility extension ("Mobile number or email").
        public let label: String
        public let keyboard: String?
        public let secret: Bool
        public let maxLength: Int32
        public let enabled: Bool
        public let onChange: Event?
        public let onSubmit: Event?
        public let onFocus: Event?
        public let onBlur: Event?
        init(style: Style, node: Node, text: String, hint: String, label: String, keyboard: String?, secret: Bool,
             maxLength: Int32, enabled: Bool, onChange: Event?, onSubmit: Event?, onFocus: Event?, onBlur: Event?) {
            self.node = node; self.text = text; self.hint = hint; self.label = label; self.keyboard = keyboard
            self.secret = secret; self.maxLength = maxLength; self.enabled = enabled
            self.onChange = onChange; self.onSubmit = onSubmit; self.onFocus = onFocus; self.onBlur = onBlur
            super.init(style: style)
        }
    }

    /// Resolved attributes of a node (Kotlin `Map<Int, Any?>`): an absent key reads as null.
    struct Attrs {
        var m: [Int: RV] = [:]
        subscript(_ k: Int) -> RV { m[k] ?? .null }
    }

    /// A style node: Kotlin builds `Node(it.type, resolve(it, ctx))`, so only its type and attribute values matter.
    struct StyleNode {
        let type: Int
        let a: Attrs
    }

    final class UiBuilder {
        static let SCREEN = 14093, SCREEN_QUERY = 16675, FLEXBOX = 13320, COLLECTION = 13317, RICH_TEXT = 13329
        static let PLAIN_TEXT = 13335, INPUT = 13336, IMAGE = 13323, SPINNER = 23990, SPINNER_V1 = 15728, GLIMMER = 15778
        static let DECORATION = 13314, SPAN_GROUP = 16887, SPAN = 16880, LEGACY_SPAN = 13339, FONT = 16870, COLOR = 16875
        static let LINK = 16873, LIFECYCLE = 13914, RENDER_LIFECYCLE = 16529, TRANSFORMS = 13688, ACCESSIBILITY = 14001
        static let ACCESSIBILITY_LEGACY = 13313
        /// A fragment: its children stand in its place.
        static let FRAGMENT = 13346

        private let session: BloksSession
        private let screen: BloksSession.Screen
        /// True when a lifecycle script ran during the walk: state may have changed, so walk again.
        private(set) var ranLifecycle = false

        init(session: BloksSession, screen: BloksSession.Screen) { self.session = session; self.screen = screen }

        func build(_ node: Node, _ ctx: BloksContext) throws -> Ui? {
            let a = resolve(node, ctx)
            try runLifecycle(node, a, ctx)
            if case .string("gone") = a[49] { return nil }
            let style = self.style(node, a)
            switch node.type {
            case Self.SCREEN:
                return Box(style: style, children: [try child(a[40], ctx), try child(a[36], ctx)].compactMap { $0 }, onClick: nil, enabled: true)
            case Self.SCREEN_QUERY:
                return try child(a[36], ctx)
            case Self.FLEXBOX:
                return Box(style: style, children: try children(node, a[32], ctx), onClick: try event(a[45], ctx, node), enabled: !isFalse(a[40]))
            case Self.COLLECTION:
                return Box(style: style, children: try children(node, a[32], ctx), onClick: nil, enabled: true)
            case Self.RICH_TEXT:
                return Text(style: style, spans: try spans(node, a, ctx), onClick: try event(a[41], ctx, node))
            case Self.PLAIN_TEXT:
                let color = a[48].node.flatMap(color) ?? hex(a[43])
                return Text(style: style, spans: [Span(text: str(a[41]), sizeSp: Self.dim(a[45]), color: color, onClick: nil)],
                            onClick: try event(a[40], ctx, node))
            case Self.INPUT:
                let keyboard = a[56].string
                return Input(style: style, node: node, text: session.text(screen, node), hint: str(a[36]), label: label(a, ctx),
                             keyboard: keyboard,
                             secret: isTrue(a[BloksSession.INPUT_SENSITIVE]) || keyboard == "password" || keyboard == "passcode",
                             maxLength: a[40].isNumber ? a[40].intValue! : -1,
                             enabled: !isFalse(a[74]),
                             onChange: try event(a[48], ctx, node), onSubmit: try event(a[46], ctx, node),
                             onFocus: try event(a[42], ctx, node), onBlur: try event(a[45], ctx, node))
            case Self.IMAGE, Self.SPINNER, Self.SPINNER_V1, Self.GLIMMER:
                return nil
            default:
                let kids = try children(node, a[32], ctx)
                if kids.isEmpty { unknown(node.type); return nil }
                return Box(style: style, children: kids, onClick: nil, enabled: true)
            }
        }

        private func child(_ value: RV, _ ctx: BloksContext) throws -> Ui? {
            switch value {
            case .node(let n): return try build(n, ctx)
            case .opaque(let o):
                guard let inst = o.object as? BloksSession.Instance else { return nil }
                return try inst.payload.tree.flatMap { try build($0, inst.ctx) }
            case .list(let l): return try l.items.first.flatMap { try child($0, ctx) }
            default: return nil
            }
        }

        private func children(_ node: Node, _ value: RV, _ ctx: BloksContext) throws -> [Ui] {
            var out: [Ui] = []
            for item in screen.childrenOf(node, value) {
                if case .node(let n) = item, n.type == Self.FRAGMENT {
                    for k in n.runtimeAttr(32).list?.items ?? [] { if let u = try child(k, ctx) { out.append(u) } }
                } else if let u = try child(item, ctx) {
                    out.append(u)
                }
            }
            return out
        }

        /// The node's attributes with its bindings (attribute 135: `[key, script, ...]`) evaluated in its context.
        private func resolve(_ node: Node, _ ctx: BloksContext) -> Attrs {
            var out = Attrs()
            for k in node.attrs.keys { out.m[k] = node.runtimeAttr(k) }
            if let bindings = node.runtimeAttr(135).list {
                let b = bindings.items
                var i = 0
                while i + 1 < b.count {
                    // Kotlin: `key.length == 1` counts UTF-16 units; `key[0].code` is that unit.
                    if case .string(let key) = b[i], key.utf16.count == 1, case .script(let script) = b[i + 1] {
                        let code = Int(key.utf16.first!)
                        do {
                            out.m[code] = try session.interpreter.run(try script.expr(), ctx)
                        } catch {
                            trace("binding \(code) of \(node.type) failed: \(BloksSession.message(error))")
                        }
                    }
                    i += 2
                }
            }
            if let set = screen.attrs[node] { for (k, v) in set { out.m[k] = v } }
            return out
        }

        /// Extensions (attribute 133) that set up state: 13914 runs 41 and 42 at the first bind, 16529 runs 35.
        private func runLifecycle(_ node: Node, _ a: Attrs, _ ctx: BloksContext) throws {
            guard let extensions = a[133].list else { return }
            for case .node(let ext) in extensions.items {
                let scripts: [RV]
                switch ext.type {
                case Self.LIFECYCLE: scripts = [ext.runtimeAttr(41), ext.runtimeAttr(42)]
                case Self.RENDER_LIFECYCLE: scripts = [ext.runtimeAttr(35)]
                default: continue
                }
                guard screen.started.insert(BloksSession.StartKey(ext, ctx)).inserted else { continue }
                for s in scripts {
                    guard let e = try event(s, ctx, node) else { continue }
                    do {
                        _ = try session.interpreter.call(.lambda(e.handler), e.args)
                        ranLifecycle = true
                    } catch {
                        trace("lifecycle of \(node.type) failed: \(BloksSession.message(error))")
                    }
                }
            }
        }

        /// A field's name: its accessibility description (14001.35, its tooltip 50) or the legacy one (13313.36).
        private func label(_ a: Attrs, _ ctx: BloksContext) -> String {
            let ext = (a[133].list?.items ?? []).compactMap { $0.node }
            var text: RV = .null
            if let acc = ext.first(where: { $0.type == Self.ACCESSIBILITY }) {
                let r = resolve(acc, ctx)
                text = r[35].isNull ? r[50] : r[35]
            }
            if text.isNull, let legacy = ext.first(where: { $0.type == Self.ACCESSIBILITY_LEGACY }) {
                text = resolve(legacy, ctx)[36]
            }
            if text.isNull { return "" }
            return kotlinTrim(kotlinTrimEnd(kotlinTrim(Interpreter.javaToString(text))) { $0 == 0x2C })
        }

        private func event(_ value: RV, _ ctx: BloksContext, _ node: Node) throws -> Event? {
            let args: [RV] = [.node(node), .opaque(screen.opaque)]
            switch value {
            case .script(let s):
                // Kotlin's `Lambda(value.expr, ...)` forces the lazy parse here, so a bad script throws out of build()
                // and the session logs RENDER FAILED.
                return Event(handler: Lambda(body: try BloksSession.parse(s), bound: nil, ctx: ctx), args: args)
            case .lambda(let f): return Event(handler: f, args: args)
            default: return nil
            }
        }

        private func spans(_ node: Node, _ a: Attrs, _ ctx: BloksContext) throws -> [Span] {
            var out: [Span] = []
            func add(_ item: RV, _ inherited: [StyleNode]) throws {
                guard case .node(let n) = item else { return }
                let na = resolve(n, ctx)
                switch n.type {
                case Self.SPAN_GROUP:
                    let more = (na[38].list?.items ?? []).compactMap { $0.node }.map(raw)
                    for x in na[36].list?.items ?? [] { try add(x, inherited + more) }
                case Self.SPAN:
                    let own = (na[36].list?.items ?? []).compactMap { $0.node }.map { StyleNode(type: $0.type, a: resolve($0, ctx)) }
                    let styles = inherited + own
                    out.append(Span(
                        text: str(na[38]),
                        sizeSp: Self.dim(styles.last { $0.type == Self.FONT }?.a[41] ?? .null),
                        color: styles.last { $0.type == Self.COLOR }?.a[35].node.flatMap(color),
                        onClick: try styles.last { $0.type == Self.LINK }.flatMap { try event($0.a[36], ctx, node) }))
                case Self.LEGACY_SPAN:
                    out.append(Span(text: str(na[38]), sizeSp: Self.dim(na[42]), color: na[44].node.flatMap(color),
                                    onClick: try event(na[36], ctx, node)))
                default: break
                }
            }
            let list = isTrue(a[68]) ? a[69] : a[32]
            for x in list.list?.items ?? [] { try add(x, []) }
            return out.filter { !$0.text.isEmpty }
        }

        private func raw(_ n: Node) -> StyleNode {
            var a = Attrs()
            for k in n.attrs.keys { a.m[k] = n.runtimeAttr(k) }
            return StyleNode(type: n.type, a: a)
        }

        private func style(_ node: Node, _ a: Attrs) -> Style {
            let deco = a[38].node.flatMap { node.type == Self.FLEXBOX && $0.type == Self.DECORATION ? $0 : nil }
            let alpha: Float = a[141].doubleValue.map(Float.init)
                ?? (a[133].list?.items.compactMap { $0.node }.first { $0.type == Self.TRANSFORMS })
                    .flatMap { $0.runtimeAttr(141).doubleValue.map(Float.init) }
                ?? 1
            let background: Int64? = deco.flatMap { $0.runtimeAttr(35).node }.flatMap { d in
                let inner = d.runtimeAttr(35)
                return inner.node.flatMap(color) ?? hex(inner)
            }
            return Style(background: background, alpha: alpha, invisible: a[49].string == "invisible")
        }

        private func color(_ node: Node) -> Int64? {
            let dark = node.runtimeAttr(35), light = node.runtimeAttr(36)
            return hex(session.darkMode ? (dark.isNull ? light : dark) : (light.isNull ? dark : light))
        }

        /// `removePrefix("#")`, Kotlin `toLongOrNull(16)` (a sign allowed), then 8 digits as is, 6 with full alpha.
        private func hex(_ value: RV) -> Int64? {
            guard case .string(var s) = value else { return nil }
            if s.hasPrefix("#") { s.removeFirst() }
            guard let v = kotlinParseInteger(s, radix: 16) else { return nil }
            switch s.utf16.count {
            case 8: return v
            case 6: return 0xFF00_0000 | v
            default: return nil
            }
        }

        private func unknown(_ type: Int) {
            if session.undrawn.insert(type).inserted { trace("component \(type) not drawn") }
        }

        private func trace(_ line: String) { session.trace("render: " + line) }

        private func str(_ v: RV) -> String { v.isNull ? "" : Interpreter.javaToString(v) }
        private func isTrue(_ v: RV) -> Bool { if case .bool(true) = v { return true }; return false }
        private func isFalse(_ v: RV) -> Bool { if case .bool(false) = v { return true }; return false }

        /// `"16dp"`, `"16sp"`, `"16.00sp"`, a bare number: dp. Pixels at the 3x the query declares. Percentages: null.
        static func dim(_ value: RV) -> Float? {
            switch value {
            case .int(let i): return Float(i)
            case .long(let l): return Float(l)
            case .double(let d): return Float(d)
            case .string(let s):
                // Kotlin toFloatOrNull = Float.parseFloat; via Double here (double rounding: rare, checked by the vectors).
                func f(_ t: Substring) -> Float? { kotlinToDouble(String(t)).map(Float.init) }
                if s.hasSuffix("dp") { return f(s.dropLast(2)) }
                if s.hasSuffix("sp") { return f(s.dropLast(2)) }
                if s.hasSuffix("px") { return f(s.dropLast(2)).map { $0 / BloksClient.PIXEL_RATIO } }
                return f(Substring(s))
            default: return nil
            }
        }
    }
}
