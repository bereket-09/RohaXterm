import AppKit
import SwiftUI
import SwiftTerm

typealias SwiftTermColor = SwiftTerm.Color

struct TerminalTheme: Identifiable, Hashable {
    var id: String
    var name: String
    var foreground: NSColor
    var background: NSColor
    var cursor: NSColor
    var selection: NSColor
    /// 16 ANSI colors as hex strings (normal 0–7, bright 8–15).
    var ansi: [String]

    static func hex(_ s: String) -> NSColor {
        var v: UInt64 = 0
        Scanner(string: s.replacingOccurrences(of: "#", with: "")).scanHexInt64(&v)
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                       blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    var palette: [SwiftTermColor] { ansi.map { Self.hex($0).swiftTermColor } }
    var isLight: Bool { (background.usingColorSpace(.sRGB)?.brightnessComponent ?? 0) > 0.6 }

    private static func t(_ id: String, _ name: String, fg: String, bg: String, cursor: String, sel: String, _ ansi: [String]) -> TerminalTheme {
        TerminalTheme(id: id, name: name, foreground: hex(fg), background: hex(bg), cursor: hex(cursor), selection: hex(sel), ansi: ansi)
    }

    static let all: [TerminalTheme] = [
        t("deck", "Deck (default)", fg: "#E6E6E6", bg: "#16181D", cursor: "#7AA2F7", sel: "#2F4A75",
          ["#1E2128", "#F7768E", "#9ECE6A", "#E0AF68", "#7AA2F7", "#BB9AF7", "#7DCFFF", "#C0CAF5",
           "#4E5566", "#FF8FA3", "#B9F27C", "#FFC777", "#8DB4FF", "#CBA6F7", "#9DE0FF", "#FFFFFF"]),
        t("classic", "Classic (MobaXterm-like)", fg: "#ECECEC", bg: "#1E1E1E", cursor: "#B4B4C0", sel: "#466EA0",
          ["#000000", "#CD3131", "#0DBC79", "#E5E510", "#2472C8", "#BC3FBC", "#11A8CD", "#E5E5E5",
           "#666666", "#F14C4C", "#23D18B", "#F5F543", "#3B8EEA", "#D670D6", "#29B8DB", "#FFFFFF"]),
        t("tokyo", "Tokyo Night", fg: "#C0CAF5", bg: "#1A1B26", cursor: "#C0CAF5", sel: "#33467C",
          ["#15161E", "#F7768E", "#9ECE6A", "#E0AF68", "#7AA2F7", "#BB9AF7", "#7DCFFF", "#A9B1D6",
           "#414868", "#F7768E", "#9ECE6A", "#E0AF68", "#7AA2F7", "#BB9AF7", "#7DCFFF", "#C0CAF5"]),
        t("dracula", "Dracula", fg: "#F8F8F2", bg: "#282A36", cursor: "#F8F8F2", sel: "#44475A",
          ["#21222C", "#FF5555", "#50FA7B", "#F1FA8C", "#BD93F9", "#FF79C6", "#8BE9FD", "#F8F8F2",
           "#6272A4", "#FF6E6E", "#69FF94", "#FFFFA5", "#D6ACFF", "#FF92DF", "#A4FFFF", "#FFFFFF"]),
        t("nord", "Nord", fg: "#D8DEE9", bg: "#2E3440", cursor: "#D8DEE9", sel: "#434C5E",
          ["#3B4252", "#BF616A", "#A3BE8C", "#EBCB8B", "#81A1C1", "#B48EAD", "#88C0D0", "#E5E9F0",
           "#4C566A", "#BF616A", "#A3BE8C", "#EBCB8B", "#81A1C1", "#B48EAD", "#8FBCBB", "#ECEFF4"]),
        t("gruvbox", "Gruvbox Dark", fg: "#EBDBB2", bg: "#282828", cursor: "#EBDBB2", sel: "#504945",
          ["#282828", "#CC241D", "#98971A", "#D79921", "#458588", "#B16286", "#689D6A", "#A89984",
           "#928374", "#FB4934", "#B8BB26", "#FABD2F", "#83A598", "#D3869B", "#8EC07C", "#EBDBB2"]),
        t("onedark", "One Dark", fg: "#ABB2BF", bg: "#21252B", cursor: "#528BFF", sel: "#3E4451",
          ["#282C34", "#E06C75", "#98C379", "#E5C07B", "#61AFEF", "#C678DD", "#56B6C2", "#ABB2BF",
           "#5C6370", "#E06C75", "#98C379", "#E5C07B", "#61AFEF", "#C678DD", "#56B6C2", "#FFFFFF"]),
        t("solarized", "Solarized Dark", fg: "#93A1A1", bg: "#002B36", cursor: "#93A1A1", sel: "#073642",
          ["#073642", "#DC322F", "#859900", "#B58900", "#268BD2", "#D33682", "#2AA198", "#EEE8D5",
           "#586E75", "#CB4B16", "#93A1A1", "#839496", "#657B83", "#6C71C4", "#93A1A1", "#FDF6E3"]),
        t("phosphor", "Phosphor Green", fg: "#78FF8C", bg: "#080C08", cursor: "#78FF8C", sel: "#1E5028",
          ["#0A140A", "#5AFF5A", "#78FF8C", "#AAFF78", "#50D264", "#64FF96", "#8CFFAA", "#78FF8C",
           "#2D5A32", "#78FF78", "#A0FFB4", "#C8FFA0", "#78E68C", "#8CFFB4", "#B4FFC8", "#DCFFE6"]),
        t("paper", "Paper (light)", fg: "#2B2B2B", bg: "#FAFAF7", cursor: "#3C3C3C", sel: "#BED7F5",
          ["#2B2B2B", "#C91B00", "#00A600", "#A68A00", "#0225C7", "#B000B0", "#00A0A0", "#BFBFBF",
           "#686868", "#E50000", "#00C000", "#C7A500", "#3B5BFF", "#D000D0", "#00C5C5", "#FFFFFF"]),
        t("github", "GitHub Light", fg: "#24292F", bg: "#FFFFFF", cursor: "#0969DA", sel: "#B6D7FF",
          ["#24292F", "#CF222E", "#116329", "#4D2D00", "#0969DA", "#8250DF", "#1B7C83", "#6E7781",
           "#57606A", "#A40E26", "#1A7F37", "#633C01", "#218BFF", "#A475F9", "#3192AA", "#8C959F"]),
    ]

    static func named(_ id: String) -> TerminalTheme { all.first { $0.id == id } ?? all[0] }
}

/// User preferences, shared by all windows. Changes are pushed to open terminals.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    static let systemMono = "System Mono (SF Mono)"

