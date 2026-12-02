import SwiftUI
import VisorCore

final class PhoneFocusResponder: Responder {
    var hearing: Hearing?
    func respond(_ message: DataXMessage, _ connection: DataXConnection) async throws {
        try await hearing?.respond(message, connection)
    }
    func closed(_ channelId: Int, _ connection: DataXConnection) async throws {
        try await hearing?.closed(channelId, connection)
    }
}

struct FocusView: View {
    @EnvironmentObject private var model: VisorModel
    @State private var state = HearingState()
    @State private var style = FocusStyle.standard
    @State private var volume = 0
    @State private var message = ""
    @State private var sending = false
    private var ready: Bool { model.conn?.state.link == .ready }
    private var active: Bool { state.run == .on && state.mode == .focus }

    var body: some View {
        Form {
            Section("Glasses") {
                LabeledContent("Focus", value: state.mode == .focus ? String(describing: state.run).capitalized : (state.run == .unknown ? "Waiting for status" : "Off"))
                if let style = state.style { LabeledContent("Reported style", value: String(describing: style).capitalized) }
                if let volume = state.volume { LabeledContent("Reported volume", value: String(volume)) }
                if let refusal = state.refusal { Text("Glasses declined: " + String(describing: refusal).replacingOccurrences(of: "_", with: " ")) }
                Button("Turn on") { send(.start) }.disabled(active)
                Button("Turn off") { send(.stop) }.disabled(state.mode != .focus || state.run == .off)
            }
            Section("Tuning") {
                Picker("Style", selection: $style) {
                    Text("Standard").tag(FocusStyle.standard)
                    Text("Boosted").tag(FocusStyle.boosted)
                }
                Stepper("Volume \(volume)", value: $volume, in: -2...2)
                Button("Apply tuning") { send(.tune) }.disabled(!active)
            }
            if !message.isEmpty { Text(message).accessibilityLabel("Result: \(message)") }
        }
        .disabled(!ready || sending)
        .navigationTitle("Conversation focus")
        .task(id: ready) {
            state = HearingState()
            guard ready, let hearing = model.hearing else { message = "Connect the glasses to change focus."; return }
            message = ""
            while !Task.isCancelled {
                state = await hearing.state
                do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
            }
        }
    }

    private enum Command { case start, stop, tune }
    private func send(_ command: Command) {
        guard !sending, ready, let hearing = model.hearing else { return }
        let wantedStyle = style, wantedVolume = Int32(volume)
        sending = true
        message = "Waiting for the glasses…"
        Task { @MainActor in
            defer { sending = false }
            do {
                let before = await hearing.reportNumber
                switch command {
                case .start: try await hearing.start(style: wantedStyle)
                case .stop: try await hearing.stop()
                case .tune: try await hearing.requestTune(style: wantedStyle, volume: wantedVolume)
                }
                for _ in 0..<50 {
                    try await Task.sleep(nanoseconds: 100_000_000)
                    guard ready, model.hearing === hearing else { message = "Glasses disconnected."; return }
                    guard await hearing.reportNumber > before else { continue }
                    state = await hearing.state
                    if await hearing.tuningRefused { message = "The glasses declined this tuning."; return }
                    if state.refusal != nil { message = ""; return }
                    let confirmed: Bool
                    switch command {
                    case .start: confirmed = active
                    case .stop: confirmed = state.run == .off
                    case .tune: confirmed = active && state.style == wantedStyle && state.volume == wantedVolume
                    }
                    if confirmed { message = "Confirmed by the glasses."; return }
                }
                message = "The glasses have not confirmed this change."
            } catch { message = error.localizedDescription }
        }
    }
}
