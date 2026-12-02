import SwiftUI
import UniformTypeIdentifiers
import VisorCore

private enum CompanionTab { case home, assistant, media, live, settings }

struct ContentView: View {
    @EnvironmentObject private var model: VisorModel
    @State private var tab = CompanionTab.home
    private let accent = Color(red: 0.91, green: 0.78, blue: 0.45)

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { home }
                .tabItem { Label("Home", systemImage: "eyeglasses") }.tag(CompanionTab.home)
            NavigationStack { AssistantView(assistant: model.assistant) }
                .tabItem { Label("Assistant", systemImage: "waveform") }.tag(CompanionTab.assistant)
            NavigationStack { MediaView(media: model.media) }
                .tabItem { Label("Media", systemImage: "photo.stack") }.tag(CompanionTab.media)
            NavigationStack { LiveView(preview: model.livePreview) }
                .tabItem { Label("Live", systemImage: "dot.radiowaves.left.and.right") }.tag(CompanionTab.live)
            NavigationStack { settings }
                .tabItem { Label("Settings", systemImage: "gearshape") }.tag(CompanionTab.settings)
        }
        .tint(accent)
        .preferredColorScheme(.dark)
        .onChange(of: model.showLiveTab) { _, show in
            if show { tab = .live; model.showLiveTab = false }
        }
    }

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                statusCard
                HomeControls(media: model.media) { tab = .live }
                NavigationLink { PhotoAskView() } label: {
                    Label("Ask about a photo", systemImage: "text.viewfinder")
                        .frame(maxWidth: .infinity, minHeight: 48)
                }.buttonStyle(.bordered)
            }.padding()
        }
        .navigationTitle("Visor")
    }

    private var ready: Bool { model.link == "READY" }
    /// Bluetooth steps aside on purpose while video runs over Wi-Fi. That is a working state, not a disconnect.
    private var onWifi: Bool { !ready && model.conn?.paused == true }
    private var statusCard: some View {
        let state = model.conn?.state
        let device = ready || onWifi ? state?.device : nil
        return VStack(alignment: .leading, spacing: 16) {
            Label(onWifi ? "Connected over Wi-Fi" : model.link.capitalized,
                  systemImage: ready || onWifi ? "checkmark.circle.fill" : "circle")
                .font(.system(.subheadline, design: .monospaced)).foregroundStyle(ready || onWifi ? Color.green : accent)
            Text(state?.info?.model ?? "Glasses").font(.largeTitle.bold())
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) { readings(device) }
                VStack(alignment: .leading, spacing: 12) { readings(device) }
            }
            if !model.reason.isEmpty { Text(model.reason).font(.callout) }
            Button(model.connected ? "Disconnect" : "Connect") {
                if model.connected { model.disconnect() } else { model.connect() }
            }.frame(minHeight: 44).buttonStyle(.borderedProminent)
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.115), in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private func readings(_ device: DeviceState?) -> some View {
        reading("Battery", device?.battery.map { "\($0.percent)%" })
        reading("Case", device?.case?.percent.map { "\($0)%" })
        reading("Wear", device?.mount.flatMap { ["DON": "Worn", "DOFF": "Off", "NONE": "Unknown"][$0] })
    }

    private func reading(_ label: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value ?? "Unknown").font(.system(.body, design: .monospaced))
        }.accessibilityElement(children: .combine)
    }

    private var settings: some View {
        List {
            Section("Glasses") {
                if let settings = model.settings, ready {
                    NavigationLink("Edit glasses settings") { SettingsView(settings: settings) }
                } else { Text("Connect to edit glasses settings.").foregroundStyle(.secondary) }
                NavigationLink("Conversation focus") { FocusView() }
                HotspotSettingsLink()
            }
            Section { NavigationLink("Developer") { DeveloperView() } }
        }.navigationTitle("Settings")
    }
}

private struct HomeControls: View {
    @EnvironmentObject private var model: VisorModel
    @ObservedObject var media: MediaModel
    let openLive: () -> Void
    @State private var focusResult = ""
    @State private var changing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Quick actions").font(.title2.bold())
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 145))], spacing: 10) {
                action("Photo", "camera", media.photograph).disabled(media.busy)
                action("Video (15 s)", "video") { media.record(seconds: 15) }.disabled(media.busy)
                action("Conversation focus", "ear", toggleFocus).disabled(changing)
                action("Live view", "viewfinder", openLive)
            }.disabled(model.link != "READY")
            if !media.status.isEmpty { Text(media.status).font(.footnote) }
            if !focusResult.isEmpty { Text(focusResult).font(.footnote) }
        }
    }

    private func action(_ title: String, _ icon: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity, minHeight: 48)
        }.buttonStyle(.bordered)
    }

    private func toggleFocus() {
        guard let hearing = model.hearing else { return }
        changing = true
        Task { @MainActor in
            defer { changing = false }
            let state = await hearing.state
            let command = state.mode == .focus && state.run == .on ? "conversation focus off" : "conversation focus on"
            do { focusResult = try await model.assistant.focus.answer(command) ?? "" }
            catch { focusResult = error.localizedDescription }
        }
    }
}

private struct DeveloperView: View {
    @EnvironmentObject var model: VisorModel
    @State private var importing = false
    var body: some View {
            Form {
                Section("Glasses link") {
                    Picker("Path", selection: $model.kind) {
                        ForEach(LinkKind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .disabled(model.connected)
                    HStack {
                        Button("Connect") { model.connect() }.disabled(model.connected)
                        Spacer()
                        Button("Disconnect", role: .destructive) { model.disconnect() }.disabled(!model.connected)
                    }
                    row("State", model.link)
                    if !model.reason.isEmpty { row("Reason", model.reason) }
                }
                Section("Owner trust (svc36)") {
                    row("Verdict", model.diagnosis)
                    if !model.handshake.isEmpty { row("Handshake", model.handshake) }
                }
                Section("Device info (svc100)") {
                    if model.info.isEmpty { Text("—").foregroundStyle(.secondary) }
                    ForEach(model.info.indices, id: \.self) { i in row(model.info[i].0, model.info[i].1) }
                }
                Section("Battery and status (svc28)") {
                    row("Battery", model.battery)
                    ForEach(model.deviceLines, id: \.self) { Text($0).font(.footnote) }
                }
                Section("Accessories iOS shows") {
                    ForEach(model.accessories, id: \.self) { Text($0).font(.footnote) }
                    Button("Refresh") { model.refreshAccessories() }
                }
                Section("Owner identity") {
                    Text(model.identity).font(.footnote)
                    Button("Import from file…") { importing = true }
                }
                Section("Capture logs") {
                    if model.captures.isEmpty { Text("none yet").foregroundStyle(.secondary) }
                    ForEach(model.captures, id: \.self) { url in
                        ShareLink(item: url) { Label(url.lastPathComponent, systemImage: "square.and.arrow.up") }
                    }
                    Button("Refresh") { model.refreshCaptures() }
                }
                Section("Log") {
                    ForEach(Array(model.lines.suffix(80).enumerated()), id: \.offset) { _, l in
                        Text(l).font(.system(.caption2, design: .monospaced))
                    }
                }
            }
            .navigationTitle("Developer")
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .plainText, .data]) { result in
                if case .success(let url) = result { model.importIdentity(from: url) }
            }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k)
            Spacer()
            Text(v).foregroundStyle(.secondary).multilineTextAlignment(.trailing).font(.footnote)
        }
    }
}