    @Published var fontName: String { didSet { d.set(fontName, forKey: "fontName"); changed() } }
    @Published var fontSize: Double { didSet { d.set(fontSize, forKey: "fontSize"); changed() } }
    @Published var lineSpacing: Double { didSet { d.set(lineSpacing, forKey: "lineSpacing"); changed() } }
    @Published var themeID: String { didSet { d.set(themeID, forKey: "themeID"); changed() } }
    @Published var copyOnSelect: Bool { didSet { d.set(copyOnSelect, forKey: "copyOnSelect") } }
    @Published var rightClickPaste: Bool { didSet { d.set(rightClickPaste, forKey: "rightClickPaste") } }
    @Published var optionAsMeta: Bool { didSet { d.set(optionAsMeta, forKey: "optionAsMeta"); changed() } }
    @Published var confirmCloseLive: Bool { didSet { d.set(confirmCloseLive, forKey: "confirmCloseLive") } }
    @Published var sftpFollowsTerminal: Bool { didSet { d.set(sftpFollowsTerminal, forKey: "sftpFollowsTerminal") } }
    /// OSC 52: let programs on the server set the Mac clipboard (tmux/vim copy). Off by default.
    @Published var allowRemoteClipboard: Bool { didSet { d.set(allowRemoteClipboard, forKey: "allowRemoteClipboard") } }
    @Published var showHiddenFiles: Bool { didSet { d.set(showHiddenFiles, forKey: "showHiddenFiles") } }
    /// The Mac folder RDP sessions see as drive "Mac" when "Share a Mac folder" is on:
    /// "shared" = ~/TermDeck Shared (default), "home" = the whole home folder, "custom" = rdpShareCustomPath.
    @Published var rdpShareMode: String { didSet { d.set(rdpShareMode, forKey: "rdpShareMode") } }
    @Published var rdpShareCustomPath: String { didSet { d.set(rdpShareCustomPath, forKey: "rdpShareCustomPath") } }

    static var rdpDefaultShare: String { (NSHomeDirectory() as NSString).appendingPathComponent("TermDeck Shared") }

