import AppKit
import CFreeRDPBridge

/// Headless connectivity check: `TermDeck --rdp-probe host[:port] [user] [password]`.
/// Prints the first terminal engine event and exits (0 = connected, 1 = failure).
enum RDPProbe {
    @MainActor static func run(_ target: String, user: String, password: String) -> Never {
        _ = NSApplication.shared
        let parts = target.split(separator: ":", maxSplits: 1).map(String.init)
        var s = Session(name: "probe", kind: .rdp, host: parts[0], port: parts.count > 1 ? Int(parts[1]) ?? 3389 : 3389, username: user)
        s.rdp.width = 1024; s.rdp.height = 768
        let engine = FreeRDPEngine()
        var code: Int32?
        engine.onEvent = { e in
            switch e {
            case .connecting: print("state: connecting")
            case .connected: print("state: connected"); code = 0
            case .desktopSize(let w, let h): print("desktop \(w)x\(h)")
            case .ended(let m): print("state: ended \(m ?? "")"); code = code ?? 1
            case .failed(let m): print("state: error: \(m)"); code = 1
            case .authFailed(let m): print("state: auth failed \(m ?? "")"); code = 1
            }
        }
        if ProcessInfo.processInfo.environment["TERMDECK_RDP_PROBE_CERT"] == "1" { RDPCertPrompt.probeAnswer = 1 }
        do { try engine.connect(s, password: password) } catch { print("start error: \(error)"); exit(2) }
        let deadline = Date().addingTimeInterval(25)
        while code == nil, Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1)) }
        if code == nil { print("state: timeout") }
        if code == 0 {
            let end = Date().addingTimeInterval(4)
            while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1)) }
            if let h = engine.handle {
                var w: Int32 = 0, ht: Int32 = 0, st: Int32 = 0
                td_rdp_lock(h)
                var lit = 0
                if let p = td_rdp_buffer(h, &w, &ht, &st) {
                    for i in stride(from: 0, to: Int(st) * Int(ht), by: 4 * 97) where p[i] | p[i + 1] | p[i + 2] != 0 { lit += 1 }
                }
                td_rdp_unlock(h)
                print("buffer \(w)x\(ht) stride \(st), sampled non-black pixels: \(lit)")
                td_rdp_resize(h, 1200, 800)
                let e2 = Date().addingTimeInterval(2)
                while Date() < e2 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1)) }
            }
        }
        engine.disconnect()
        fflush(stdout)
        exit(code ?? 3)
    }
}
