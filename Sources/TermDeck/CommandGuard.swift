import AppKit
import SwiftUI

/// Asks before a risky command (rm -r, reboot, DROP TABLE, kubectl delete…) runs on a
/// production server. It uses the same rules as the AI agent's approvals (CommandSafety).
///
/// A session counts as production when it is tagged "prod"/"production" or sits in a PROD
/// folder; each session can also be set to always or never ask.
enum CommandGuard {
    enum Mode: String, CaseIterable, Identifiable {
        case prod, all, off
        var id: String { rawValue }
        var label: String {
            switch self {
            case .prod: "Production sessions"
            case .all: "Every session"
            case .off: "Never"
            }
        }
    }

    static var mode: Mode { Mode(rawValue: UserDefaults.standard.string(forKey: "guard.mode") ?? "") ?? .prod }

    static func isProduction(_ s: Session) -> Bool {
        if s.tags.contains(where: { ["prod", "production", "prd", "live"].contains($0.lowercased()) }) { return true }
        return SessionLabel.envColor(s) == "red"
    }

    /// Whether commands typed into this session are checked.
    static func applies(to s: Session) -> Bool {
        guard s.kind != .local else { return s.commandGuard == .always }
        switch s.commandGuard {
        case .always: return true
        case .never: return false
        case .auto:
            switch mode {
            case .off: return false
            case .all: return true
            case .prod: return isProduction(s)
            }
        }
    }

    /// Risk labels for a command, ignoring a bare sudo (too common to ask about every time).
    static func risks(_ command: String) -> [String] {
        CommandSafety.findings(in: command).map(\.label).filter { $0 != "runs with sudo (root privileges)" }
    }

    /// The command the user just typed, from the echoed prompt line ("user@h:~$ rm -rf x" → "rm -rf x").
    static func typedCommand(fromPromptLine line: String) -> String {
        var s = line
        for marker in ["$ ", "# ", "> ", "% "] {
            if let r = s.range(of: marker, options: .backwards) { s = String(s[r.upperBound...]); break }
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// True if the command may run. Shows one confirmation on a production session when it is risky.
    @MainActor static func allow(_ command: String, in tab: TabItem, source: String = "command") -> Bool {
        guard applies(to: tab.session) else { return true }
        let r = risks(command)
        guard !r.isEmpty else { return true }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "Run this on \(tab.title)?"
        a.informativeText = (isProduction(tab.session) ? "This is a production session. " : "")
            + "The \(source) " + r.joined(separator: ", ") + ".\n\n" + String(command.prefix(400))
        a.addButton(withTitle: "Run It")
        a.addButton(withTitle: "Cancel")
        a.buttons.first?.hasDestructiveAction = true
        let ok = a.runModal() == .alertFirstButtonReturn
        Activity.log(.terminal, ok ? "guard-allowed" : "guard-blocked",
                     ok ? "Ran a risky command after confirming" : "Stopped a risky command",
                     session: tab.session, detail: Redactor(secrets: true, ips: false, hostnames: false).redact(String(command.prefix(400))).text,
                     status: ok ? .info : .failed)
        return ok
    }
}

/// Per-session override of the command guard.
enum GuardSetting: String, Codable, CaseIterable, Identifiable {
    case auto, always, never
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: "Automatic (production only)"
        case .always: "Always ask before risky commands"
        case .never: "Never ask"
        }
    }
}

struct CommandGuardSettings: View {
    @AppStorage("guard.mode") private var mode = CommandGuard.Mode.prod.rawValue
    var body: some View {
        Section("Command guard") {
            Picker("Ask before risky commands in", selection: $mode) {
                ForEach(CommandGuard.Mode.allCases) { Text($0.label).tag($0.rawValue) }
            }
            Text("Before rm -r, reboot, DROP TABLE, kubectl delete and similar commands run, RohaXterm asks to confirm. Production means a session tagged prod, or one in a PROD folder. You can override this for each session in its settings.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
