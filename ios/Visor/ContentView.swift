import SwiftUI
import UniformTypeIdentifiers

/// One screen: link, owner trust, device, battery, settings, camera, accessories, identity, capture logs, log.
struct ContentView: View {
    @EnvironmentObject var model: VisorModel
    @State private var importing = false

    var body: some View {
        NavigationStack {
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
                Section("Settings (RLDrive)") {
                    NavigationLink("Conversation focus") { FocusView() }
                    if let settings = model.settings, model.link == "READY" {
                        NavigationLink("Edit glasses settings") { SettingsView(settings: settings) }
                    }
                    Text(model.settingsSummary).font(.footnote)
                    Button("Refresh") { model.refreshSettings() }.disabled(!model.connected)
                }
                NavigationLink("ChatGPT assistant") { AssistantView(assistant: model.assistant) }
                Section("Camera") {
                    NavigationLink("Ask about a photo") { PhotoAskView() }
                    NavigationLink("Live view") { LiveView(preview: model.livePreview) }
                    Button("Take photo") { model.takePhoto() }.disabled(!model.connected || model.busy)
                    row("Result", model.photo)
                    NavigationLink("Photos and videos") { MediaView(media: model.media) }.disabled(!model.connected)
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
            .navigationTitle("Visor")
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .plainText, .data]) { result in
                if case .success(let url) = result { model.importIdentity(from: url) }
            }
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
