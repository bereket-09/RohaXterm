import AppKit
import SwiftUI

/// Settings → AI Agents.
struct AgentSettingsView: View {
    @AppStorage(AgentPolicy.defaultsKeys.enabled) private var enabled = false
    @AppStorage(AgentPolicy.defaultsKeys.mode) private var mode = AgentMode.readOnly.rawValue
    @State private var blocked: Set<String> = Set(UserDefaults.standard.stringArray(forKey: AgentPolicy.defaultsKeys.blocked) ?? [])
    @ObservedObject private var status = AgentStatus.shared
    @ObservedObject private var store = SessionStore.shared
    @State private var claudeState: String?
    @State private var claudeBusy = false
    @State private var copied: String?

    private var exe: String { Bundle.main.executablePath ?? "/Applications/RohaXterm.app/Contents/MacOS/TermDeck" }
    private var claudeCommand: String { "claude mcp add --scope user termdeck -- \(SSHCommand.shellQuote(exe)) --mcp" }
    private var desktopJSON: String {
        """
        "termdeck": {
          "command": "\(exe)",
          "args": ["--mcp"]
        }
        """
    }
    private var topFolders: [String] {
        var seen = Set<String>(), out: [String] = []
        for f in store.library.folders.compactMap(\.first) + store.library.sessions.compactMap(\.folder.first) where !seen.contains(f) {
            seen.insert(f); out.append(f)
        }
        return out.sorted { FolderLabel.clean($0).localizedCaseInsensitiveCompare(FolderLabel.clean($1)) == .orderedAscending }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $enabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let AI tools use my sessions")
                        Text("Claude Code, VS Code, Claude Desktop, Cursor and other MCP clients can list your servers and run commands through RohaXterm, with no tab open and no password prompts. Passwords and keys stay in RohaXterm's vault; the AI never sees them.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle().fill(!enabled ? Color.gray : status.bridges > 0 ? .green : .orange).frame(width: 7, height: 7)
                        Text(statusText).foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }
                if let r = status.running {
                    Label("\(r.client) is running “\(AgentService.short(r.command))” on \(r.session)", systemImage: "bolt.fill")
                        .font(.caption).foregroundStyle(Color.accentColor)
                }
            }

            Section("When to ask me") {
                Picker("Approval", selection: $mode) {
                    ForEach(AgentMode.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.radioGroup)
                Text("Destructive commands (rm -rf, reboot, mkfs, DROP TABLE, docker rm …) always ask, in every mode. Approvals appear as a floating RohaXterm window and time out after 3 minutes. “Allow for 30 min” trusts one AI conversation on one server for a while; sudo and anything touching credentials (keys, .env, shadow …) still ask. Typing into a terminal always asks unless you trust everything.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !status.activeGrants.isEmpty {
                    HStack {
                        Text("\(status.activeGrants.count) temporary permission\(status.activeGrants.count == 1 ? "" : "s") active")
                            .font(.caption)
                        Spacer()
                        Button("Revoke All") { status.revokeAll() }.controlSize(.small)
                    }
                }
            }

            Section("Connect an AI tool") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Claude Code").fontWeight(.medium)
                        Spacer()
                        if claudeBusy { ProgressView().controlSize(.small) }
                        Button("Add to Claude Code") { addToClaudeCode() }.disabled(claudeBusy || Self.claudePath == nil)
                    }
                    codeRow(claudeCommand, id: "claude")
                    if let s = claudeState { Text(s).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                    if Self.claudePath == nil {
                        Text("The claude command wasn't found; run the line above in a terminal where it is installed.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Claude Desktop, Cursor, VS Code and others").fontWeight(.medium)
                    Text("Add this under \"mcpServers\" (Claude Desktop, Cursor) or \"servers\" (VS Code mcp.json):")
                        .font(.caption).foregroundStyle(.secondary)
                    codeRow(desktopJSON, id: "json")
                }
            }

            Section {
                if topFolders.isEmpty { Text("No folders yet.").foregroundStyle(.secondary) }
                ForEach(topFolders, id: \.self) { f in
                    Toggle(FolderLabel.clean(f), isOn: Binding(
                        get: { !blocked.contains(f) },
                        set: { on in
                            var b = blocked
                            if on { b.remove(f) } else { b.insert(f) }
                            setBlocked(b)
                        }))
                }
                Text("Sessions in a switched-off folder are invisible to AI tools and can't be used, even by id. Local shell tabs are never available to AI tools.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                HStack {
                    Text("Folders AI tools can see")
                    Spacer()
                    Button("All") { setBlocked([]) }.buttonStyle(.link)
                    Button("None") { setBlocked(Set(topFolders)) }.buttonStyle(.link)
                }
            }

            Section("Tools offered") {
                ForEach(AgentTools.definitions.indices, id: \.self) { i in
                    let d = AgentTools.definitions[i]
                    LabeledContent {
                        Text(d["description"] as? String ?? "").font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing).frame(maxWidth: 380, alignment: .trailing)
                    } label: {
                        Text(d["name"] as? String ?? "").font(.system(.callout, design: .monospaced))
                    }
                }
                Text("Every call is recorded in the Activity Center under AI.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func setBlocked(_ b: Set<String>) {
        blocked = b
        UserDefaults.standard.set(Array(b).sorted(), forKey: AgentPolicy.defaultsKeys.blocked)
    }

    private var statusText: String {
        guard enabled else { return "Off — AI tools get a message asking you to turn this on" }
        var t = status.bridges == 0 ? "On — no AI tool connected right now" : "On — \(status.bridges) AI tool connection\(status.bridges == 1 ? "" : "s")"
        if let c = status.lastClient, let d = status.lastSeen { t += " · last: \(c), \(d.formatted(.relative(presentation: .named)))" }
        return t
    }

    private func codeRow(_ text: String, id: String) -> some View {
        HStack(alignment: .top) {
            Text(text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(copied == id ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = id
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == id { copied = nil } }
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    static var claudePath: String? {
        let home = NSHomeDirectory()
        return ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func addToClaudeCode() {
        guard let claude = Self.claudePath else { return }
        claudeBusy = true; claudeState = nil
        let exe = exe
        Task.detached {
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
            let existing = await AgentExec.process(claude, ["mcp", "get", "termdeck"], env: env, stdin: nil, timeout: 20)
            let msg: String
            if existing.code == 0 && existing.out.contains(exe) {
                msg = "Already added to Claude Code (user scope). Start a new Claude Code session to use it."
            } else {
                if existing.code == 0 { _ = await AgentExec.process(claude, ["mcp", "remove", "--scope", "user", "termdeck"], env: env, stdin: nil, timeout: 20) }
                let r = await AgentExec.process(claude, ["mcp", "add", "--scope", "user", "termdeck", "--", exe, "--mcp"], env: env, stdin: nil, timeout: 30)
                msg = r.code == 0 ? "Added to Claude Code for all projects. Start a new Claude Code session (or run /mcp) to use it."
                    : "claude mcp add failed: " + (r.err + r.out).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            await MainActor.run { claudeState = msg; claudeBusy = false }
        }
    }
}