    /// The folder to share with a remote desktop, created if needed. A Windows server can read and
    /// write everything in it, so the default is a dedicated folder, not the home folder
    /// (which holds ~/.ssh, ~/.aws and TermDeck's own data).
    var rdpSharePath: String {
        switch rdpShareMode {
        case "home": return NSHomeDirectory()
        case "custom" where !rdpShareCustomPath.isEmpty && FileManager.default.fileExists(atPath: rdpShareCustomPath):
            return rdpShareCustomPath
        default:
            let p = Self.rdpDefaultShare
            try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return p
        }
    }
    @Published var downloadFolder: String { didSet { d.set(downloadFolder, forKey: "downloadFolder") } }
    @Published var keepAlive: Int { didSet { d.set(keepAlive, forKey: "keepAlive") } }
    @Published var keepAliveCount: Int { didSet { d.set(keepAliveCount, forKey: "keepAliveCount") } }
    @Published var showServerBar: Bool { didSet { d.set(showServerBar, forKey: "showServerBar") } }
    @Published var autoReconnect: Bool { didSet { d.set(autoReconnect, forKey: "autoReconnect") } }
    @Published var offerSaveQuickConnect: Bool { didSet { d.set(offerSaveQuickConnect, forKey: "offerSaveQuickConnect") } }
    @Published var terminalPadding: Double { didSet { d.set(terminalPadding, forKey: "terminalPadding"); changed() } }
    @Published var cursorBlink: Bool { didSet { d.set(cursorBlink, forKey: "cursorBlink"); changed() } }
    @Published var bellSound: Bool { didSet { d.set(bellSound, forKey: "bellSound") } }
    /// "system", "light" or "dark".
    @Published var appearance: String { didSet { d.set(appearance, forKey: "appearance"); applyAppearance(); changed() } }
    /// Terminal theme used while the app is in light mode (when matching is on).
    @Published var lightThemeID: String { didSet { d.set(lightThemeID, forKey: "lightThemeID"); changed() } }
    @Published var openFilesOnDoubleClick: Bool { didSet { d.set(openFilesOnDoubleClick, forKey: "openFilesOnDoubleClick") } }
    @Published var sidebarFollowsTab: Bool { didSet { d.set(sidebarFollowsTab, forKey: "sidebarFollowsTab") } }
    @Published var vaultRequireAuth: Bool { didSet { d.set(vaultRequireAuth, forKey: "vaultRequireAuth"); if !vaultRequireAuth { VaultGate.shared.lockNow() } } }
    @Published var vaultGraceMinutes: Int { didSet { d.set(vaultGraceMinutes, forKey: "vaultGraceMinutes") } }
    /// "right" (own panel beside the terminal) or "left" (inside the side panel).
    @Published var aiPanelPosition: String { didSet { d.set(aiPanelPosition, forKey: "aiPanelPosition") } }
    var aiOnRight: Bool { aiPanelPosition != "left" }
    /// "top": icon row at the top of the sidebar. "rail": the classic MobaXterm-style vertical icon bar on the left.
    @Published var navigatorStyle: String { didSet { d.set(navigatorStyle, forKey: "navigatorStyle") } }
    var useIconRail: Bool { navigatorStyle == "rail" }
    @Published var matchTerminalToAppearance: Bool { didSet { d.set(matchTerminalToAppearance, forKey: "matchTerminalToAppearance"); changed() } }
    /// Shell aliases typed into each new SSH / SSM session (never written to the server).
    @Published var shellAliasesEnabled: Bool { didSet { d.set(shellAliasesEnabled, forKey: "shellAliasesEnabled") } }
    @Published var shellAliases: [ShellAlias] {
        didSet { d.set(try? JSONEncoder().encode(shellAliases), forKey: "shellAliases") }
    }

