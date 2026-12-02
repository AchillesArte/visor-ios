import Foundation
import Network
import SwiftUI
import VisorCore

@MainActor
final class ChatGptSession: ObservableObject {
    static let shared = ChatGptSession()
    @Published private(set) var account: String?
    @Published private(set) var models: [ChatGptPlan.Model] = []
    @Published var selection = UserDefaults.standard.string(forKey: "assistant.chatgpt.model") ?? "" {
        didSet { UserDefaults.standard.set(selection, forKey: "assistant.chatgpt.model") }
    }
    @Published var page: URL?
    @Published var notice = ""
    private let plan: ChatGptPlan?
    private var listener: NWListener?
    private var expiry: Task<Void, Never>?

    private init() {
        do {
            let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            plan = try ChatGptPlan(file: folder.appendingPathComponent("chatgpt.sealed"), sealer: KeychainIdentitySealer(account: "chatgpt-plan-key"))
            account = plan?.account
        } catch {
            plan = nil
            notice = "The secure account store could not be opened."
        }
    }

    func begin() {
        cancel()
        guard let plan else { return }
        do {
            let tcp = NWParameters.tcp
            tcp.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let server = try NWListener(using: tcp)
            listener = server
            server.newConnectionHandler = { [weak self] client in
                client.start(queue: .main)
                Task { @MainActor in self?.read(client, server: server, prefix: Data()) }
            }
            server.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.listener === server else { return }
                    switch state {
                    case .ready:
                        guard let port = server.port else { self.cancel(); return }
                        do { self.page = try plan.begin(port: port.rawValue) }
                        catch { self.cancel(); self.notice = "Could not start sign-in." }
                    case .failed: self.cancel(); self.notice = "The local sign-in listener failed."
                    default: break
                    }
                }
            }
            server.start(queue: .main)
            expiry = Task {
                try? await Task.sleep(for: .seconds(600))
                guard !Task.isCancelled else { return }
                cancel()
                notice = "Sign-in expired. Please start again."
            }
        } catch { notice = "Could not open a local sign-in listener." }
    }

    private func read(_ client: NWConnection, server: NWListener, prefix: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, complete, error in
            Task { @MainActor in
                let bytes = prefix + (data ?? Data())
                guard self.listener === server, error == nil, bytes.count <= 16384 else { client.cancel(); return }
                guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                    if complete { client.cancel() } else { self.read(client, server: server, prefix: bytes) }
                    return
                }
                let parts = String(decoding: bytes[..<end.lowerBound], as: UTF8.self)
                    .components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
                guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/auth/callback?"),
                      let plan = self.plan else { client.cancel(); return }
                let target = String(parts[1])
                let ok = await Task.detached { () -> Bool in
                    do { try plan.finish(callback: target); return true } catch { return false }
                }.value
                let body = ok ? "Signed in. Return to Visor." : "Sign-in failed. Return to Visor."
                let response = "HTTP/1.1 \(ok ? "200 OK" : "400 Bad Request")\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
                client.send(content: Data(response.utf8), completion: .contentProcessed { _ in client.cancel() })
                guard self.listener === server else { return }
                self.cancel()
                self.notice = body
                self.account = plan.account
                if ok { await self.refresh() }
            }
        }
    }

    func cancel() {
        expiry?.cancel()
        listener?.cancel()
        listener = nil
        page = nil
        plan?.cancel()
    }

    func signOut() {
        cancel()
        do {
            try plan?.signOut()
            account = nil
            models = []
            selection = ""
            notice = ""
        } catch { notice = "Could not remove the saved sign-in." }
    }

    private func reportExpiredSession() {
        guard account != nil, plan?.account == nil else { return }
        account = nil
        models = []
        notice = "ChatGPT sign-in expired. Sign in again."
        CompanionNotice.post("sign-in", notice)
    }

    func refresh() async {
        defer { reportExpiredSession() }
        guard let plan, plan.account != nil else { return }
        do {
            models = try await plan.availableModels()
            if !models.contains(where: { $0.id == selection }) { selection = models.first?.id ?? "" }
        } catch { notice = "Could not load ChatGPT models." }
    }

    func ask(_ text: String, imageJPEG: Data? = nil) async throws -> String {
        defer { reportExpiredSession() }
        guard let plan, plan.account != nil else { throw PhoneError("Sign in to ChatGPT first.") }
        if models.isEmpty { await refresh() }
        guard !selection.isEmpty else { throw PhoneError("No ChatGPT model is available.") }
        var config = BrainSession.Config(.chatGPT, model: selection, api: ChatGptPlan.api, answerModel: selection)
        config.instructions = "Answer aloud in one or two short sentences. Describe visual details only when an image is attached."
        var context = BrainSession.Context(dateText: Date().formatted(), remember: { _ in }, forget: { _ in false })
        context.phone = true
        context.memoryTools = false
        return try await BrainSession().answer(text, config: config, context: context, image: imageJPEG,
                                               markCannotSearch: {}, exchange: plan.respond).text
    }
}

struct PhoneError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
