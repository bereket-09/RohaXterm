import AppKit
import SwiftUI

/// Remembers which folders are expanded.
@MainActor
final class TreeState: ObservableObject {
    static let shared = TreeState()
    @Published var expanded: Set<String> {
        didSet { UserDefaults.standard.set(Array(expanded), forKey: "expandedFolders") }
    }
    init() { expanded = Set(UserDefaults.standard.stringArray(forKey: "expandedFolders") ?? []) }

    func binding(_ key: String, forceOpen: Bool) -> Binding<Bool> {
        Binding(get: { forceOpen || self.expanded.contains(key) },
                set: { if $0 { self.expanded.insert(key) } else { self.expanded.remove(key) } })
    }
}

struct SessionTreeView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: WindowModel
    var openInNewWindow: (Session) -> Void
    @ObservedObject var store = SessionStore.shared
    @ObservedObject var tree = TreeState.shared
    @State private var query = ""
    @State private var selection = Set<String>()
    @State private var folderPrompt: FolderPrompt?
    @State private var promptText = ""
    @State private var appearanceFor: [String]?

    struct FolderPrompt: Identifiable {
        enum Kind { case create(parent: [String]), rename([String]) }
        let kind: Kind
        let id = UUID()
    }

    var body: some View {
        let root = store.tree(filter: query)
        VStack(spacing: 0) {
            PanelHeader(title: "Sessions", subtitle: nil) {
                Button { model.editing = .blank(folder: targetFolder) } label: { Image(systemName: "plus") }
                    .buttonStyle(HoverButtonStyle()).help("New session (⇧⌘N)").accessibilityLabel("New session")
                Button { promptText = ""; folderPrompt = .init(kind: .create(parent: targetFolder)) } label: {
                    Image(systemName: "folder.badge.plus")
                }.buttonStyle(HoverButtonStyle()).help("New folder").accessibilityLabel("New folder")
                Menu {
                    Button("Expand All") { tree.expanded = Set(store.library.folders.map(FolderNode.key)) }
                    Button("Collapse All") { tree.expanded = [] }
                    Divider()
                    Button("Import from MobaXterm…") { Importer.pickAndImportMoba() }
                    Button("Import from ~/.ssh/config…") { ImportSources.importSSHConfig() }
                    Button("Import Ansible Inventory…") { ImportSources.pickAnsible() }
                    Button("Import Terraform State…") { ImportSources.pickTerraform() }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("More").accessibilityLabel("More session actions")
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                TextField("Filter", text: $query).textFieldStyle(.plain).font(.system(size: 12))
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8).frame(height: 26)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            .padding(.horizontal, 10).padding(.bottom, 8)

            List(selection: $selection) {
                ForEach(root.children) { FolderTreeRow(node: $0, forceOpen: !query.isEmpty, tree: tree) }
                ForEach(root.sessions) { SessionRow(session: $0) }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 22)
            .contextMenu(forSelectionType: String.self) { ids in
                menu(for: ids)
            } primaryAction: { ids in
                for s in sessions(in: ids) { model.open(s) }
                for f in folders(in: ids) {
                    let k = FolderNode.key(f)
                    if tree.expanded.contains(k) { tree.expanded.remove(k) } else { tree.expanded.insert(k) }
                }
            }
            .dropDestination(for: String.self) { items, _ in
                drop(items, into: [])
            }
            .overlay {
                if root.children.isEmpty && root.sessions.isEmpty {
                    if !query.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else if store.library.sessions.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "server.rack").font(.system(size: 26, weight: .light)).foregroundStyle(.secondary)
                            Text("No sessions yet").font(.headline)
                            Button("New Session…") { model.editing = .blank(folder: []) }
                            Button("Import from MobaXterm…") { Importer.pickAndImportMoba() }.buttonStyle(.link)
                        }
                        .padding()
                    }
                }
            }
            .onKeyPress(.return) {
                let s = sessions(in: selection)
                guard !s.isEmpty else { return .ignored }
                s.forEach(model.open)
                return .handled
            }

            HStack {
                Text("\(store.library.sessions.count) sessions").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                let open = WindowRegistry.all.flatMap(\.tabs).filter { $0.status == .connected }.count
                if open > 0 {
                    Circle().fill(.green).frame(width: 6, height: 6)
                    Text("\(open) open").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12).frame(height: 24)
            .overlay(alignment: .top) { Rectangle().fill(DS.hairline).frame(height: 1) }
        }
        .environment(\.sessionDrop, drop)
        .sheet(isPresented: Binding(get: { appearanceFor != nil }, set: { if !$0 { appearanceFor = nil } })) {
            if let f = appearanceFor { FolderAppearanceSheet(path: f, meta: store.meta(f)) }
        }
        .alert(folderPromptTitle, isPresented: Binding(get: { folderPrompt != nil }, set: { if !$0 { folderPrompt = nil } })) {
            TextField("Folder name", text: $promptText)
            Button("OK") { commitFolderPrompt() }
            Button("Cancel", role: .cancel) { folderPrompt = nil }
        }
    }

    // MARK: Selection helpers

    private func sessions(in ids: Set<String>) -> [Session] {
        ids.compactMap { id in
            guard id.hasPrefix("s:"), let u = UUID(uuidString: String(id.dropFirst(2))) else { return nil }
            return store.session(u)
        }
    }

    private func folders(in ids: Set<String>) -> [[String]] {
        ids.compactMap { id in
            guard id.hasPrefix("f:") else { return nil }
            return id.dropFirst(2).split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
        }
    }

    private var targetFolder: [String] {
        if let f = folders(in: selection).first { return f }
        if let s = sessions(in: selection).first { return s.folder }
        return []
    }

    // MARK: Menus

    @ViewBuilder
    private func menu(for ids: Set<String>) -> some View {
        let ss = sessions(in: ids)
        let fs = folders(in: ids)
        if !ss.isEmpty {
            Button(ss.count == 1 ? "Connect" : "Connect \(ss.count) Sessions") { ss.forEach(model.open) }
            Button("Connect in New Window") { ss.forEach(openInNewWindow) }
            if ss.count == 1, let s = ss.first {
                Button("Edit…") { model.editing = s }
                Button("Connection History…") {
                    ActivityRouter.shared.sessionFilter = (s.id, s.name)
                    openWindow(id: "activity")
                }
                Button("Change Icon & Color…") { model.editing = s }
                Button("Duplicate") { if let d = store.duplicate(s.id) { selection = ["s:\(d.id)"] } }
                if s.kind == .ssh {
                    Button("Open SFTP Browser") {
                        var f = s; f.kind = .sftp; model.open(f)
                    }
                }
                Button("Copy Host") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(s.host, forType: .string)
                }
                Button("Copy ssh Command") {
                    let cmd = (["ssh"] + SSHCommand.terminalArgs(s).filter { !$0.contains("ControlPath") && !$0.contains("Server") }
                        .map(SSHCommand.shellQuote)).joined(separator: " ")
                        .replacingOccurrences(of: "-o -o ", with: "")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cmd, forType: .string)
                }
            }
            Menu("Move to") { moveMenu { dest in ss.forEach { store.move($0.id, to: dest) } } }
            Divider()
            Button("Delete…", role: .destructive) { confirmDelete(ss) }
        }
        if fs.count == 1, let f = fs.first, ss.isEmpty {
            let inside = store.library.sessions.filter { $0.folder.starts(with: f) }
            Button("Connect All (\(inside.count))") { inside.forEach(model.open) }.disabled(inside.isEmpty)
            if f.count == 1 {
                Button("Open Customer Page") { model.openCustomer(f[0]) }
                Button("Customer Activity…") {
                    ActivityRouter.shared.customerFilter = FolderLabel.clean(f[0])
                    openWindow(id: "activity")
                }
            }
            Button("New Session Here…") { model.editing = .blank(folder: f) }
            Button("New Subfolder…") { promptText = ""; folderPrompt = .init(kind: .create(parent: f)) }
            Button("Rename…") { promptText = f.last ?? ""; folderPrompt = .init(kind: .rename(f)) }
            Button("Icon, Color & Logo…") { appearanceFor = f }
            Menu("Move to") { moveMenu { dest in store.moveFolder(f, into: dest) } }
            Divider()
            Button("Delete Folder…", role: .destructive) { confirmDeleteFolder(f, count: inside.count) }
        }
        if ids.isEmpty {
            Button("New Session…") { model.editing = .blank() }
            Button("New Folder…") { promptText = ""; folderPrompt = .init(kind: .create(parent: [])) }
        }
    }

    @ViewBuilder
    private func moveMenu(_ apply: @escaping ([String]) -> Void) -> some View {
        Button("Top Level") { apply([]) }
        Divider()
        ForEach(store.library.folders.sorted { $0.lexicographicallyPrecedes($1) }, id: \.self) { f in
            Button(String(repeating: "    ", count: f.count - 1) + (f.last ?? "")) { apply(f) }
        }
    }

    private func drop(_ items: [String], into folder: [String]) -> Bool {
        var moved = false
        for item in items {
            if item.hasPrefix("s:"), let id = UUID(uuidString: String(item.dropFirst(2))) {
                store.move(id, to: folder); moved = true
            } else if item.hasPrefix("f:") {
                let path = item.dropFirst(2).split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
                if path != folder, !folder.starts(with: path) { store.moveFolder(path, into: folder); moved = true }
            }
        }
        if moved, !folder.isEmpty { tree.expanded.insert(FolderNode.key(folder)) }
        return moved
    }

    private var folderPromptTitle: String {
        switch folderPrompt?.kind {
        case .rename: "Rename folder"
        default: "New folder"
        }
    }

    private func commitFolderPrompt() {
        let name = promptText.trimmingCharacters(in: .whitespaces)
        defer { folderPrompt = nil }
        guard !name.isEmpty, let p = folderPrompt else { return }
        switch p.kind {
        case .create(let parent):
            store.addFolder(parent + [name])
            if !parent.isEmpty { tree.expanded.insert(FolderNode.key(parent)) }
        case .rename(let path):
            store.renameFolder(path, to: name)
        }
    }

    private func confirmDelete(_ ss: [Session]) {
        let a = NSAlert()
        a.messageText = ss.count == 1 ? "Delete “\(ss[0].name)”?" : "Delete \(ss.count) sessions?"
        a.informativeText = "Saved passwords stay in the vault (Settings → Vault)."
        a.addButton(withTitle: "Delete"); a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { ss.forEach { store.delete($0.id) } }
    }

    private func confirmDeleteFolder(_ f: [String], count: Int) {
        let a = NSAlert()
        a.messageText = "Delete folder “\(f.last ?? "")”?"
        a.informativeText = count == 0 ? "The folder is empty." : "It contains \(count) session(s)."
        a.addButton(withTitle: count == 0 ? "Delete" : "Keep Sessions, Delete Folder")
        if count > 0 { a.addButton(withTitle: "Delete Folder and Sessions") }
        a.addButton(withTitle: "Cancel")
        let r = a.runModal()
        if r == .alertFirstButtonReturn { store.deleteFolder(f, deleteSessions: false) }
        else if count > 0, r == .alertSecondButtonReturn { store.deleteFolder(f, deleteSessions: true) }
    }
}

