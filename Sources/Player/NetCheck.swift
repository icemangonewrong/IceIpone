import Foundation
import Network

/// When video stops coming in: which part is down? Tries the phone's own cellular / Wi-Fi internet (going around the
/// VPN) and the Plex server the normal way (through WireGuard), and writes one line in the log.
enum NetCheck {
    static func run(server: URL, interfaces: [NWInterface.InterfaceType]) {
        let q = DispatchQueue(label: "ice.netcheck")
        let group = DispatchGroup()
        var lines: [String] = []
        var internet = false
        var plex = false
        for t in interfaces {
            group.enter()
            connect("1.1.1.1", 443, over: t, on: q) { ok in
                if ok { internet = true }
                lines.append("\(t == .cellular ? "cellular" : "wifi") internet \(ok ? "works" : "doesn't answer")")
                group.leave()
            }
        }
        if let host = server.host {
            group.enter()
            connect(host, UInt16(server.port ?? (server.scheme == "https" ? 443 : 80)), over: nil, on: q) { ok in
                plex = ok
                group.leave()
            }
        }
        group.notify(queue: q) {
            let verdict = plex ? "the server answers, but no video is coming from it"
                : internet ? "the phone has internet but can't reach the server: WireGuard or the server is down"
                : "the phone has no working internet"
            IceLog.info("CONNECTION CHECK: \(verdict) (\((lines + ["Plex server \(plex ? "answers" : "doesn't answer")"]).joined(separator: ", ")))")
        }
    }

    /// Opens a plain connection (nothing is sent). `done` is called once, on `q`, within 6 s.
    private static func connect(_ host: String, _ port: UInt16, over type: NWInterface.InterfaceType?, on q: DispatchQueue,
                                done: @escaping (Bool) -> Void) {
        let params = NWParameters.tcp
        if let type { params.requiredInterfaceType = type }
        guard let p = NWEndpoint.Port(rawValue: port) else { q.async { done(false) }; return }
        let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: params)
        var finished = false
        func finish(_ ok: Bool) {
            guard !finished else { return }
            finished = true
            c.stateUpdateHandler = nil
            c.cancel()
            done(ok)
        }
        c.stateUpdateHandler = { st in
            switch st {
            case .ready: finish(true)
            case .failed, .cancelled: finish(false)
            default: break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 6) { finish(false) }
    }
}