    init() {
        d.register(defaults: [
            "fontName": Self.systemMono, "fontSize": 13.0, "lineSpacing": 1.0, "themeID": "deck",
            "copyOnSelect": true, "rightClickPaste": true, "optionAsMeta": true,
            "confirmCloseLive": true, "sftpFollowsTerminal": false, "showHiddenFiles": false,
            "downloadFolder": (NSHomeDirectory() as NSString).appendingPathComponent("Downloads"),
            "keepAlive": 30, "keepAliveCount": 4, "showServerBar": true, "autoReconnect": false,
            "offerSaveQuickConnect": true, "terminalPadding": 8.0, "cursorBlink": true, "bellSound": false,
            "appearance": "system", "lightThemeID": "github", "matchTerminalToAppearance": true,
            "openFilesOnDoubleClick": false, "aiPanelPosition": "right", "navigatorStyle": "top", "sidebarFollowsTab": false, "vaultRequireAuth": false, "vaultGraceMinutes": 5,
            "rdpShareMode": "shared", "rdpShareCustomPath": "",
        ])
        fontName = d.string(forKey: "fontName")!
        fontSize = d.double(forKey: "fontSize")
        lineSpacing = d.double(forKey: "lineSpacing")
        themeID = d.string(forKey: "themeID")!
        copyOnSelect = d.bool(forKey: "copyOnSelect")
        rightClickPaste = d.bool(forKey: "rightClickPaste")
        optionAsMeta = d.bool(forKey: "optionAsMeta")
        confirmCloseLive = d.bool(forKey: "confirmCloseLive")
        sftpFollowsTerminal = d.bool(forKey: "sftpFollowsTerminal")
        allowRemoteClipboard = d.object(forKey: "allowRemoteClipboard") as? Bool ?? false
        showHiddenFiles = d.bool(forKey: "showHiddenFiles")
        rdpShareMode = d.string(forKey: "rdpShareMode") ?? "shared"
        rdpShareCustomPath = d.string(forKey: "rdpShareCustomPath") ?? ""
        downloadFolder = d.string(forKey: "downloadFolder")!
        keepAlive = d.integer(forKey: "keepAlive")
        keepAliveCount = d.integer(forKey: "keepAliveCount")
        showServerBar = d.bool(forKey: "showServerBar")
        autoReconnect = d.bool(forKey: "autoReconnect")
        offerSaveQuickConnect = d.bool(forKey: "offerSaveQuickConnect")
        terminalPadding = d.double(forKey: "terminalPadding")
        cursorBlink = d.bool(forKey: "cursorBlink")
        bellSound = d.bool(forKey: "bellSound")
        appearance = d.string(forKey: "appearance")!
        lightThemeID = d.string(forKey: "lightThemeID")!
        matchTerminalToAppearance = d.bool(forKey: "matchTerminalToAppearance")
        openFilesOnDoubleClick = d.bool(forKey: "openFilesOnDoubleClick")
        aiPanelPosition = d.string(forKey: "aiPanelPosition") ?? "right"
        navigatorStyle = d.string(forKey: "navigatorStyle") ?? "top"
        sidebarFollowsTab = d.bool(forKey: "sidebarFollowsTab")
        vaultRequireAuth = d.bool(forKey: "vaultRequireAuth")
        vaultGraceMinutes = d.integer(forKey: "vaultGraceMinutes")
        shellAliasesEnabled = d.object(forKey: "shellAliasesEnabled") as? Bool ?? true
        shellAliases = (d.data(forKey: "shellAliases")).flatMap { try? JSONDecoder().decode([ShellAlias].self, from: $0) } ?? ShellAlias.defaults
        applyAppearance()
        // Follow the system switching between light and dark.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
                                                            object: nil, queue: .main) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                MainActor.assumeIsolated { AppSettings.shared.changed() }
            }
        }
    }

    func applyAppearance() {
        switch appearance {
        case "light": NSApp?.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp?.appearance = NSAppearance(named: .darkAqua)
        default: NSApp?.appearance = nil
        }
    }

    var isLight: Bool {
        switch appearance {
        case "light": return true
        case "dark": return false
        default: return NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua
        }
    }

    /// The terminal theme for the current appearance.
    var theme: TerminalTheme {
        matchTerminalToAppearance && isLight ? TerminalTheme.named(lightThemeID) : TerminalTheme.named(themeID)
    }

    func font(size: Double? = nil, name: String? = nil) -> NSFont {
        let s = CGFloat(size ?? fontSize)
        let n = name ?? fontName
        if n == Self.systemMono { return .monospacedSystemFont(ofSize: s, weight: .regular) }
        return NSFont(name: n, size: s) ?? .monospacedSystemFont(ofSize: s, weight: .regular)
    }

    static let didChange = Notification.Name("TermDeckSettingsChanged")
    func changed() { NotificationCenter.default.post(name: Self.didChange, object: nil) }

    static var monospacedFonts: [String] {
        let fm = NSFontManager.shared
        let names = fm.availableFontFamilies.filter { fam in
            guard let f = NSFont(name: fam, size: 12) else { return false }
            return f.isFixedPitch || fam.localizedCaseInsensitiveContains("mono") || fam.localizedCaseInsensitiveContains("code")
                || fam.localizedCaseInsensitiveContains("nerd")
        }
        return [systemMono] + names.sorted()
    }
}

