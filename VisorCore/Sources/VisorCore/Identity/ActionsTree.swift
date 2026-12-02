import Foundation

// Port of ActionsTree.kt: tree edits, kept per screen as overlays by parent node, and opening and closing screens and
// sheets.

extension Bloks.Registry {
    mutating func tree() {
        typealias S = Bloks.BloksSession
        func str(_ v: RV) -> String { Bloks.Interpreter.javaToString(v) }  // Kotlin `x.toString()` ("null" for null)
        func opaque(_ s: S.Screen?) -> RV { s.map { .opaque($0.opaque) } ?? .null }

        // ---- Lookups ----
        on("bk.action.bloks.Find", "bk.action.bloks.FindContainer") { c in c.container(c.at(0)).map(RV.node) ?? .null }
        on("bk.action.bloks.ChildAtIndex") { c in
            guard let n = c.node(0) else { return .null }
            let list: [RV] = c.screen?.childrenOf(n) ?? (n.runtimeAttr(S.primaryChildren(n.type)).list?.items ?? [])
            let i = Int(try Bloks.Interpreter.int(c.at(1)))
            guard i >= 0, i < list.count else { throw Bloks.RuntimeError.bloks("child index \(str(c.at(1))) out of \(list.count)") }
            return list[i]
        }
        on("bk.action.bloks.IndexOfChild") { c in
            guard let n = c.node(0) else { return .int(-1) }
            return .int(Int32(indexOfChild(c.screen?.childrenOf(n) ?? [], str(c.at(1)))))
        }
        on("bk.action.bloks.OneTimeBind") { c in c.at(0) }
        on("bk.action.bloks.Inflate") { c in
            if let n = inflate(c.at(0)) { try c.call(c.at(1), .node(n)) } else { try c.call(c.at(2)) }
            return .null
        }
        on("bk.action.bloks.InflateSync") { c in inflate(c.at(0)).map(RV.node) ?? .null }

        // ---- Children: by container id, or in the parent of a child id ----
        on("bk.action.bloks.AppendChildren", "bk.action.bloks.AppendEmbeddedChildren") { c in c.edit(c.container(c.at(0))) { $0 + c.list(1) } }
        on("bk.action.bloks.PrependChildren", "bk.action.bloks.PrependEmbeddedChildren") { c in c.edit(c.container(c.at(0))) { c.list(1) + $0 } }
        on("bk.action.bloks.ReplaceChildren") { c in c.edit(c.container(c.at(0))) { _ in c.list(1) } }
        on("bk.action.bloks.ReplaceEmbeddedChildren") { c in
            c.screen?.replaced[str(c.at(0))] = c.list(1)
            return .null
        }
        on("bk.action.bloks.ReplaceChild", "bk.action.bloks.ReplaceEmbeddedChildV2") { c in
            let id = str(c.at(2))
            return c.edit(c.parent(id)) { kids in
                let i = indexOfChild(kids, id)
                return i < 0 ? kids : Array(kids.prefix(i)) + c.list(1) + Array(kids.dropFirst(i + 1))
            }
        }
        on("bk.action.bloks.ReplaceChildrenAfter", "bk.action.bloks.ReplaceEmbeddedChildrenAfter") { c in
            let id = str(c.at(2))
            return c.edit(c.parent(id)) { kids in
                let i = indexOfChild(kids, id)
                return i < 0 ? kids : Array(kids.prefix(i + 1)) + c.list(1)
            }
        }
        on("bk.action.bloks.InsertChildrenAfter", "bk.action.bloks.InsertEmbeddedChildrenAfter") { c in
            let id = str(c.at(2))
            return c.edit(c.parent(id)) { kids in
                let i = indexOfChild(kids, id)
                return i < 0 ? kids : Array(kids.prefix(i + 1)) + c.list(1) + Array(kids.dropFirst(i + 1))
            }
        }
        on("bk.action.bloks.InsertChildrenBefore", "bk.action.bloks.InsertEmbeddedChildrenBefore") { c in
            let id = str(c.at(2))
            return c.edit(c.parent(id)) { kids in
                let i = indexOfChild(kids, id)
                return i < 0 ? kids : Array(kids.prefix(i)) + c.list(1) + Array(kids.dropFirst(i))
            }
        }
        on("bk.action.bloks.RemoveChild") { c in
            let id = str(c.at(1))
            return c.edit(c.parent(id)) { kids in kids.filter { childId($0) != id } }
        }
        on("bk.action.bloks.RemoveChildrenBetween") { c in
            let start = str(c.at(1)), end = str(c.at(2))
            return c.edit(c.node(0)) { kids in
                let a = indexOfChild(kids, start), b = indexOfChild(kids, end)
                return a < 0 || b < 0 || a > b ? kids : Array(kids.prefix(a + 1)) + Array(kids.dropFirst(b))
            }
        }
        on("bk.action.component.SetAttr") { c in
            // Kotlin `key.codePointAt(0)`: a code point, not a UTF-16 unit.
            if let n = c.node(0), case .string(let key) = c.at(1), let first = key.unicodeScalars.first, let s = c.screen {
                var set = s.attrs[n] ?? [:]
                set[Int(first.value)] = c.at(2)
                s.attrs[n] = set
            }
            return .null
        }
        // Visor does not measure Meta's layout: unmounted, as the app answers before its views exist.
        on("bk.action.component.GetHeight", "bk.action.component.GetWidth") { _ in .null }
        on("bk.action.component.GetHeight2", "bk.action.component.GetWidth2") { _ in .int(0) }

        // ---- Screens ----
        on("bk.action.screen.Open") { c in
            let params = c.node(0)?.runtimeAttr(38).map ?? Bloks.RMap()
            let appIdValue = params.get(.string("__infra__app_id")) ?? .null
            guard case .string(let appId) = appIdValue else { throw Bloks.cast(appIdValue, "java.lang.String", kotlin: "kotlin.String") }
            let configured = params.get(.string("__infra__container_config_id")) ?? .null
            let container: RV = configured.isNull ? .int(16542) : configured
            let inner = Bloks.RMap(); inner.set(.string("__infra__container_config_id"), container)
            let outer = Bloks.RMap(); outer.set(.string("params"), .map(inner))
            let query = Bloks.BloksJson.encode(.map(outer), boolsAsInts: false)
            let session = c.session
            try session.request("screen \(appId)", { try session.client.component(appId, query) }, then: { payload in
                try session.push(appId, payload, params)
            })
            return .null
        }
        on("bk.action.cds.OpenScreen", "bk.action.cds.PushScreen", "bk.action.cds.OpenCdsBottomSheet", "bk.action.cds.PushCdsBottomSheet") { c in
            let appIdValue = try c.requireNode(0).runtimeAttr(35)
            guard case .string(let appId) = appIdValue else { throw Bloks.cast(appIdValue, "java.lang.String", kotlin: "kotlin.String") }
            let params = c.at(2).map ?? Bloks.RMap()
            var dismiss: Bloks.Lambda?
            if c.name.hasSuffix("OpenScreen") || c.name.hasSuffix("OpenCdsBottomSheet") { dismiss = c.node(1)?.runtimeAttr(40).lambda }
            let isSheet = c.name.hasSuffix("BottomSheet")
            let session = c.session
            try session.request("screen \(appId)", { try session.client.screen(appId, Bloks.flat(.map(params))) }, then: { payload in
                try session.push(appId, payload, params) { s in
                    s.onClose = dismiss
                    s.sheet = isSheet
                }
            })
            return .null
        }
        on("bk.action.bloks.OpenScreen") { c in
            let appId = try c.string(0)
            return try c.legacy(appId, c.at(1).map ?? Bloks.RMap(), name: nil)
        }
        on("bk.action.bloks.OpenFullScreenV2", "bk.action.bloks.OpenFullScreenV4") { c in
            let data = try c.requireNode(0)
            let appIdValue = data.runtimeAttr(35)
            guard case .string(let appId) = appIdValue else { throw Bloks.cast(appIdValue, "java.lang.String", kotlin: "kotlin.String") }
            let n45 = data.runtimeAttr(45)
            let label = n45.isNull ? data.runtimeAttr(40) : n45
            return try c.legacy(appId, c.at(1).map ?? Bloks.RMap(), name: label.isNull ? nil : str(label))
        }
        on("bk.action.bloks.CloseScreenV2", "bk.action.navigation.CloseScreen", "ig.action.navigation.CloseScreen") { c in
            let t = c.node(0)?.runtimeAttr(35) ?? .null
            if t.isNull {
                try c.session.pop()
            } else {
                let target = str(t)
                if let index = c.session.screens.lastIndex(where: { $0.name == target }) {
                    var extra = 0
                    if case .bool(true) = c.node(0)?.runtimeAttr(36) ?? .null { extra = 1 }
                    for _ in 0..<max(0, c.session.screens.count - index + extra) { try c.session.pop() }
                } else {
                    try c.session.pop()
                }
            }
            return .null
        }
        on("bk.action.cds.CloseScreen") { c in
            let after = c.node(0)?.runtimeAttr(35) ?? .null
            while !c.session.screens.isEmpty { try c.session.pop() }
            try c.call(after)
            return .null
        }
        on("bk.action.cds.DismissCdsBottomSheet") { c in
            let after = c.node(0)?.runtimeAttr(35) ?? .null
            while c.session.screens.last?.sheet == true { try c.session.pop() }
            try c.call(after)
            return .null
        }
        on("bk.action.cds.PopCdsBottomSheet", "bk.action.screen.Close") { c in
            try c.session.pop()
            return .null
        }
        on("bk.action.cds.internal.RemoveCdsBottomSheet") { c in
            // Kotlin `it.params[k]?.toString() == id`: a missing parameter equals a null id.
            let id: String? = c.at(0).isNull ? nil : str(c.at(0))
            func param(_ s: S.Screen, _ k: String) -> String? {
                let v = s.params.get(.string(k)) ?? .null
                return v.isNull ? nil : str(v)
            }
            if let gone = c.session.screens.last(where: { param($0, "__infra__screen_id") == id || param($0, "INTERNAL_INFRA_screen_id") == id }) {
                if gone === c.session.screens.last { try c.session.pop() } else { try c.session.remove(gone) }
            }
            return .null
        }
        on("bk.action.cds.UpdateBackButtonOverride") { c in
            c.screen?.backOverride = c.at(0).lambda
            return .null
        }
        on("bk.action.cds.UpdateBottomSheet", "bk.action.cds.UpdateModalContainer", "bk.action.screen.EnableChainedNavigation",
           "bk.action.screen.DisableChainedNavigation") { _ in .null }
        // The app finds no container mode in every path of this build.
        on("bk.action.cds.internal.GetContainerMode") { _ in .null }
        // Updates to Meta's GraphQL store, and version markers: nothing here keeps either.
        on("bk.action.pando.CreateRawTreeUpdater", "bk.action.pando.CreateTreeUpdater", "bk.action.pando.MaybeUpdateActiveFields",
           "bk.action.pando.PublishTreeUpdater", "bk.action.versioning.AndroidInternalMergeFix", "bk.action.versioning.AndroidSystemInsetsDataModule",
           "bk.action.versioning.FullscreenZoomableComponentFix", "bk.action.versioning.UnifiedStyleV2") { _ in .null }

        // ---- Sheets showing a payload already at hand ----
        on("bk.action.bloks.OpenBottomSheetV2", "bk.action.bloks.PushBottomSheetV2") { c in
            guard case .opaque(let o) = c.at(0), let instance = o.object as? S.Instance, let root = instance.payload.tree else { return .null }
            guard let content = root.runtimeAttr(35).node else { throw Bloks.RuntimeError.bloks("Null content for BottomSheet") }
            try c.session.push(c.name, instance.payload.withTree(content), Bloks.RMap()) { s in
                s.sheet = true
                s.title = root.runtimeAttr(36).string
                s.onClose = root.runtimeAttr(38).lambda
            }
            return .null
        }
        on("bk.action.bloks.DismissBottomSheet") { c in
            while c.session.screens.last?.appId.hasSuffix("BottomSheetV2") == true { try c.session.pop() }
            return .null
        }

        // ---- Links ----
        on("bk.action.navigation.OpenUrl", "ig.action.navigation.OpenUrlSupportsDfa") { c in
            if let url = c.str(0), !url.isEmpty { c.session.host.openUrl(url) } else { try c.session.pop() }
            return .null
        }

        // ---- A date picker ----
        on("bk.action.cds.OpenDateTimePickerV2") { c in
            let onSet = c.at(0), onCancel = c.at(7)
            let mode = c.node(1)?.runtimeAttr(36).string
            let withTime = mode == "date_and_time" || mode == "time"
            let s = c.screen
            let session = c.session
            session.host.pickDate(initialSeconds: c.at(3).isNumber ? c.at(3).longValue : nil, withTime: withTime) { seconds in
                session.post {
                    if let seconds { try c.call(onSet, .string(String(seconds))) } else { try c.call(onCancel, opaque(s)) }
                }
            }
            return .null
        }

        // ---- Texts ----
        on("bk.action.text.GetText") { c in
            guard let n = c.node(0), n.type == Bloks.UiBuilder.PLAIN_TEXT else { return .null }
            let t = n.runtimeAttr(41)
            return t.isNull ? .null : .string(str(t))
        }
        on("bk.action.text.IsTruncated") { _ in .bool(false) }
        on("bk.action.text.GetMeasuredLayout") { c in
            guard let l = c.at(0).list, !l.items.isEmpty else { return .null }
            let m = Bloks.RMap()
            m.set(.string("lineCount"), .int(1))
            m.set(.string("overflowed"), .bool(false))
            return .map(m)
        }
        on("bk.action.textspan.GetCenterX", "bk.action.textspan.GetCenterY", "bk.action.textspan.GetHeight", "bk.action.textspan.GetWidth") { _ in .int(0) }
        on("bk.action.string.FromProvider") { c in
            guard let provider = c.node(0) else { return .string("") }
            switch provider.type {
            case 13319:
                // DateFormat.getDateInstance(): MEDIUM, the JVM default locale (en_US) and zone.
                let secs = provider.runtimeAttr(36).longValue ?? 0
                return .string(javaDateFormat(seconds: secs, kind: "date", dateStyle: "medium", timeStyle: nil, pattern: nil,
                                              timeZone: c.interpreter.env.timeZone))
            case 13950:
                let v = provider.runtimeAttr(36)
                if v.isNull { return .string("0") }
                let s = str(v)
                return .string(kotlinTrim(s).isEmpty ? "0" : s)
            default:
                return .string("")
            }
        }

        // ---- Lists, sliders, tooltips, videos, animations by keyframes: nothing in a login draws them ----
        on("bk.action.tooltip.Show", "bk.action.tooltip.Hide", "bk.action.collection.SetIndex", "bk.action.collection.SetIndexById",
           "bk.action.collection.ScrollToIndexById", "bk.action.hcollection.SetOffset", "bk.action.vcollection.SetOffset",
           "bk.action.slider.SetPosition", "bk.action.keyframes.Pause", "bk.action.keyframes.Play", "bk.action.keyframes.Stop",
           "bk.action.keyframes.SeekToProgress", "bk.action.video.SendEventV2", "bk.action.video.SendEventV3", "bk.action.video.SetPositionV2") { _ in .null }
        on("bk.action.collection.GetVisibleCollectionItemAt") { _ in .map(Bloks.RMap()) }
        on("bk.action.hcollection.GetOffset", "bk.action.vcollection.GetOffset", "bk.action.keyframes.GetProgress", "bk.action.video.GetPositionV2") { _ in .int(0) }
        on("bk.action.keyframes.IsPlaying", "bk.action.video.GetIsMutedV2", "bk.action.visibility_context.HasSeenBefore") { _ in .bool(false) }
        on("bk.action.video.GetPlaybackStateV3") { _ in .string("unprepared") }
        on("bk.action.visibility_context.GetTimeSinceLastImpressionInMS") { _ in .long(0) }
        on("bk.action.visibility_context.PercentVisible") { _ in .double(1.0) }

        // ---- Consent flows and Instagram's own containers: not part of this app's login ----
        on("bk.action.privacy.consent.OpenIAWLink") { c in
            if let url = c.str(0) { c.session.host.openUrl(url) }
            try c.call(c.at(1))
            return .null
        }
        on("bk.action.privacy.consent.CloseBottomSheet", "bk.action.privacy.consent.CloseScreen") { c in
            try c.call(c.at(0))
            try c.session.pop()
            return .null
        }
        on("bk.action.privacy.consent.CloseFlow", "bk.action.privacy.consent.ShutdownExperience", "bk.action.privacy.consent.ShutdownExperienceWithError",
           "bk.action.privacy.consent.LaunchConsent", "bk.action.privacy.consent.OpenFlow", "bk.action.privacy.consent.OpenBottomSheet",
           "bk.action.privacy.consent.OpenScreen") { c in
            c.session.log("Meta opened a consent step (\(c.name)), which Visor does not draw")
            return .null
        }
        on("ig.action.navigation.CloseModal", "ig.action.navigation.CloseModalWithResult", "ig.action.navigation.CloseToScreen",
           "ig.action.navigation.DismissBottomSheet", "ig.action.navigation.OpenBottomSheet", "ig.action.navigation.OpenDialog",
           "ig.action.navigation.PresentModalWithResult", "ig.action.navigation.UpdateTitle") { _ in .null }
    }
}

