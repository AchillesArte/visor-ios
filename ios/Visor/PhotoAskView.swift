import SwiftUI
import UIKit

struct PhotoAskView: View {
    @EnvironmentObject private var model: VisorModel
    var provider: any PlanProvider = ChatGptSession.shared
    @State private var question = "What is this?"
    @State private var preview: UIImage?
    @State private var answer = ""
    @State private var status = ""
    @State private var work: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                TextField("Question", text: $question, axis: .vertical)
                Button("What is this?") { question = "What is this?" }
                Button("Read this") { question = "Read this" }
            }.disabled(work != nil)
            Section {
                Button("Look and ask", action: capture)
                    .disabled(work != nil || model.conn?.state.link != .ready || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } footer: {
                Text("Takes a new glasses photo and sends its preview to ChatGPT.")
            }
            if !status.isEmpty { Text(status) }
            if let preview {
                Section("Captured preview") {
                    Image(uiImage: preview).resizable().scaledToFit().accessibilityLabel("Glasses preview")
                }
            }
            if !answer.isEmpty { Section("Answer") { Text(answer).textSelection(.enabled) } }
        }
        .navigationTitle("Ask about a photo")
        .onDisappear { work?.cancel() }
    }

    private func capture() {
        guard work == nil, let conn = model.conn else { return }
        let prompt = question.trimmingCharacters(in: .whitespacesAndNewlines)
        answer = ""
        preview = nil
        status = "Taking a photo…"
        work = Task { @MainActor in
            defer { work = nil }
            do {
                let jpeg = try await model.media.photoForQuestion(conn)
                try Task.checkCancellation()
                guard model.conn === conn, conn.state.link == .ready else { throw PhotoProblem("Glasses disconnected.") }
                preview = UIImage(data: jpeg)
                status = "Asking ChatGPT…"
                answer = try await provider.ask(prompt, imageJPEG: jpeg)
                status = ""
            } catch { status = error.localizedDescription }
        }
    }
}