// MARK: - Settings window

struct SettingsView: View {
    var body: some View {
        TabView {
            AppearanceSettings().tabItem { Label("Appearance", systemImage: "paintpalette") }
            TerminalSettings().tabItem { Label("Terminal", systemImage: "terminal") }
            HighlightSettingsView().tabItem { Label("Highlighting", systemImage: "highlighter") }
            AISettingsView().tabItem { Label("AI", systemImage: "sparkles") }
            AgentSettingsView().tabItem { Label("AI Agents", systemImage: "cpu") }
            ConnectionSettings().tabItem { Label("Connection", systemImage: "network") }
            FilesSettings().tabItem { Label("Files", systemImage: "folder") }
            VaultSettings().tabItem { Label("Vault & Privacy", systemImage: "lock.shield") }
            AboutView().tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 680, height: 580)
    }
}

struct ThemePreview: View {
    let theme: TerminalTheme
    let font: NSFont
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("ubuntu@web-01:~$ ").foregroundColor(Color(nsColor: TerminalTheme.hex(theme.ansi[2])))
            + Text("ls -la /var/log").foregroundColor(Color(nsColor: theme.foreground))
            HStack(spacing: 0) {
                Text("drwxr-xr-x ").foregroundColor(Color(nsColor: theme.foreground))
                Text("nginx  ").foregroundColor(Color(nsColor: TerminalTheme.hex(theme.ansi[4])))
                Text("error.log  ").foregroundColor(Color(nsColor: TerminalTheme.hex(theme.ansi[1])))
                Text("app.sh").foregroundColor(Color(nsColor: TerminalTheme.hex(theme.ansi[10])))
            }
            HStack(spacing: 3) {
                ForEach(0..<16, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2).fill(Color(nsColor: TerminalTheme.hex(theme.ansi[i])))
                        .frame(width: 14, height: 10)
                }
            }
            .padding(.top, 4)
        }
        .font(Font(font))
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: theme.background), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct AppearanceSettings: View {
    @ObservedObject var s = AppSettings.shared
    var body: some View {
        Form {
            Section("App") {
                Picker("Sidebar navigation", selection: $s.navigatorStyle) {
                    Text("Icons on top of the sidebar").tag("top")
                    Text("Classic icon bar on the left").tag("rail")
                }
                .pickerStyle(.segmented)
                Picker("AI chat panel", selection: $s.aiPanelPosition) {
                    Text("Right of the terminal").tag("right")
                    Text("Left side panel").tag("left")
                }
                .pickerStyle(.segmented)
                Picker("Appearance", selection: $s.appearance) {
                    Text("Match System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.segmented)
                Toggle("Use a separate terminal theme in light mode", isOn: $s.matchTerminalToAppearance)
                if s.matchTerminalToAppearance {
                    Picker("Light-mode terminal theme", selection: $s.lightThemeID) {
                        ForEach(TerminalTheme.all) { Text($0.name).tag($0.id) }
                    }
                }
            }
            Section(s.matchTerminalToAppearance ? "Dark-mode terminal theme" : "Terminal theme") {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 10)], spacing: 10) {
                        ForEach(TerminalTheme.all) { t in
                            Button { s.themeID = t.id } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    ThemePreview(theme: t, font: s.font(size: 9))
                                    Text(t.name).font(.caption)
                                }
                                .padding(4)
                                .overlay(RoundedRectangle(cornerRadius: 10)
                                    .stroke(s.themeID == t.id ? Color.accentColor : .clear, lineWidth: 2))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 230)
            }
        }
        .formStyle(.grouped)
    }
}

