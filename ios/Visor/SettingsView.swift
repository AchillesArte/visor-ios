import SwiftUI
import VisorCore

private struct SettingRow: Identifiable {
    let id: String
    let label: String
    let group: String
    let options: [ControlOption]
    let toggle: Bool
    let value: String

    static let camera = Set(["resolution_and_framerate", "eis_mode", "two_stage_eis", "sdr_enabled",
                             "advanced_video_quality_profile", "video_duration_ms", "media_occlusion_removal_enabled"])

    init?(_ key: String, _ settings: GlassesSettings, _ state: SettingsState) {
        guard let spec = settings.specs[key], spec.offeredOn(state.product),
              let info = settings.catalogue[key], info.writable,
              let raw = settings.value(key) else { return nil }
        id = key
        label = spec.label
        group = Self.camera.contains(key) ? "Camera & video" : spec.group
        switch spec.control {
        case .toggle where info.kind == .BOOL:
            toggle = true
            value = String(asBool(raw) != spec.invert)
            options = []
        case .choice(let choices):
            toggle = false
            value = raw
            options = choices.filter { !$0.hidden && $0.offeredOn(state.product) }
            guard !options.isEmpty else { return nil }
        default:
            return nil
        }
    }

    func accepts(_ proposed: String) -> Bool {
        toggle ? ["true", "false"].contains(proposed) : options.contains { $0.value == proposed }
    }
}

private func onSettingsLoop<T>(_ settings: GlassesSettings, _ operation: @escaping () -> T) async -> T {
    await withCheckedContinuation { continuation in
        settings.connection.perform { continuation.resume(returning: operation()) }
    }
}

@MainActor private final class SettingsModel: ObservableObject {
    @Published var rows: [SettingRow] = []
    @Published var message = "Reading settings…"
    @Published var receipts: [String: String] = [:]
    @Published var waiting: Set<String> = []

    func watch(_ settings: GlassesSettings) async {
        let updates = settings.stateUpdates.stream()
        await reload(settings)
        for await _ in updates {
            guard !Task.isCancelled else { break }
            await reload(settings)
        }
    }

    private func reload(_ settings: GlassesSettings) async {
        let (list, status) = await onSettingsLoop(settings) { () -> ([SettingRow], String) in
            let state = settings.state
            guard !state.unserved else { return ([], "The glasses refused the settings request.") }
            guard state.readAt != nil else { return ([], "Waiting for the glasses to return settings…") }
            let list = settings.specs.keys.sorted().compactMap { SettingRow($0, settings, state) }
            return (list, list.isEmpty ? "No editable settings reported." : "")
        }
        rows = list
        message = status
    }

    func save(_ row: SettingRow, _ value: String, to settings: GlassesSettings) async {
        guard waiting.insert(row.id).inserted else { return }
        defer { waiting.remove(row.id) }
        receipts[row.id] = "Waiting for read-back…"
        let sent = await onSettingsLoop(settings) { () -> (Kind, String)? in
            let state = settings.state
            guard !state.unserved, state.readAt != nil, state.pending[row.id] == nil,
                  let current = SettingRow(row.id, settings, state), current.accepts(value),
                  let info = settings.catalogue[row.id], let spec = settings.specs[row.id] else { return nil }
            let raw = info.kind == .BOOL && spec.invert ? String(!asBool(value)) : value
            return settings.write(row.id, raw) ? (info.kind, raw) : nil
        }
        guard let (kind, raw) = sent else { receipts[row.id] = "Not confirmed · write unavailable"; return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        while clock.now < deadline && settings.connection.state.link == .ready {
            let state = settings.state
            if !state.unserved && state.pending[row.id] == nil && same(kind, state.stored[row.id], raw) {
                receipts[row.id] = "Confirmed"
                return
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        receipts[row.id] = "Not confirmed by the glasses"
    }
}

struct SettingsView: View {
    let settings: GlassesSettings
    @StateObject private var editor = SettingsModel()
    @State private var query = ""

    var body: some View {
        let filtered = editor.rows.filter {
            query.isEmpty || [$0.label, $0.group, $0.id].contains { $0.localizedCaseInsensitiveContains(query) }
        }
        let sections = Set(filtered.map(\.group)).sorted {
            if $0 == $1 { return false }
            if $0 == "Camera & video" { return true }
            if $1 == "Camera & video" { return false }
            return $0 < $1
        }
        List {
            if !editor.message.isEmpty { Text(editor.message) }
            ForEach(sections, id: \.self) { section in
                Section(section) {
                    ForEach(filtered.filter { $0.group == section }) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            control(row).disabled(editor.waiting.contains(row.id))
                            if let status = editor.receipts[row.id] {
                                Text(status).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Glasses settings")
        .searchable(text: $query)
        .task { await editor.watch(settings) }
        .refreshable { settings.read(full: true) }
    }

    @ViewBuilder private func control(_ row: SettingRow) -> some View {
        if row.toggle {
            Toggle(row.label, isOn: Binding(get: { row.value == "true" }, set: { value in
                Task { await editor.save(row, String(value), to: settings) }
            }))
        } else {
            Picker(row.label, selection: Binding(get: { row.value }, set: { value in
                Task { await editor.save(row, value, to: settings) }
            })) {
                if !row.options.contains(where: { $0.value == row.value }) {
                    Text("Current: " + row.value).tag(row.value)
                }
                ForEach(row.options, id: \.value) { option in
                    Text([option.label, option.detail].compactMap { $0 }.joined(separator: " · ")).tag(option.value)
                }
            }
        }
    }
}
