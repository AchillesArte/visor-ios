import Foundation
import Network

/// Explains why the iPhone cannot reach the glasses over Wi-Fi.
/// It opens a Network.framework connection to the same address beside the BSD socket and logs every state.
/// Network.framework reports a Local Network privacy refusal as an explicit reason; a BSD socket only times out.
enum LocalLinkProbe {
    private static let queue = DispatchQueue(label: "visor.locallinkprobe")

    static func run(host: String, port: Int, seconds: Double = 12, say: @escaping (String) -> Void) {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: params)
        let started = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        conn.pathUpdateHandler = { path in
            let ifs = path.availableInterfaces.map { "\($0.name)/\(kind($0.type))" }.joined(separator: ",")
            say("probe: path \(path.status) reason \(reason(path)) interfaces [\(ifs)] at \(ms()) ms")
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let via = conn.currentPath?.availableInterfaces.first?.name ?? "?"
                say("probe: TCP \(host):\(port) ANSWERED via \(via) after \(ms()) ms")
                conn.cancel()
            case let .waiting(error):
                say("probe: waiting (\(error)) reason \(conn.currentPath.map(reason) ?? "none") at \(ms()) ms")
            case let .failed(error):
                say("probe: failed (\(error)) at \(ms()) ms")
            default: break
            }
        }
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + seconds) {
            if conn.state != .cancelled { say("probe: no answer from \(host):\(port) after \(Int(seconds)) s"); conn.cancel() }
        }
    }

    /// Sends one UDP packet to the hotspot's broadcast address so iOS shows the Local Network prompt early.
    static func primePermission(say: @escaping (String) -> Void) {
        let conn = NWConnection(host: "172.20.10.15", port: 9, using: .udp)
        conn.stateUpdateHandler = { state in
            if case let .waiting(error) = state { say("probe: local network prime waiting (\(error)) reason \(conn.currentPath.map(reason) ?? "none")") }
            if case .ready = state { conn.send(content: Data([0]), completion: .contentProcessed { _ in conn.cancel() }) }
        }
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { conn.cancel() }
    }

    private static func reason(_ path: NWPath) -> String {
        switch path.unsatisfiedReason {
        case .notAvailable: return "none"
        case .cellularDenied: return "cellularDenied"
        case .wifiDenied: return "wifiDenied"
        case .localNetworkDenied: return "LOCAL NETWORK DENIED (Settings > Visor > Local Network)"
        @unknown default: return "other"
        }
    }

    private static func kind(_ t: NWInterface.InterfaceType) -> String {
        switch t {
        case .wifi: return "wifi"
        case .cellular: return "cell"
        case .wiredEthernet: return "wired"
        case .loopback: return "loop"
        case .other: return "other"
        @unknown default: return "?"
        }
    }
}