struct TerminalSettings: View {
    @ObservedObject var s = AppSettings.shared
    var body: some View {
        Form {
            Section("Font") {
                Picker("Family", selection: $s.fontName) {
                    ForEach(AppSettings.monospacedFonts, id: \.self) { name in
                        Text(name).font(Font(AppSettings.shared.font(size: 12, name: name))).tag(name)
                    }
                }
                Stepper("Size: \(Int(s.fontSize)) pt", value: $s.fontSize, in: 8...36, step: 1)
                Slider(value: $s.terminalPadding, in: 0...24, step: 2) { Text("Padding: \(Int(s.terminalPadding)) px") }
                ThemePreview(theme: s.theme, font: s.font())
                Text("Want more fonts? `brew install --cask font-jetbrains-mono font-fira-code font-hack-nerd-font`, then restart RohaXterm.")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Section("Mouse & keyboard") {
                Toggle("Copy text when selected", isOn: $s.copyOnSelect)
                Toggle("Right-click pastes (Ctrl-click for menu)", isOn: $s.rightClickPaste)
                Toggle("Option key acts as Meta", isOn: $s.optionAsMeta)
                Toggle("Play a sound on bell", isOn: $s.bellSound)
            }
            Section("Tabs") {
                Toggle("Ask before closing a connected tab", isOn: $s.confirmCloseLive)
                Toggle("Offer to save quick-connect sessions", isOn: $s.offerSaveQuickConnect)
                Toggle("Show server info bar under SSH tabs", isOn: $s.showServerBar)
            }
            ShellAliasSettings()
            CommandGuardSettings()
        }
        .formStyle(.grouped)
    }
}

/// A shell alias TermDeck adds to sessions for their lifetime only.
struct ShellAlias: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var command: String
    var enabled = true

    static let defaults = [
        ShellAlias(name: "ll", command: "ls -alF"),
        ShellAlias(name: "la", command: "ls -A"),
        ShellAlias(name: "l", command: "ls -CF"),
    ]

