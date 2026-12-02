import Foundation
import SwiftUI
import ExternalAccessory
import VisorCore

/// Which radio path carries AirShield on iOS. iAP2 is the primary (Meta's own toolkit uses it); LE L2CAP is the
/// Android app's LE path, kept as the fallback the first live run can compare.
enum LinkKind: String, CaseIterable, Identifiable {
    case iap2 = "iAP2 (ExternalAccessory)"
    case l2cap = "LE L2CAP (CoreBluetooth)"
    var id: String { rawValue }
}

/// The app's one GlassesConnection, built exactly as `visor live` builds it on Windows (Live.swift): the RLDrive
/// responder, the owner trust exchange (svc36), settings over RLDrive, the camera through Shutter.
@MainActor
final class VisorModel: ObservableObject {
    @Published var kind: LinkKind = .iap2
    @Published var link = "DISCONNECTED"
    @Published var reason = ""
    @Published var diagnosis = "—"
    @Published var handshake = ""
    @Published var info: [(String, String)] = []
    @Published var battery = "—"
    @Published var deviceLines: [String] = []
    @Published var settingsSummary = "—"
    @Published var photo = "—"
    @Published var accessories: [String] = []
    @Published var identity = "—"
    @Published var lines: [String] = []
    @Published var captures: [URL] = []
    @Published var busy = false

    @Published private(set) var media = MediaModel()
    private(set) var hearing: Hearing?
    private(set) var conn: GlassesConnection?
    private(set) var settings: GlassesSettings?
    let livePreview = GlassesLivePreview()
    /// Set by remote tests so the Live tab is on screen while frames arrive.
    @Published var showLiveTab = false
    let assistant = PhoneAssistant()
    private var log: CaptureLog?
    private var store: FileIdentityStore?

    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    static var identityDir: URL { documents.appendingPathComponent("identity", isDirectory: true) }

    let status = GlassesStatus()
    private var autoConnectPaused = false

