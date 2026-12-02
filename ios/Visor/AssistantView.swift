import SwiftUI
import SafariServices

private struct LoginBrowser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

struct AssistantView: View {
    @ObservedObject var assistant: PhoneAssistant
    @ObservedObject var login = ChatGptSession.shared
    @State private var question = ""
    @State private var reply = ""
    @State private var busy = false
    var body: some View {
        Form {
            Section("ChatGPT account") {
                if let account = login.account {
                    Text(account)
                    Picker("Model", selection: $login.selection) {
                        ForEach(login.models, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    Button("Sign out") { login.signOut() }
                } else {
                    Button("Continue with ChatGPT") { login.begin() }
                }
                if !login.notice.isEmpty { Text(login.notice) }
            }
            Section("Hey Meta") {
                Toggle("Answer on glasses", isOn: $assistant.enabled)
                Text(assistant.status)
                ForEach(assistant.turns.indices, id: \.self) { Text(assistant.turns[$0]) }
            }
            Section("Ask ChatGPT") {
                TextField("Question", text: $question)
                Button("Ask") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do { reply = try await login.ask(question) }
                        catch { reply = "Could not get a reply." }
                    }
                }.disabled(busy || login.account == nil || question.isEmpty)
                if !reply.isEmpty { Text(reply) }
            }
        }
        .navigationTitle("Assistant")
        .task { await login.refresh() }
        .sheet(isPresented: Binding(get: { login.page != nil }, set: { if !$0 { login.cancel() } })) {
            if let url = login.page { LoginBrowser(url: url) }
        }
    }
}
