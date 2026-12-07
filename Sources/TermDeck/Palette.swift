import AppKit
import SwiftUI

/// ⌘P / ⇧⌘P: one search box for saved sessions, open tabs, snippets and app actions.
struct CommandPalette: View {
    @ObservedObject var model: WindowModel
    @ObservedObject private var store = SessionStore.shared
    @ObservedObject private var snippets = SnippetStore.shared
    @Environment(\.openWindow) private var openWindow
    @State private var query = ""
    @State private var selected = 0
    @FocusState private var focused: Bool

    struct Item: Identifiable {
        enum Kind: Int { case tab, session, snippet, action }
        let id: String
        let kind: Kind
        let title: String
        let subtitle: String
        let symbol: String
        var os = ""
        var shortcut = ""
        let run: () -> Void
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Connect, switch tab, run a snippet or an action…", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 15)).focused($focused)
                    .onSubmit { runSelected() }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                    .onChange(of: query) { _, _ in selected = 0 }
            }
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { i, item in
                            row(item, selected: i == selected)
                                .id(i)
                                .onTapGesture { selected = i; runSelected() }
                        }
                        if results.isEmpty {
                            Text("Nothing matches “\(query)”").font(.system(size: 12)).foregroundStyle(.secondary).padding(20)
                        }
                    }
                }
                .frame(maxHeight: 380)
                .onChange(of: selected) { _, v in proxy.scrollTo(v) }
            }
            Divider()
            HStack(spacing: 12) {
                hint("↩", "open"); hint("↑↓", "move"); hint("esc", "close")
                Spacer()
                Text("Type “>” for actions only, “!” for snippets").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
        }
        .frame(width: 620)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(DS.hairline))
        .shadow(color: .black.opacity(0.3), radius: 24, y: 10)
        .onAppear { focused = true }
    }

    private func hint(_ k: String, _ t: String) -> some View {
        HStack(spacing: 3) {
            Text(k).font(.system(size: 10, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 4).background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 3))
            Text(t).font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }

    private func row(_ item: Item, selected: Bool) -> some View {
        HStack(spacing: 10) {
            if item.kind == .session || item.kind == .tab, !item.os.isEmpty {
                SessionBadge(symbol: item.symbol, size: 20, os: item.os)
            } else {
                Image(systemName: item.symbol).font(.system(size: 12)).frame(width: 20).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(.system(size: 13)).lineLimit(1)
                if !item.subtitle.isEmpty {
                    Text(verbatim: item.subtitle).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if !item.shortcut.isEmpty {
                Text(item.shortcut).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
            }
            Text(label(item.kind)).font(.system(size: 9.5, weight: .medium)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12).frame(height: 38)
        .background(selected ? Color.accentColor.opacity(0.18) : .clear)
        .contentShape(Rectangle())
    }

    private func label(_ k: Item.Kind) -> String {
        switch k {
        case .tab: "TAB"
        case .session: "CONNECT"
        case .snippet: "SNIPPET"
        case .action: "ACTION"
        }
    }

    private func move(_ d: Int) {
        guard !results.isEmpty else { return }
        selected = (selected + d + results.count) % results.count
    }

    private func close() { model.showPalette = false }

    private func runSelected() {
        guard results.indices.contains(selected) else { return }
        let item = results[selected]
        close()
        DispatchQueue.main.async { item.run() }
    }

    // MARK: Items

    private var results: [Item] {
        var q = query.trimmingCharacters(in: .whitespaces)
        var only: Item.Kind?
        if q.hasPrefix(">") { only = .action; q = String(q.dropFirst()).trimmingCharacters(in: .whitespaces) }
        else if q.hasPrefix("!") { only = .snippet; q = String(q.dropFirst()).trimmingCharacters(in: .whitespaces) }
        let all = items.filter { only == nil || $0.kind == only }
        guard !q.isEmpty else {
            // Empty query: open tabs, then recent sessions, then a few actions.
            let recent = store.recent.prefix(8).map(sessionItem)
            return Array((all.filter { $0.kind == .tab } + (only == nil ? recent : []) + all.filter { $0.kind == .action }).prefix(60))
        }
        return all.compactMap { item -> (Item, Int)? in
            let hay = item.title + " " + item.subtitle
            guard let s = Fuzzy.score(q, in: hay) else { return nil }
            return (item, s - item.kind.rawValue)
        }
        .sorted { $0.1 > $1.1 }.prefix(60).map(\.0)
    }

    private var items: [Item] {
        var out: [Item] = []
        for t in model.tabs {
            out.append(Item(id: "tab-\(t.id)", kind: .tab, title: t.title, subtitle: t.session.subtitle,
                            symbol: t.session.symbol, os: t.session.osLogo) { [weak model] in model?.activeID = t.id })
        }
        out += store.library.sessions.map(sessionItem)
        for s in snippets.snippets {
            out.append(Item(id: "snip-\(s.id)", kind: .snippet, title: s.name, subtitle: s.lines.first ?? "",
                            symbol: s.isRunbook ? "list.number" : "chevron.right.square") { [weak model] in
                if let model { SnippetRunner.run(s, in: model) }
            })
        }
        out += actions
        return out
    }

    private func sessionItem(_ s: Session) -> Item {
        Item(id: "s-\(s.id)", kind: .session, title: SessionLabel.title(s),
             subtitle: (s.folder.isEmpty ? "" : s.folder.joined(separator: " › ") + " · ") + s.subtitle,
             symbol: s.symbol, os: s.osLogo) { [weak model] in model?.open(s) }
    }

    private var actions: [Item] {
        let m = model
        func a(_ title: String, _ symbol: String, _ shortcut: String = "", _ run: @escaping () -> Void) -> Item {
            Item(id: "a-\(title)", kind: .action, title: title, subtitle: "", symbol: symbol, shortcut: shortcut, run: run)
        }
        var out: [Item] = [
            a("New Local Terminal", "apple.terminal", "⌘T") { m.openLocal() },
            a("New Session…", "plus.rectangle", "⇧⌘N") { m.editing = .blank() },
            a("Quick Connect…", "bolt", "⌘L") { m.quickConnectFocus += 1 },
            a("New Snippet…", "chevron.right.square") { m.showSidebar = true; m.sidebarPane = .snippets },
            a("Activity", "clock.arrow.circlepath", "⇧⌘A") { openWindow(id: "activity") },
            a("Settings…", "gearshape", "⌘,") { NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) },
            a(m.broadcast ? "Stop Typing in All Tabs (MultiExec)" : "Type in All Tabs (MultiExec)", "rectangle.3.group", "⇧⌘B") { m.broadcast.toggle() },
            a("Focus Mode", "arrow.up.left.and.arrow.down.right", "⇧⌘↩") { m.focusMode.toggle() },
            a("Toggle Side Panel", "sidebar.left", "⌃⌘S") { m.showSidebar.toggle() },
            a("Show/Hide AI Panel", "sparkles") { m.toggleAI() },
            a("Single Pane", "rectangle", "⌥⌘1") { m.layout = .single },
            a("2 Side by Side", "rectangle.split.2x1", "⌥⌘2") { m.layout = .columns },
            a("2 Stacked", "rectangle.split.1x2", "⌥⌘3") { m.layout = .rows },
            a("4 Grid", "rectangle.split.2x2", "⌥⌘4") { m.layout = .grid },
            a("Import from MobaXterm…", "square.and.arrow.down") { Importer.pickAndImportMoba() },
            a("Import from ~/.ssh/config…", "square.and.arrow.down") { ImportSources.importSSHConfig() },
            a("Import Ansible Inventory…", "square.and.arrow.down") { ImportSources.pickAnsible() },
            a("Import Terraform State…", "square.and.arrow.down") { ImportSources.pickTerraform() },
            a("Keyboard Shortcuts", "keyboard", "⌘/") { m.showShortcuts = true },
        ]
        for p in WindowModel.SidebarPane.allCases {
            out.append(a("\(p.rawValue) Panel", p.symbol) { m.showSidebar = true; m.sidebarPane = p })
        }
        if let t = m.active {
            out += [
                a("Reconnect \(t.title)", "arrow.clockwise", "⇧⌘R") { t.reconnect() },
                a("Edit Session \(t.title)…", "pencil", "⌘E") { m.editing = SessionStore.shared.session(t.session.id) ?? t.session },
                a("Duplicate Tab", "plus.square.on.square", "⇧⌘D") { m.duplicate(t) },
                a("Close Tab", "xmark", "⌘W") { m.requestClose(t) },
                a("Clear Scrollback", "eraser", "⌘K") { t.clearScrollback() },
                a(t.logURL != nil ? "Stop Logging Output" : "Log Output to File", "doc.text", "⇧⌘L") { t.toggleLogging() },
                a("Find in Terminal…", "magnifyingglass", "⌘F") { t.find() },
            ]
        }
        return out
    }
}

/// Subsequence match with bonuses for word starts and runs: "prdb" finds "PROD db-01".
enum Fuzzy {
    static func score(_ query: String, in text: String) -> Int? {
        let q = Array(query.lowercased()), t = Array(text.lowercased())
        guard !q.isEmpty else { return 0 }
        if let r = text.range(of: query, options: .caseInsensitive) {
            // Plain substring wins; earlier is better.
            return 1000 - text.distance(from: text.startIndex, to: r.lowerBound)
        }
        var score = 0, ti = 0, run = 0
        for c in q where c != " " {
            var found = false
            while ti < t.count {
                let isStart = ti == 0 || " -_./›·@".contains(t[ti - 1])
                if t[ti] == c {
                    run += 1
                    score += 10 + (isStart ? 15 : 0) + run * 3
                    ti += 1; found = true; break
                }
                run = 0; ti += 1
            }
            if !found { return nil }
        }
        return score
    }
}
