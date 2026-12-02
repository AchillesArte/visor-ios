import Foundation

extension Bloks {
    /// Kotlin's LinkedHashMap<Int, V>: first-insertion order; putting an existing key keeps its place.
    public struct IntMap<V> {
        public private(set) var keys: [Int] = []
        private var values: [Int: V] = [:]

        public init() {}

        public subscript(key: Int) -> V? {
            get { values[key] }
            set {
                if let v = newValue {
                    if values.updateValue(v, forKey: key) == nil { keys.append(key) }
                } else if values.removeValue(forKey: key) != nil {
                    keys.removeAll { $0 == key }
                }
            }
        }

        public var entries: [(key: Int, value: V)] { keys.map { ($0, values[$0]!) } }
        public var count: Int { keys.count }
    }

    /// A component: its type (a UTF-16 unit past U+3000 in the payload) and its attributes by attribute id.
    public final class Node {
        public let type: Int
        public let attrs: IntMap<Value>
        /// Attributes as the interpreter has read them (Interpreter.swift `runtimeAttr`).
        var runtimeCache: [Int: RV] = [:]
        let runtimeLock = NSLock()

        public init(type: Int, attrs: IntMap<Value>) {
            self.type = type
            self.attrs = attrs
        }

        public subscript(attr: Int) -> Value? { attrs[attr] }
    }

    /// An async component: fetched on its own, its tree replaces the children of `target`.
    public struct ComponentQuery {
        public let target: String?
        public let appId: Script?
        public let params: Script?
        public let clientParams: Script?
    }

    /// A local ("ls") or global ("gs") variable the payload declares. A global in mode "p" is reset when declared.
    public struct Variable {
        public let id: String
        public let type: String
        public let initial: Value
        public let initialScript: Script?
        public let key: String?
        public let mode: String?
    }

    /// One `bloks_payload`: a screen, an action, or a payload embedded in another.
    public final class Payload {
        public let tree: Node?
        public let action: Script?
        public let variables: [Variable]
        public let scripts: KMap<Script>
        public let embedded: KMap<Payload>
        public let props: KMap<String>
        /// `values`: expressions read by `bloks.GetValue`, by id.
        public let values: KMap<Script>
        /// `ct`: constants read by `const.Get`, by name.
        public let constants: KMap<Value>
        /// `templates`: trees `template.Make` instantiates, by id.
        public let templates: KMap<Node>
        public let componentQueries: [ComponentQuery]

        public init(tree: Node?, action: Script?, variables: [Variable], scripts: KMap<Script>, embedded: KMap<Payload>,
                    props: KMap<String>, values: KMap<Script> = KMap(), constants: KMap<Value> = KMap(),
                    templates: KMap<Node> = KMap(), componentQueries: [ComponentQuery] = []) {
            self.tree = tree
            self.action = action
            self.variables = variables
            self.scripts = scripts
            self.embedded = embedded
            self.props = props
            self.values = values
            self.constants = constants
            self.templates = templates
            self.componentQueries = componentQueries
        }

        /// The same payload drawn from another root, as a bottom sheet shows the content node of its parse result.
        public func withTree(_ root: Node?) -> Payload {
            Payload(tree: root, action: nil, variables: variables, scripts: scripts, embedded: embedded, props: props,
                    values: values, constants: constants, templates: templates, componentQueries: componentQueries)
        }

        /// `{"layout":{"bloks_payload":{...}}}`, the JSON string a Bloks query answers with.
        public static func parse(_ bundle: String) throws -> Payload {
            try of(KxAccess.object(KJson.parse(bundle)))
        }

