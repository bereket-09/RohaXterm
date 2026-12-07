import AppKit
import Foundation

/// `termdeck://ssh?host=192.0.2.10&port=22&user=ops&vpn=office`
/// opens that server: its saved session when one matches, otherwise a new SSH tab.
/// Used by VPN Hub's "SSH" buttons. Hosts and users are checked strictly so a link
/// can't smuggle ssh options (e.g. "-oProxyCommand=…").
@MainActor
enum DeepLink {
    private static let safe = #"^[A-Za-z0-9][A-Za-z0-9._-]{0,252}$"#

    static func handle(_ url: URL) {
        guard url.scheme == "termdeck", url.host == "ssh" else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value?.trimmingCharacters(in: .whitespaces) }

        guard let host = value("host"), host.range(of: safe, options: .regularExpression) != nil else { return }
        let user = value("user").flatMap { $0.range(of: safe, options: .regularExpression) != nil ? $0 : nil } ?? ""
        let port = value("port").flatMap(Int.init).flatMap { (1...65535).contains($0) ? $0 : nil }

        let saved = SessionStore.shared.library.sessions.first { s in
            s.kind == .ssh
                && (s.host == host || s.name == host)
                && (port == nil || s.port == port)
                && (user.isEmpty || s.username.isEmpty || s.username == user)
        }
        let session = saved ?? Session(name: user.isEmpty ? host : "\(user)@\(host)", kind: .ssh,
                                       host: host, port: port ?? 22, username: user)
        Activity.log(.admin, "deeplink-ssh", "Opened \(session.name) from VPN Hub",
                     detail: value("vpn").map { "VPN: \($0)" } ?? "", status: .info)
        open(session, attempt: 0)
    }

    private static func open(_ s: Session, attempt: Int) {
        NSApp.activate(ignoringOtherApps: true)
        if let w = WindowRegistry.all.first {
            w.open(s)
            return
        }
        // Launched by the link: wait for the first window to appear.
        guard attempt < 15 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            MainActor.assumeIsolated { open(s, attempt: attempt + 1) }
        }
    }
}
