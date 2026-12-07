import AppKit
import SwiftUI

struct SessionEditor: View {
    @State var session: Session
    var onSave: (Session, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = SessionStore.shared
    @State private var password = ""
    @State private var jumpPassword = ""
    @State private var hasSaved = false
    @State private var hasJumpSaved = false
    @State private var folderText = ""
    @State private var section: Section = .general

    enum Section: String, CaseIterable, Identifiable {
        case general = "General", auth = "Authentication", network = "Network"
        case terminal = "Terminal", rdp = "Remote Desktop", aws = "AWS SSM", appearance = "Appearance", notes = "Notes"
        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .general: "slider.horizontal.3"
            case .auth: "key"
            case .network: "network"
            case .terminal: "terminal"
            case .rdp: "display"
            case .aws: "cloud"
            case .appearance: "paintpalette"
            case .notes: "note.text"
            }
        }
    }

    private var sections: [Section] {
        switch session.kind {
        case .rdp: [.general, .auth, .rdp, .appearance, .notes]
        case .ssm: [.general, .aws, .terminal, .appearance, .notes]
        default: [.general, .auth, .network, .terminal, .appearance, .notes]
        }
    }

    private var defaultKeepAlive: Int {
        UserDefaults.standard.object(forKey: "keepAlive") == nil ? 30 : UserDefaults.standard.integer(forKey: "keepAlive")
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(DS.hairline).frame(height: 1)
            HStack(spacing: 0) {
                sidebar
                Rectangle().fill(DS.hairline).frame(width: 1)
                Form { content }
                    .formStyle(.grouped)
                    .scrollContentBackground(.hidden)
                    .background(DS.panel)
                    .font(.system(size: 12))
                    .controlSize(.small)
            }
            Rectangle().fill(DS.hairline).frame(height: 1)
            footer
        }
        .background(DS.panel)
        .frame(width: 760, height: 560)
        
        .onAppear {
            folderText = session.folder.joined(separator: " › ")
            hasSaved = Vault.password(for: session.vaultAccount) != nil
            hasJumpSaved = !session.jumpHost.isEmpty && Vault.password(for: session.jumpVaultAccount) != nil
        }
        .onChange(of: session.kind) { old, new in
            if session.port == old.defaultPort { session.port = new.defaultPort }
            if !sections.contains(section) { section = .general }
        }
    }

    // MARK: Chrome

    private var header: some View {
        HStack(spacing: 12) {
            SessionBadge(symbol: session.symbol, color: session.color, size: 34, os: session.osLogo)
            VStack(alignment: .leading, spacing: 5) {
                TextField("Name", text: $session.name, prompt: Text(session.host.ifEmpty("Session name")))
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .semibold))
                Text(session.subtitle.isEmpty ? "New session" : session.subtitle)
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: $session.kind) {
                ForEach(SessionKind.allCases.filter { $0 != .local }) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 260)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(DS.chrome)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(sections) { s in
                Button { section = s } label: {
                    HStack(spacing: 8) {
                        Image(systemName: s.symbol).font(.system(size: 11)).frame(width: 16)
                            .foregroundStyle(section == s ? Color.accentColor : .secondary)
                        Text(s.rawValue).font(.system(size: 12))
                        Spacer()
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(section == s ? DS.selected : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(8)
        .frame(width: 160)
        .background(DS.rail)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(session.host.isEmpty ? "Host is required." : "Passwords are stored in the macOS Keychain, never in the session file.")
                .font(.system(size: 11)).foregroundStyle(session.host.isEmpty ? Color.orange : .secondary)
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Save") { save(connect: false) }.disabled(session.host.isEmpty)
            Button("Save & Connect") { save(connect: true) }
                .keyboardShortcut(.defaultAction)
                .disabled(session.host.isEmpty)
        }
        .controlSize(.small)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(DS.chrome)
    }

    // MARK: Sections

    @ViewBuilder private var content: some View {
        switch section {
        case .general: general
        case .auth: auth
        case .network: network
        case .terminal: terminal
        case .rdp: rdp
        case .aws: aws
        case .appearance: appearance
        case .notes: notes
        }
    }

    private var mono: Font { .system(size: 12, design: .monospaced) }

    private var general: some View {
        SwiftUI.Section("General") {
            TextField("Name", text: $session.name, prompt: Text(session.host.ifEmpty("My server")))
            HStack {
                TextField("Folder", text: $folderText, prompt: Text("Top level  (use › for subfolders)"))
                Menu {
                    Button("Top Level") { folderText = "" }
                    ForEach(store.library.folders.sorted { $0.lexicographicallyPrecedes($1) }, id: \.self) { f in
                        Button(f.joined(separator: " › ")) { folderText = f.joined(separator: " › ") }
                    }
                } label: { Image(systemName: "folder") }
                    .menuStyle(.borderlessButton).fixedSize()
            }
            if session.kind == .ssm {
                TextField("Target", text: $session.host, prompt: Text("i-0123456789abcdef0 (instance or managed node ID)")).font(mono)
            } else {
                TextField("Host", text: $session.host, prompt: Text("server.example.com or 10.0.0.5")).font(mono)
                TextField("Port", value: $session.port, format: .number.grouping(.never)).font(mono)
            }
            TextField("Tags", text: Binding(
                get: { session.tags.joined(separator: ", ") },
                set: { session.tags = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }),
                prompt: Text("e.g. db, smsc, primary (comma-separated)"))
        }
    }

    private var auth: some View {
        SwiftUI.Section("Authentication") {
            TextField("Username", text: $session.username).font(mono)
            SecureField("Password", text: $password,
                        prompt: Text(hasSaved ? "Saved in vault, leave blank to keep" : "Optional, saved in Keychain"))
            if hasSaved {
                Button("Forget saved password for \(session.vaultAccount)") {
                    Vault.delete(session.vaultAccount); hasSaved = false
                }
                .buttonStyle(.link).font(.system(size: 11))
            }
            if session.kind != .rdp {
                HStack {
                    TextField("Private key", text: $session.keyPath, prompt: Text("~/.ssh/id_ed25519 (optional)")).font(mono)
                    Button("Choose…") { pickKey { session.keyPath = $0 } }
                }
            }
        }
    }

    @ViewBuilder private var network: some View {
        SwiftUI.Section("Connection") {
            Picker("Keepalive", selection: $session.keepAlive) {
                Text("Default (\(defaultKeepAlive == 0 ? "off" : "\(defaultKeepAlive) s"))").tag(-1)
                Text("Off").tag(0)
                ForEach([15, 30, 60, 120, 300], id: \.self) { Text("\($0) s").tag($0) }
            }
            Toggle("X11 forwarding", isOn: $session.x11Forwarding)
            Toggle("Agent forwarding", isOn: $session.agentForwarding)
            Toggle("Compression", isOn: $session.compression)
            TextField("Extra ssh options", text: $session.extraArgs, prompt: Text("-L 8080:localhost:80")).font(mono)
            TextField("Startup command", text: $session.startupCommand, prompt: Text("sudo -i  or  tmux attach")).font(mono)
        }
        SwiftUI.Section("Jump host") {
            HStack {
                TextField("Host", text: $session.jumpHost, prompt: Text("bastion (optional)")).font(mono)
                TextField("Port", value: $session.jumpPort, format: .number.grouping(.never)).font(mono).frame(width: 60)
            }
            TextField("User", text: $session.jumpUser).font(mono)
            if !session.jumpHost.isEmpty {
                SecureField("Password", text: $jumpPassword,
                            prompt: Text(hasJumpSaved ? "Saved in vault" : "Optional"))
            }
            HStack {
                TextField("Key", text: $session.jumpKeyPath, prompt: Text("optional")).font(mono)
                Button("Choose…") { pickKey { session.jumpKeyPath = $0 } }
            }
        }
    }

    @ViewBuilder private var terminal: some View {
        SwiftUI.Section("Terminal") {
            Picker("Theme", selection: $session.themeID) {
                Text("Default").tag("")
                ForEach(TerminalTheme.all) { Text($0.name).tag($0.id) }
            }
            ThemePreview(theme: previewTheme, font: .monospacedSystemFont(ofSize: session.fontSize > 0 ? session.fontSize : 11, weight: .regular))
            HStack {
                Text("Font size")
                Spacer()
                Text(session.fontSize == 0 ? "Default" : "\(Int(session.fontSize)) pt")
                    .font(mono).foregroundStyle(.secondary)
                Stepper("", value: $session.fontSize, in: 0...32, step: 1).labelsHidden()
            }
            Toggle("Log output to ~/Library/Logs/TermDeck", isOn: $session.logOutput)
            Toggle("Add TermDeck shell aliases (ll, la… — Settings ▸ Terminal)", isOn: Binding(
                get: { !session.noShellAliases }, set: { session.noShellAliases = !$0 }))
        }
    }

    private var previewTheme: TerminalTheme {
        session.themeID.isEmpty ? AppSettings.shared.theme : TerminalTheme.named(session.themeID)
    }

    private var rdp: some View {
        SwiftUI.Section("Remote desktop") {
            TextField("Domain", text: $session.rdp.domain).font(mono)
            HStack {
                TextField("Width", value: $session.rdp.width, format: .number.grouping(.never)).font(mono)
                TextField("Height", value: $session.rdp.height, format: .number.grouping(.never)).font(mono)
                Text("0 × 0 fits the window").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Toggle("Share a Mac folder (Settings ▸ Connection chooses which)", isOn: $session.rdp.redirectDrives)
            Toggle("Share clipboard", isOn: $session.rdp.redirectClipboard)
            Toggle("Play remote audio", isOn: $session.rdp.redirectAudio)
            Toggle("Full screen", isOn: $session.rdp.fullscreen)
        }
    }

    private var aws: some View {
        SwiftUI.Section {
            HStack {
                TextField("Profile", text: $session.ssm.profile, prompt: Text("default")).font(mono)
                Menu {
                    ForEach(Self.awsProfiles(), id: \.self) { p in Button(p) { session.ssm.profile = p } }
                } label: { Image(systemName: "person.crop.circle") }
                    .menuStyle(.borderlessButton).fixedSize().help("Profiles from ~/.aws/config")
            }
            TextField("Region", text: $session.ssm.region, prompt: Text("profile default, e.g. eu-central-1")).font(mono)
            TextField("Shell", text: $session.ssm.shellCommand, prompt: Text("empty = account default shell document")).font(mono)
            TextField("Startup command", text: $session.startupCommand, prompt: Text("e.g. cd /srv/app (optional)")).font(mono)
        } header: {
            Text("AWS Systems Manager")
        } footer: {
            Text("TermDeck runs “aws ssm start-session” with AWS-StartInteractiveCommand, so it works when SSH over SSM is not allowed. Needs the AWS CLI and the Session Manager plugin. Tunnels through this session use SSM port forwarding. Tip: paste an “aws ssm start-session …” command into Quick Connect.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    /// Profile names from ~/.aws/config and ~/.aws/credentials (names only; nothing else is read).
    static func awsProfiles() -> [String] {
        var names = Set<String>()
        for f in ["config", "credentials"] {
            let path = (NSHomeDirectory() as NSString).appendingPathComponent(".aws/" + f)
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                guard t.hasPrefix("["), t.hasSuffix("]") else { continue }
                var n = String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if n.hasPrefix("profile ") { n = String(n.dropFirst(8)).trimmingCharacters(in: .whitespaces) }
                if !n.hasPrefix("sso-session"), !n.hasPrefix("services") { names.insert(n) }
            }
        }
        return names.sorted()
    }

    private var appearance: some View {
        SwiftUI.Section("Appearance") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Color").font(.system(size: 11)).foregroundStyle(.secondary)
                ColorPickerRow(selection: $session.color)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Icon").font(.system(size: 11)).foregroundStyle(.secondary)
                IconGrid(selection: $session.icon, color: session.color, defaultSymbol: session.kind.symbol)
            }
        }
    }

    private var notes: some View {
        SwiftUI.Section("Notes") {
            TextEditor(text: $session.notes)
                .font(.system(size: 12, design: .monospaced))
                .frame(minHeight: 200)
        }
    }

    // MARK: Actions

    private func save(connect: Bool) {
        var s = session
        s.host = s.host.trimmingCharacters(in: .whitespaces)
        s.username = s.username.trimmingCharacters(in: .whitespaces)
        if s.name.trimmingCharacters(in: .whitespaces).isEmpty { s.name = s.host }
        s.folder = folderText.components(separatedBy: "›").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !password.isEmpty { Vault.setPassword(password, for: s.vaultAccount) }
        if !jumpPassword.isEmpty, !s.jumpHost.isEmpty { Vault.setPassword(jumpPassword, for: s.jumpVaultAccount) }
        onSave(s, connect)
        dismiss()
    }

    private func pickKey(_ set: (String) -> Void) {
        let p = NSOpenPanel()
        p.showsHiddenFiles = true
        p.directoryURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh")
        if p.runModal() == .OK, let u = p.url {
            set(u.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
        }
    }
}
