import Foundation
import Network

/// Lets the PC drive tests over USB with no taps on the phone.
/// The PC drops a JSON command into Documents/commands/next.json through House Arrest.
/// The app runs it, then writes Documents/commands/result-<time>.json and deletes the command.
/// Commands: {"cmd":"connect"} {"cmd":"live","route":"Personal Hotspot","seconds":40}
///           {"cmd":"stop"} {"cmd":"sweep","prefix":"172.20.10.","ports":[20203,1]}
@MainActor
final class RemoteControl {
    static let shared = RemoteControl()
    private var started = false
    private var busy = false
    private weak var model: VisorModel?

    private var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("commands", isDirectory: true)
    }

    func start(_ model: VisorModel) {
        self.model = model
        guard !started else { return }
        started = true
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await self?.poll()
            }
        }
    }

    private func poll() async {
        guard !busy, let model else { return }
        let file = folder.appendingPathComponent("next.json")
        guard let data = try? Data(contentsOf: file) else { return }
        try? FileManager.default.removeItem(at: file)
        guard let cmd = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let name = cmd["cmd"] as? String else { return }
        busy = true
        defer { busy = false }
        var out: [String] = []
        func note(_ s: String) { out.append(s); model.say("remote: " + s) }
        note("command \(name) \(String(data: data, encoding: .utf8) ?? "")")
        let started = Date()
        switch name {
        case "connect":
            if model.link != "READY" { model.connect() }
            for _ in 0..<40 where model.link != "READY" { try? await Task.sleep(nanoseconds: 500_000_000) }
            note("link \(model.link) \(model.reason)")
        case "stop":
            await model.livePreview.stop()
            note("live \(model.livePreview.message)")
        case "live":
            let live = model.livePreview
            if let r = cmd["route"] as? String, let route = PreviewRoute(rawValue: r) { live.route = route }
            if model.link != "READY" { model.connect() }
            for _ in 0..<40 where model.link != "READY" { try? await Task.sleep(nanoseconds: 500_000_000) }
            note("link \(model.link) route \(live.route.rawValue)")
            model.showLiveTab = true
            try? await Task.sleep(nanoseconds: 700_000_000)
            live.start()
            let seconds = cmd["seconds"] as? Int ?? 40
            var seen = 0
            var idle = 0
            for _ in 0..<(seconds * 2) {
                try? await Task.sleep(nanoseconds: 500_000_000)
                for s in live.trail.dropFirst(seen) { note("trail: " + s) }
                seen = live.trail.count
                if !live.receivedFormat.isEmpty, live.framesShown > 0 { note("VIDEO: \(live.receivedFormat)"); break }
                idle = live.active ? 0 : idle + 1
                if idle >= 6 { break }
            }
            if live.framesShown > 0, let start = live.sessionStartedAt, let first = live.firstFrameAt {
                note(String(format: "first frame %.2fs after start", first.timeIntervalSince(start)))
                let hold = cmd["hold"] as? Int ?? 8
                let f0 = live.framesShown, t0 = Date()
                try? await Task.sleep(nanoseconds: UInt64(hold) * 1_000_000_000)
                let fps = Double(live.framesShown - f0) / Date().timeIntervalSince(t0)
                note(String(format: "FRAMES: %d shown, %.1f fps over %ds, decoder failures %d, link %@",
                            live.framesShown, fps, hold, live.decoderFailures, model.link))
                if let shot = live.snapshot() {
                    let name = "frame-\(Int(Date().timeIntervalSince1970)).jpg"
                    try? shot.jpeg.write(to: folder.appendingPathComponent(name))
                    note(String(format: "SNAPSHOT: %@ %@ mean brightness %.0f/255, %d bytes", name, shot.size, shot.luma, shot.jpeg.count))
                } else { note("SNAPSHOT: none (layer shows no picture)") }
            } else { note("FRAMES: 0 shown") }
            note("message: \(live.message) active \(live.active) running route \(live.current.rawValue) format \(live.receivedFormat)")
            if cmd["keep"] as? Bool != true { await live.stop() }
        case "sweep":
            let prefix = cmd["prefix"] as? String ?? "172.20.10."
            let ports = cmd["ports"] as? [Int] ?? [20203, 1]
            let hosts = (cmd["hosts"] as? [Int]) ?? Array(1...14)
            let results = await Self.sweep(prefix: prefix, hosts: hosts, ports: ports, timeout: cmd["timeout"] as? Double ?? 4)
            for r in results { note(r) }
        default:
            note("unknown command")
        }
        note("took \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        let stamp = Int(Date().timeIntervalSince1970)
        let result: [String: Any] = ["cmd": name, "lines": out, "link": model.link]
        if let json = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted]) {
            try? json.write(to: folder.appendingPathComponent("result-\(stamp).json"))
        }
    }

    /// TCP-connects to every host and port at once. "refused" proves a host is on the network; "timeout" does not.
    nonisolated static func sweep(prefix: String, hosts: [Int], ports: [Int], timeout: Double) async -> [String] {
        await withTaskGroup(of: String.self) { group in
            for h in hosts { for p in ports { group.addTask { await probe("\(prefix)\(h)", p, timeout) } } }
            var all: [String] = []
            for await r in group { all.append(r) }
            return all.sorted()
        }
    }

    nonisolated static func probe(_ host: String, _ port: Int, _ timeout: Double) async -> String {
        await withCheckedContinuation { (k: CheckedContinuation<String, Never>) in
            let queue = DispatchQueue(label: "visor.sweep")
            let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
            let once = Once()
            let t0 = Date()
            let finish: @Sendable (String) -> Void = { s in
                guard once.claim() else { return }
                conn.cancel()
                k.resume(returning: "\(host):\(port) \(s) \(Int(Date().timeIntervalSince(t0) * 1000))ms")
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish("OPEN")
                case let .waiting(e), let .failed(e):
                    if case let .posix(code) = e, code == .ECONNREFUSED { finish("REFUSED(host up)") }
                    else if case let .posix(code) = e { finish("error \(code)") }
                    else { finish("error \(e)") }
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish("timeout") }
        }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if used { return false }; used = true; return true }
}