        public static func of(_ layoutHolder: KMap<KJson>) throws -> Payload {
            // Kotlin: `.jsonObject` throws on a value that is there but not an object; a missing one is the BloksException.
            guard let layout = try layoutHolder["layout"].map(KxAccess.object),
                  let p = try layout["bloks_payload"].map(KxAccess.object)
            else { throw Failure("answer has no layout.bloks_payload") }

            let tree: Node? = try p["tree"].flatMap { v in if case .node(let n) = try convert(v) { return n }; return nil }
            let action = p["action"]?.contentOrNull.map(Script.init)

            let variables: [Variable] = try (p["data"]?.array ?? []).map { v in
                guard let o = v.object else { throw Failure("variable is not an object") }
                let d = o["data"]?.object
                guard let id = o["id"]?.contentOrNull else { throw Failure("variable without id") }
                var type = ""
                if let t = o["type"] {
                    guard let c = t.content else { throw Failure("variable type is not a primitive") }
                    type = c
                }
                return Variable(
                    id: id,
                    type: type,
                    initial: try d?["initial"].map(convert) ?? .null,
                    initialScript: d?["initial_lispy"]?.contentOrNull.map(Script.init),
                    key: d?["key"]?.contentOrNull,
                    mode: d?["mode"]?.contentOrNull)
            }

            let scripts: KMap<Script> = try (p["ft"]?.object ?? KMap()).mapValues { _, v in
                guard let c = v.content else { throw Failure("script is not a primitive") }
                return Script(c)
            }

            var embedded = KMap<Payload>()
            for e in p["embedded_payloads"]?.array ?? [] {
                guard let o = e.object else { throw Failure("embedded payload is not an object") }
                guard let id = o["id"]?.contentOrNull else { throw Failure("embedded payload without id") }
                guard let inner = o["payload"]?.object else { throw Failure("embedded payload without payload") }
                embedded[id] = try of(inner)
            }

            var props = KMap<String>()
            for e in p["props"]?.array ?? [] {
                guard let o = e.object else { throw Failure("prop is not an object") }
                guard let name = o["name"]?.contentOrNull, let id = o["id"]?.contentOrNull else {
                    throw Failure("prop without name or id")
                }
                props[name] = id
            }

            var values = KMap<Script>()
            for e in p["values"]?.array ?? [] {
                guard let o = e.object, let id = o["id"]?.contentOrNull, let expression = o["expression"]?.contentOrNull else { continue }
                values[id] = Script(expression)
            }

            var constants = KMap<Value>()
            switch p["ct"] {
            case .object(let ct)?:
                constants = try ct.mapValues { _, v in try convert(v) }
            case .array(let ct)?:
                for e in ct {
                    // `(o["name"] ?: o["id"])`: a "name" that is there, even as null, hides "id".
                    guard let o = e.object, let name = (o["name"] ?? o["id"])?.contentOrNull else { continue }
                    constants[name] = try o["value"].map(convert) ?? .null
                }
            default: break
            }

            var templates = KMap<Node>()
            for (id, t) in p["templates"]?.object?.entries ?? [] {
                if case .node(let n) = try convert(t) { templates[id] = n }
            }

            var queries: [ComponentQuery] = []
            for e in p["component_queries"]?.array ?? [] {
                guard let o = e.object else { continue }
                queries.append(ComponentQuery(
                    target: o["targets"]?.object?["component"]?.contentOrNull,
                    appId: o["app_id_expr"]?.contentOrNull.map(Script.init),
                    params: o["params"]?.contentOrNull.map(Script.init),
                    clientParams: o["client_params"]?.contentOrNull.map(Script.init)))
            }

            return Payload(tree: tree, action: action, variables: variables, scripts: scripts, embedded: embedded,
                           props: props, values: values, constants: constants, templates: templates, componentQueries: queries)
        }

        /// Payload JSON to values: a one-key object keyed by one UTF-16 unit at or past U+3000 is a component.
        public static func convert(_ element: KJson) throws -> Value {
            switch element {
            case .null: return .null
            case .string(let s): return Lispy.isScript(s) ? .script(Script(s)) : .string(s)
            case .literal(let c):
                if let b = kotlinxBoolean(c) { return .bool(b) }
                if let l = kotlinxLong(c) { return .long(l) }
                if let d = kotlinToDouble(c) { return .double(d) }
                return .null
            case .array(let a): return .list(try a.map(convert))
            case .object(let o):
                if o.count == 1, let only = o.keys.first, only.utf16.count == 1, let unit = only.utf16.first, unit >= 0x3000 {
                    guard case .object(let body)? = o[only] else { throw Failure("component body is not an object") }
                    var attrs = IntMap<Value>()
                    for (k, v) in body.entries { attrs[attrId(k)] = try convert(v) }
                    return .node(Node(type: Int(unit), attrs: attrs))
                }
                return .map(try o.mapValues { _, v in try convert(v) })
            }
        }

        static func attrId(_ key: String) -> Int {
            let u = key.utf16
            if u.count == 1 { return Int(u.first!) }
            return kotlinToInt(key).map(Int.init) ?? -1
        }
    }
}