/// A child's component id as Kotlin reads it: `(it as? Node)?.get(ID)?.toString()`.
private func childId(_ x: Bloks.RV) -> String? {
    guard case .node(let n) = x else { return nil }
    let v = n.runtimeAttr(Bloks.BloksSession.ID)
    return v.isNull ? nil : Bloks.Interpreter.javaToString(v)
}

private func indexOfChild(_ kids: [Bloks.RV], _ id: String) -> Int { kids.firstIndex { childId($0) == id } ?? -1 }

/// A component tree written as Lispy maps, read back as nodes (any failure: nil, as runCatching).
private func inflate(_ x: Bloks.RV) -> Bloks.Node? {
    guard let json = try? KJson.parse(Bloks.BloksJson.encode(x, boolsAsInts: false)),
          case .node(let n)? = try? Bloks.Payload.convert(json) else { return nil }
    return n
}

extension Bloks.ActionCall {
    /// The list argument at `i`; parse results (Instances) count as children, and so do nodes.
    func list(_ i: Int) -> [Bloks.RV] { at(i).list?.items ?? [] }

    func container(_ id: Bloks.RV) -> Bloks.Node? {
        guard let s = screen, let tree = s.payload.tree else { return nil }
        return session.find(s, tree, Bloks.Interpreter.javaToString(id))
    }