    var isValid: Bool {
        name.range(of: #"^[A-Za-z_][A-Za-z0-9_.-]{0,31}$"#, options: .regularExpression) != nil
            && !command.trimmingCharacters(in: .whitespaces).isEmpty
            && !command.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// One line for POSIX shells (bash, zsh, sh): defines each alias the server doesn't
    /// already have, drops itself from history, and erases its own echo (`echoLines` lines).
    static func injection(_ list: [ShellAlias], echoLines: Int) -> String? {
        let use = list.filter { $0.enabled && $0.isValid }
        guard !use.isEmpty else { return nil }
        let defs = use.map { a in
            "alias \(a.name) >/dev/null 2>&1 || alias \(a.name)='\(a.command.replacingOccurrences(of: "'", with: "'\\''"))'"
        }.joined(separator: "; ")
        // The leading space keeps the line out of history where HISTCONTROL/HIST_IGNORE_SPACE is set.
        // Otherwise it is removed with `history -d`, but only when the newest entry really is this
        // line (it contains "td-aliases"): under ignorespace the newest entry is the user's last
        // real command, which must stay.
        return " { \(defs); history 1 | grep -q td-aliases && history -d $(history 1 | awk '{print $1}'); } 2>/dev/null; printf '\\033[\(max(1, echoLines))A\\r\\033[J'"
    }
}

struct ShellAliasSettings: View {
    @ObservedObject var s = AppSettings.shared

    var body: some View {
        Section {
            Toggle("Add these aliases to every new SSH and AWS SSM session", isOn: $s.shellAliasesEnabled)
            ForEach($s.shellAliases) { $a in
                HStack(spacing: 8) {
                    Toggle("", isOn: $a.enabled).labelsHidden().toggleStyle(.checkbox)
                    TextField("name", text: $a.name).font(.system(size: 12, design: .monospaced)).frame(width: 90)
                    Text("=").foregroundStyle(.secondary)
                    TextField("command", text: $a.command).font(.system(size: 12, design: .monospaced))
                    if !a.isValid { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help("Name: letters, digits, _ . - ; command: one line") }
                    Button { s.shellAliases.removeAll { $0.id == a.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove").accessibilityLabel("Remove alias \(a.name)")
                }
                .disabled(!s.shellAliasesEnabled)
            }
            HStack {
                Button("Add Alias") { s.shellAliases.append(ShellAlias(name: "", command: "")) }
                Button("Restore Defaults") { s.shellAliases = ShellAlias.defaults }
            }
            .disabled(!s.shellAliasesEnabled)
        } header: {
            Text("Shell aliases")
        } footer: {
            Text("Typed once at the first prompt of each session and gone when it ends; nothing is written to the server. An alias the server already defines is left alone. Works with bash, zsh and sh. Turn it off for one session in its Terminal settings.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct ConnectionSettings: View {
    @ObservedObject var s = AppSettings.shared
    var body: some View {
        Form {
            Section {
                Stepper(s.keepAlive == 0 ? "Keepalive: off" : "Keepalive every \(s.keepAlive) s", value: $s.keepAlive, in: 0...600, step: 5)
                Stepper("Drop after \(s.keepAliveCount) missed keepalives", value: $s.keepAliveCount, in: 1...20)
                Toggle("Reconnect automatically when a session drops", isOn: $s.autoReconnect)
            } header: { Text("SSH keepalive") } footer: {
                Text("Sends ServerAliveInterval packets so idle sessions behind NAT, VPNs and firewalls stay open. Sessions can override this in their own settings.")
            }
            Section {
                Picker("Folder shared with remote desktops", selection: $s.rdpShareMode) {
                    Text("TermDeck Shared (in your home folder)").tag("shared")
                    Text("Custom folder…").tag("custom")
                    Text("Whole home folder").tag("home")
                }
                if s.rdpShareMode == "custom" {
                    HStack {
                        Text(s.rdpShareCustomPath.isEmpty ? "No folder chosen" : s.rdpShareCustomPath)
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") {
                            let p = NSOpenPanel()
                            p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
                            if p.runModal() == .OK, let u = p.url { s.rdpShareCustomPath = u.path }
                        }
                    }
                }
                if s.rdpShareMode == "home" {
                    Label("The remote PC can read and change everything in your home folder, including ~/.ssh keys and cloud credentials.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11)).foregroundStyle(.orange)
                }
            } header: { Text("Remote desktop (RDP)") } footer: {
                Text("Sessions with “Share a Mac folder” on see this folder as drive “Mac” on the Windows server. Put files there to copy them across. Changes apply on the next connection.")
            }
        }
        .formStyle(.grouped)
    }
}

struct FilesSettings: View {
    @ObservedObject var s = AppSettings.shared
    var body: some View {
        Form {
            Toggle("Open files on double-click", isOn: $s.openFilesOnDoubleClick)
            Text("Off: double-click only enters folders. Files open from the right-click menu (Open / Edit), and saving re-uploads them.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Switch the side panel to Files when an SSH tab is active", isOn: $s.sidebarFollowsTab)
            Toggle("File browser follows the terminal's folder", isOn: $s.sftpFollowsTerminal)
            Toggle("Let servers copy to my clipboard (OSC 52, used by tmux and vim)", isOn: $s.allowRemoteClipboard)
                .help("When on, a program on the server can replace what's on your Mac's clipboard. Off by default so a server can't plant a command for your next paste.")
            Toggle("Show hidden files", isOn: $s.showHiddenFiles)
            HStack {
                TextField("Download folder", text: $s.downloadFolder)
                Button("Choose…") {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true; p.canChooseFiles = false
                    if p.runModal() == .OK, let u = p.url { s.downloadFolder = u.path }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// 1Password / Bitwarden as extra password sources. The Keychain stays the vault.
struct PasswordManagerSettings: View {
    @State private var bwKey = ""
    @State private var hasBWKey = Vault.password(for: ExternalSecrets.bitwardenSessionAccount) != nil
    private let op = ExternalSecrets.toolPath("op")
    private let bw = ExternalSecrets.toolPath("bw")

    var body: some View {
        Section {
            LabeledContent("1Password CLI") { Text(op ?? "Not installed (brew install 1password-cli)").foregroundStyle(.secondary) }
            LabeledContent("Bitwarden CLI") { Text(bw ?? "Not installed (brew install bitwarden-cli)").foregroundStyle(.secondary) }
            HStack {
                SecureField("Bitwarden session key", text: $bwKey, prompt: Text(hasBWKey ? "Saved in Keychain" : "Output of bw unlock --raw"))
                Button("Save") {
                    Vault.setPassword(bwKey, for: ExternalSecrets.bitwardenSessionAccount); bwKey = ""; hasBWKey = true
                }.disabled(bwKey.isEmpty)
                if hasBWKey {
                    Button("Forget") { Vault.delete(ExternalSecrets.bitwardenSessionAccount); hasBWKey = false }
                }
            }
        } header: { Text("Password managers") } footer: {
            Text("Give a session a reference such as op://Vault/Item/password or bw:item-name (Session → Authentication). RohaXterm tries the Keychain first, then the password manager, then asks you. Values read from a password manager are never saved.")
        }
    }
}

struct VaultSettings: View {
    @State private var accounts: [String] = Vault.accounts()
    @ObservedObject var s = AppSettings.shared
    var body: some View {
        Form {
            Section {
                Toggle("Require Touch ID or your Mac password to use saved passwords", isOn: $s.vaultRequireAuth)
                if s.vaultRequireAuth {
                    Picker("Stay unlocked for", selection: $s.vaultGraceMinutes) {
                        Text("1 minute").tag(1); Text("5 minutes").tag(5); Text("15 minutes").tag(15)
                        Text("1 hour").tag(60); Text("8 hours").tag(480)
                    }
                    Button("Lock Now") { VaultGate.shared.lockNow() }
                }
            } header: { Text("Protection") } footer: {
                Text("Saved passwords are released only to connections RohaXterm started itself, and never to other apps.")
            }
            PasswordManagerSettings()
            Section {
                Picker("Keep activity history for", selection: Binding(
                    get: { UserDefaults.standard.object(forKey: "activityRetentionDays") as? Int ?? 365 },
                    set: { UserDefaults.standard.set($0, forKey: "activityRetentionDays"); ActivityStore.shared.purge(olderThanDays: $0) })) {
                    Text("30 days").tag(30); Text("90 days").tag(90); Text("1 year").tag(365); Text("Forever").tag(0)
                }
                Button("Clear Activity History…") {
                    let a = NSAlert()
                    a.messageText = "Delete all activity history?"
                    a.informativeText = "Removes every recorded connection, transfer, change, note and ticket reference. It cannot be undone."
                    a.addButton(withTitle: "Delete All"); a.addButton(withTitle: "Cancel")
                    if a.runModal() == .alertFirstButtonReturn { ActivityStore.shared.clearAll() }
                }
            } header: { Text("Activity") } footer: {
                Text("Stored only on this Mac in ~/Library/Application Support/TermDeck/activity.sqlite. Passwords are never recorded, only which login was saved or removed.")
            }
            Section {
                if accounts.isEmpty {
                    Text("No saved logins yet.").foregroundStyle(.secondary)
                }
                ForEach(accounts, id: \.self) { acct in
                    HStack {
                        Image(systemName: acct.hasPrefix("key:") ? "key.fill" : "person.badge.key.fill").foregroundStyle(.secondary)
                        Text(acct)
                        Spacer()
                        Button("Forget") { Vault.delete(acct); accounts = Vault.accounts() }
                    }
                }
            } header: {
                HStack { Text("Saved logins"); Spacer(); Button("Refresh") { accounts = Vault.accounts() }.controlSize(.small) }
            } footer: {
                Text("Stored in your macOS login Keychain (service “TermDeck”), keyed by user@host and shared by every session with that login. Nothing secret is written to RohaXterm's own files.")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - About

enum AppInfo {
    static let name = "RohaXterm"
    static let author = "Bereket Zelalem"
    static var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
    }
    static let tagline = "SSH, SFTP, RDP and infrastructure support, in one native Mac workstation."

    @MainActor static func showAboutPanel() {
        let credits = NSMutableAttributedString(string: "Designed and built by \(author)\n\n\(tagline)",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        credits.addAttributes([.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor],
                              range: (credits.string as NSString).range(of: author))
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: name,
            .applicationVersion: version,
            .credits: credits,
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): "© \(Calendar.current.component(.year, from: Date())) \(author). All rights reserved.",
        ])
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct AboutView: View {
    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            AppMark(size: 84)
            Text(AppInfo.name).font(.system(size: 26, weight: .bold))
            Text("Version \(AppInfo.version)").font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
            Text(AppInfo.tagline).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
            Divider().frame(width: 220).padding(.vertical, 4)
            VStack(spacing: 3) {
                Text("Created by").font(.caption).foregroundStyle(.secondary)
                Text(AppInfo.author).font(.title3.weight(.semibold))
            }
            Spacer()
            Text("Built on SwiftTerm, OpenSSH and FreeRDP.").font(.caption2).foregroundStyle(.tertiary)
            Text("© \(String(Calendar.current.component(.year, from: Date()))) \(AppInfo.author). All rights reserved.")
                .font(.caption2).foregroundStyle(.tertiary)
                .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