private struct SessionDropKey: EnvironmentKey {
    static let defaultValue: ([String], [String]) -> Bool = { _, _ in false }
}

extension EnvironmentValues {
    var sessionDrop: ([String], [String]) -> Bool {
        get { self[SessionDropKey.self] }
        set { self[SessionDropKey.self] = newValue }
    }
}

struct FolderTreeRow: View {
    let node: FolderNode
    let forceOpen: Bool
    @ObservedObject var tree: TreeState
    @ObservedObject var store = SessionStore.shared
    @Environment(\.sessionDrop) private var drop
    @State private var targeted = false

    var body: some View {
        let open = tree.expanded.contains(node.id) || forceOpen
        let top = node.path.count == 1
        DisclosureGroup(isExpanded: tree.binding(node.id, forceOpen: forceOpen)) {
            ForEach(node.children) { FolderTreeRow(node: $0, forceOpen: forceOpen, tree: tree) }
            ForEach(node.sessions) { SessionRow(session: $0) }
        } label: {
            HStack(spacing: 8) {
                FolderIcon(path: node.path, meta: store.meta(node.path), open: open, size: top ? 20 : 16)
                Text(FolderLabel.clean(node.name))
                    .font(.system(size: top ? 12.5 : 12, weight: top ? .semibold : .regular))
                    .foregroundStyle(top ? .primary : .secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                if let tag = FolderLabel.vpnTag(node.name) { VPNChip(tag: tag) }
                Spacer(minLength: 4)
                Text("\(node.totalCount)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, top ? 2 : 1)
            .contentShape(Rectangle())
            .background(targeted ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .help(folderTooltip)
            .draggable("f:" + node.id)
            .dropDestination(for: String.self) { items, _ in drop(items, node.path) } isTargeted: { targeted = $0 }
        }
        .tag("f:" + node.id)
    }
}

extension FolderTreeRow {
    /// Full folder name on hover (names are truncated in a narrow panel).
    var folderTooltip: String {
        var lines = [FolderLabel.clean(node.name)]
        if node.path.count > 1 { lines.append(node.path.dropLast().map(FolderLabel.clean).joined(separator: " › ")) }
        lines.append("\(node.totalCount) session\(node.totalCount == 1 ? "" : "s")")
        if let tag = FolderLabel.vpnTag(node.name) { lines.append("VPN: \(tag)") }
        return lines.joined(separator: "\n")
    }
}

struct SessionRow: View {
    let session: Session
    @ObservedObject private var status = LiveStatus.shared
    var body: some View {
        let entry = status.entry(session.id)
        let live = entry?.connected == true
        let title = SessionLabel.title(session)
        HStack(spacing: 8) {
            SessionBadge(symbol: session.symbol, color: session.color.isEmpty ? SessionLabel.envColor(session) : session.color, size: 20, os: session.osLogo)
                .overlay(alignment: .bottomTrailing) {
                    if live {
                        Circle().fill(.green).frame(width: 8, height: 8)
                            .overlay(Circle().stroke(DS.panel, lineWidth: 2)).offset(x: 3, y: 3)
                    }
                }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(title).font(.system(size: 12, weight: live ? .semibold : .regular)).lineLimit(1)
                    if live { LiveBadges(entry: entry) }
                }
                HStack(spacing: 4) {
                    Text(session.subtitle).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                    if !session.jumpHost.isEmpty {
                        Image(systemName: "arrow.turn.down.right").font(.system(size: 8)).foregroundStyle(.tertiary)
                        Text(session.jumpHost).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
                    }
                }
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .draggable("s:" + session.id.uuidString)
        .tag("s:" + session.id.uuidString)
        .help([session.name, session.subtitle + (session.jumpHost.isEmpty ? "" : "  via \(session.jumpHost)"),
               session.folder.map(FolderLabel.clean).joined(separator: " › "), session.notes]
            .filter { !$0.isEmpty }.joined(separator: "\n"))
    }
}

// MARK: - Labels & icons for the tree

enum FolderLabel {
    /// "Cellact  [VPN: FortiClient]" → "Cellact"
    static func clean(_ name: String) -> String {
        name.replacingOccurrences(of: #"\s*\[\s*VPN\s*:[^\]]*\]"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func vpnTag(_ name: String) -> String? {
        VPNMonitor.requiredVPN(for: [name])?.tag
    }

    enum Env { case prod, dr, staging, dev, other }

    static func env(_ name: String) -> Env {
        let n = name.lowercased()
        if n.contains("dr") && n.contains("prod") || n == "dr" || n.hasSuffix(" dr") { return .dr }
        if n.contains("prod") || n.contains("live") || n.hasPrefix("dc") || n.contains(" dc") { return .prod }
        if n.contains("stag") || n.contains("uat") || n.contains("pre") || n.contains("qa") { return .staging }
        if n.contains("dev") || n.contains("lab") || n.contains("test") || n.contains("sandbox") { return .dev }
        return .other
    }

    static func envStyle(_ e: Env) -> (symbol: String, color: Color)? {
        switch e {
        case .prod: ("flame.fill", .red)
        case .dr: ("lifepreserver.fill", .purple)
        case .staging: ("shippingbox.fill", .orange)
        case .dev: ("hammer.fill", .green)
        case .other: nil
        }
    }

    /// Stable per-name color for customer monograms.
    static func monogramColor(_ name: String) -> Color {
        let palette: [Color] = [.blue, .indigo, .purple, .pink, .red, .orange, .teal, .mint, .green, .cyan, .brown]
        var h: UInt64 = 1469598103934665603
        for b in clean(name).lowercased().utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return palette[Int(h % UInt64(palette.count))]
    }

    static func monogram(_ name: String) -> String {
        let words = clean(name).split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if words.count >= 2 { return String(words[0].prefix(1) + words[1].prefix(1)).uppercased() }
        return String((words.first ?? "?").prefix(2)).uppercased()
    }
}

enum SessionLabel {
    /// Drops a trailing " - <host>" (MobaXterm-style names) because the host is shown underneath.
    static func title(_ s: Session) -> String {
        var t = s.name
        for sep in [" - ", " – ", " — "] {
            if let r = t.range(of: sep + s.host) { t.removeSubrange(r) }
            if let r = t.range(of: s.host + sep) { t.removeSubrange(r) }
        }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: " -–—"))
        return t.isEmpty ? s.name : t
    }

    /// Tint from the environment folder the session lives in (PROD red, DEV green…).
    static func envColor(_ s: Session) -> String {
        for f in s.folder.reversed() {
            switch FolderLabel.env(f) {
            case .prod: return "red"
            case .dr: return "purple"
            case .staging: return "orange"
            case .dev: return "green"
            case .other: continue
            }
        }
        return ""
    }
}

/// Logo if set, otherwise a colored monogram for customers (top level), an
/// environment icon for PROD/DEV/… subfolders, or a plain folder.
struct FolderIcon: View {
    let path: [String]
    let meta: FolderMeta
    let open: Bool
    let size: CGFloat

    var body: some View {
        let name = path.last ?? ""
        if !meta.logo.isEmpty || !meta.icon.isEmpty || !meta.color.isEmpty {
            FolderBadge(meta: meta, open: open, size: size)
        } else if path.count == 1 {
            let c = FolderLabel.monogramColor(name)
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(LinearGradient(colors: [c.opacity(0.95), c.opacity(0.7)], startPoint: .top, endPoint: .bottom))
                .frame(width: size, height: size)
                .overlay(Text(FolderLabel.monogram(name)).font(.system(size: size * 0.42, weight: .bold, design: .rounded)).foregroundStyle(.white))
        } else if let st = FolderLabel.envStyle(FolderLabel.env(name)) {
            Image(systemName: st.symbol).font(.system(size: size * 0.68)).foregroundStyle(st.color).frame(width: size, height: size)
        } else {
            Image(systemName: open ? "folder.fill" : "folder").font(.system(size: size * 0.72)).foregroundStyle(.secondary).frame(width: size, height: size)
        }
    }
}

/// Tiny VPN indicator after a folder name: green when that VPN is up, gray
/// otherwise. The VPN's name is in the hover tooltip, so the folder name stays the focus.
struct VPNChip: View {
    let tag: String
    @ObservedObject var vpn = VPNMonitor.shared
    var body: some View {
        let provider = VPNProvider.matching(tag: tag)
        let st = provider.flatMap { vpn.status($0.id) }
        let on = st?.state == .connected
        Image(systemName: on ? "lock.shield.fill" : "lock.shield")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(on ? Color.green : Color.secondary.opacity(0.55))
            .help("VPN: \(provider?.name ?? tag) — \(st?.state.label ?? "client not found")")
            .accessibilityLabel("VPN: \(provider?.name ?? tag) — \(st?.state.label ?? "client not found")")
            .fixedSize()
    }
}