    func parent(_ childId: String) -> Bloks.Node? {
        guard let s = screen, let tree = s.payload.tree else { return nil }
        return session.parentOf(s, tree, childId)
    }

    /// Applies a change to a node's children, kept as the screen's overlay. A missing node changes nothing.
    func edit(_ node: Bloks.Node?, _ change: ([Bloks.RV]) throws -> [Bloks.RV]) rethrows -> Bloks.RV {
        guard let s = screen else { return .null }
        guard let node else {
            session.trace("tree edit \(name) found no node")
            return .null
        }
        s.children[node] = try change(s.childrenOf(node))
        return .null
    }

    /// A legacy-stack screen: loaded with the root query, sent only its "params" entry.
    func legacy(_ appId: String, _ params: Bloks.RMap, name: String?) throws -> Bloks.RV {
        let p = params.get(.string("params")) ?? .null
        let sentMap = Bloks.RMap()
        if !p.isNull { sentMap.set(.string("params"), .string(Bloks.Interpreter.javaToString(p))) }
        let sent = Bloks.BloksJson.encode(.map(sentMap), boolsAsInts: false)
        let session = self.session
        try session.request("screen \(appId)", { try session.client.screen(appId, sent) }, then: { payload in
            try session.push(appId, payload, params) { $0.name = name }
        })
        return .null
    }
}