    init() {
        ExternalAccessoryLink.watch()
        NotificationCenter.default.addObserver(forName: .EAAccessoryDidConnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshAccessories(); self?.say("accessory connected"); self?.connectIfAvailable() }
        }
        NotificationCenter.default.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshAccessories(); self?.say("accessory disconnected") }
        }
        do {
            store = FileIdentityStore(directory: Self.identityDir, sealer: try KeychainIdentitySealer())
        } catch {
            say("Keychain sealer failed: \(error)")
        }
        refreshAccessories()
        refreshIdentity()
        refreshCaptures()
    }

    func connectIfAvailable() {
        guard !autoConnectPaused, conn == nil, let store,
              let owner = try? store.chosen(), !owner.privateKeyPem.isEmpty,
              ExternalAccessoryLink.accessories().contains(where: { $0.protocols.contains(META_EA_PROTOCOL) }) else { return }
        connect()
    }

    func say(_ text: String) {
        lines.append(text)
        if lines.count > 300 { lines.removeFirst(lines.count - 300) }
    }

    func refreshAccessories() {
        let all = ExternalAccessoryLink.accessories()
        accessories = all.isEmpty ? ["none visible (pair the glasses in Settings > Bluetooth)"] : all.map(\.summary)
    }

    func refreshIdentity() {
        guard let store else { identity = "no sealer"; return }
        do {
            let all = try store.all()
            if let c = try store.chosen() {
                identity = "\(all.count) bundle(s); \(c.serial), glasses \(c.glassesAddress), \(c.state), key \(c.privateKeyPem.isEmpty ? "MISSING" : "present")"
            } else {
                identity = "none: import the owner identity exported from Windows (visor export-identity)"
            }
        } catch {
            identity = "unreadable: \(error)"
        }
    }

    func refreshCaptures() {
        let dir = CaptureLog.directory
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        captures = files.filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// The owner identity JSON exported on Windows. It holds the owner's private key: delete the file after import.
    func importIdentity(from url: URL) {
        guard let store else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let bundles = try bundlesFromJson(text)
            for b in bundles { try store.save(b) }
            if let first = bundles.first { try store.choose(first.serial) }
            say("imported \(bundles.count) owner bundle(s); now delete the export file")
        } catch {
            say("import failed: \(error)")
        }
        refreshIdentity()
    }

    private func backupIdentity() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: Self.identityDir.path) else { return true }
        let dst = Self.documents.appendingPathComponent("identity.bak-\(CaptureLog.stamp())", isDirectory: true)
        do { try fm.copyItem(at: Self.identityDir, to: dst); return true }
        catch { say("identity backup failed (\(error)); not connecting without one"); return false }
    }

    private func connectionError(_ message: String) {
        reason = message
        status.recordError(message)
    }

    func connect() {
        autoConnectPaused = false
        guard conn == nil else {
            reason = "A connection session is already active."
            return
        }
        guard let store else {
            connectionError("The identity Keychain is unavailable.")
            return
        }
        let bundle: IdentityBundle
        do {
            guard let chosen = try store.chosen() else {
                connectionError("No owner identity is set up on this iPhone.")
                return
            }
            bundle = chosen
        } catch {
            connectionError("The saved owner identity could not be read.")
            return
        }
        guard backupIdentity() else {
            connectionError("The identity backup failed. See the log for details.")
            return
        }
        reason = "Opening the glasses connection?"
        let log = CaptureLog(prefix: kind == .iap2 ? "ios-iap2" : "ios-l2cap")
        log.onLine = { [weak self] l in Task { @MainActor in self?.say(l) } }
        self.log = log
        log.say("connect \(bundle.serial) over \(kind.rawValue)")
        log.record("start", ["serial": bundle.serial, "kind": kind.rawValue, "accessories": accessories])

        let kind = self.kind
        let drive = RlDriveResponder()
        let focus = PhoneFocusResponder()
        media = MediaModel()
        let factory = companionHostFactory(
            transports: { link in
                switch link {
                case .bluetooth:
                    switch kind {
                    case .iap2: return ExternalAccessoryLink.transport(wireLog: log, tap: log)
                    case .l2cap: return L2capLink.transport(wireLog: log, tap: log, notes: { log.say("LE: \($0)") })
                    }
                case let .wifi(h, p):
                    log.say("wifi: dial \(h):\(p)")
                    // Network.framework, not a BSD socket: iOS does not route a plain socket to a hotspot client.
                    return NwTcpTransport(host: h, port: p, wireLog: log) { log.say($0) }
                }
            },
            responders: [SVC_RLDRIVE: drive, Oxide.SVC_ASSISTANT: assistant, 31337: focus,
                         SVC_AIRSHIP: media.receiver, SVC_MEDIA_STREAMING_CONTROL: livePreview.receiver],
            trust: { IdentityTrustExchange(bundle: $0) })
        let conn = GlassesConnection(store: store, hosts: factory)
        media.attach(conn)
        let hearing = Hearing(connection: conn)
        self.hearing = hearing
        focus.hearing = hearing
        assistant.focus.hearing = hearing
        assistant.vision.media = media
        assistant.vision.connection = conn
        let settings = GlassesSettings(conn, drive)
        livePreview.attach(conn, store: store, hosts: factory)
        livePreview.diagnostics = { [weak log] text in log?.say(text) }
        self.conn = conn; self.settings = settings

        _ = conn.stateUpdates.observe { [weak self, weak conn] s in
            var f: [String: Any] = ["link": s.link.rawValue, "reason": s.reason]
            if let d = s.diagnosis { f["diagnosis"] = d.rawValue }
            log.record("state", f)
            Task { @MainActor in
                guard let self, let conn, self.conn === conn else { return }
                self.apply(s)
            }
        }
        _ = conn.serviceData.observe { d in
            if d.serviceId == MediaWifi.service { return } // Network replies can include the passphrase.
            log.record("svc", ["svc": d.serviceId, "type": d.messageType, "len": d.payload.count, "hex": CaptureLog.hex(d.payload, max: 96)])
        }
        _ = conn.warnings.observe { w in log.say("warning: \(w)") }
        _ = conn.errors.observe { e in
            log.record("status", ["svc": e.serviceId, "channel": e.channelId, "errorId": e.errorId])
        }
        _ = settings.notes.observe { n in log.record("settings-note", ["text": n]) }

        conn.start(override: GlassesTarget(link: .bluetooth(address: bundle.glassesAddress), serial: bundle.serial))
        refreshCaptures()
    }

    private func apply(_ s: GlassesState) {
        status.update(s)
        let l = s.link.rawValue
        if s.link == .ready, l != link, let conn { assistant.attach(conn) }
        if s.link != .ready, link == "READY" { assistant.reset() }
        if l != link { say("link \(l)" + (s.reason.isEmpty ? "" : " (\(s.reason))")) }
        link = l; reason = s.reason
        diagnosis = s.diagnosis?.rawValue ?? "—"
        handshake = conn?.handshake ?? ""
        if let i = s.info {
            info = [("model", i.model), ("serial", i.serial), ("build", i.build), ("release", i.wearablesRelease), ("classic", i.btcAddress)]
        }
        if let d = s.device {
            if let b = d.battery {
                battery = "\(b.percent)% \(b.chargeState) \(String(format: "%.2f V %.1f °C", b.volts, b.temperatureC))"
            }
            var parts: [String] = []
            if let h = d.hinge { parts.append("hinge \(h)") }
            if let m = d.mount { parts.append("worn \(m)") }
            if let c = d.camera { parts.append("camera \(c)") }
            if let st = d.storage { parts.append("storage \(st)") }
            deviceLines = parts
        }
        refreshSettings()
    }

    func refreshSettings() {
        guard let settings else { return }
        let st = settings.state
        if st.unserved { settingsSummary = "glasses refused RLDrive"; return }
        if st.readAt == nil { settingsSummary = st.reading ? "reading…" : "not read yet"; return }
        let sample = ["assistant_enabled", "wake_word_enabled", "capture_led_brightness", "media_volume"]
            .compactMap { k in settings.value(k).map { "\(k)=\($0)" } }
        settingsSummary = "\(st.stored.count) values; " + sample.joined(separator: ", ")
    }

    func takePhoto() {
        guard let conn else { return }
        busy = true; photo = "capturing…"
        let shutter = Shutter(conn)
        let log = self.log
        _ = shutter.notes.observe { n in log?.record("shutter", ["text": n]) }
        Task {
            let ok = await shutter.photo()
            log?.say("photo \(ok ? "PASS" : "FAIL")")
            photo = ok ? "captured (\(conn.state.device?.camera ?? "?"))" : "not confirmed"
            busy = false
        }
    }

    func disconnect() {
        autoConnectPaused = true
        guard let conn else { return }
        let log = self.log
        Task {
            await livePreview.stop()
            livePreview.detach()
            assistant.reset()
            await conn.stop()
            log?.say("stopped")
            log?.close()
            self.hearing = nil
            self.conn = nil; self.settings = nil
            status.disconnect()
            link = "DISCONNECTED"
            refreshCaptures()
        }
    }

    var connected: Bool { conn != nil }
}
