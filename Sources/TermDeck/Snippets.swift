import AppKit
import SwiftUI

// MARK: - Model

/// A saved command or runbook (several lines run in order). `{{name}}` and `{{name:default}}`
/// are asked for when it runs; `{{host}}`, `{{user}}`, `{{port}}` and `{{session}}` come from
/// the tab it runs in. Stored as plain JSON so other builds (Windows, CLI) can read it.
struct Snippet: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var command: String
    /// Group shown in the panel ("Diagnostics", "Deploy"…); empty = ungrouped.
    var group: String = ""
    var notes: String = ""

    init(name: String, command: String, group: String = "", notes: String = "") {
        self.name = name; self.command = command; self.group = group; self.notes = notes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
    }

    var isRunbook: Bool { lines.count > 1 }

    /// Non-empty, non-comment lines, in order.
    var lines: [String] {
        command.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    struct Variable: Hashable { let name: String; let defaultValue: String }

    static let builtIns: Set<String> = ["host", "user", "port", "session"]

    /// Variables the user has to fill in, in order of first use.
    var variables: [Variable] {
        var seen = Set<String>(), out: [Variable] = []
        for v in Self.placeholders(in: command) where !Self.builtIns.contains(v.name) && seen.insert(v.name).inserted { out.append(v) }
        return out
    }

    static func placeholders(in s: String) -> [Variable] {
        guard let re = try? NSRegularExpression(pattern: #"\{\{\s*([A-Za-z_][A-Za-z0-9_-]*)\s*(?::([^}]*))?\}\}"#) else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            Variable(name: ns.substring(with: m.range(at: 1)),
                     defaultValue: m.range(at: 2).location == NSNotFound ? "" : ns.substring(with: m.range(at: 2)))
        }
    }

    /// The command with every placeholder filled in.
    func resolved(values: [String: String], session: Session?) -> String {
        var v = values
        if let s = session {
            v["host"] = v["host"] ?? s.host
            v["user"] = v["user"] ?? s.username
            v["port"] = v["port"] ?? String(s.port)
            v["session"] = v["session"] ?? s.name
        }
        guard let re = try? NSRegularExpression(pattern: #"\{\{\s*([A-Za-z_][A-Za-z0-9_-]*)\s*(?::([^}]*))?\}\}"#) else { return command }
        let ns = command as NSString
        var out = "", last = 0
        for m in re.matches(in: command, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let name = ns.substring(with: m.range(at: 1))
            let def = m.range(at: 2).location == NSNotFound ? "" : ns.substring(with: m.range(at: 2))
            out += v[name].flatMap { $0.isEmpty ? nil : $0 } ?? def
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }
}

@MainActor
final class SnippetStore: ObservableObject {
    static let shared = SnippetStore()
    @Published private(set) var snippets: [Snippet] = []

    static var fileURL: URL { SessionStore.supportDir.appendingPathComponent("snippets.json") }

    init() {
        if let d = try? Data(contentsOf: Self.fileURL), let s = try? JSONDecoder().decode([Snippet].self, from: d) {
            snippets = s
        } else {
            snippets = Self.starters
        }
    }

    static let starters: [Snippet] = [
        Snippet(name: "Disk usage", command: "df -h", group: "Diagnostics"),
        Snippet(name: "Biggest folders here", command: "du -xh --max-depth=1 . 2>/dev/null | sort -h | tail -n 15", group: "Diagnostics"),
        Snippet(name: "Memory and load", command: "free -h\nuptime", group: "Diagnostics"),
        Snippet(name: "Listening ports", command: "ss -tulpn", group: "Diagnostics"),
        Snippet(name: "Follow a service's log", command: "journalctl -u {{service}} -f -n 100 --no-pager", group: "Services"),
        Snippet(name: "Service status", command: "systemctl status {{service}} --no-pager", group: "Services"),
    ]

    func upsert(_ s: Snippet) {
        if let i = snippets.firstIndex(where: { $0.id == s.id }) { snippets[i] = s } else { snippets.append(s) }
        save()
    }

    func delete(_ id: UUID) {
        snippets.removeAll { $0.id == id }
        save()
    }

    private func save() {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let d = try? e.encode(snippets) else { return }
        try? d.write(to: Self.fileURL, options: .atomic)
    }

    var groups: [(String, [Snippet])] {
        Dictionary(grouping: snippets, by: \.group).map { ($0.key, $0.value.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) }
            .sorted { a, b in a.0.isEmpty != b.0.isEmpty ? !a.0.isEmpty : a.0.localizedCaseInsensitiveCompare(b.0) == .orderedAscending }
    }
}

// MARK: - Running

enum SnippetRunner {
    enum Target { case thisTab, visibleTabs }

    /// Asks for variables, checks the command guard, then types the lines into the tab(s).
    @MainActor static func run(_ snippet: Snippet, in window: WindowModel, target: Target = .thisTab) {
        guard let tab = window.active, tab.hasTerminal else {
            NSSound.beep(); return
        }
        var values: [String: String] = [:]
        if !snippet.variables.isEmpty {
            guard let v = askVariables(snippet) else { return }
            values = v
        }
        let tabs = target == .thisTab ? [tab] : window.visibleTabs.filter(\.hasTerminal)
        for t in tabs {
            let text = snippet.resolved(values: values, session: t.session)
            guard CommandGuard.allow(text, in: t, source: "snippet “\(snippet.name)”") else { continue }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            t.sendTextToThisTabOnly(lines.joined(separator: "\r") + "\r")
            Activity.log(.terminal, "snippet", "Ran snippet \(snippet.name)", session: t.session,
                         detail: Redactor(secrets: true, ips: false, hostnames: false).redact(text).text, status: .info)
        }
    }

    @MainActor static func askVariables(_ s: Snippet) -> [String: String]? {
        let a = NSAlert()
        a.messageText = s.name
        a.informativeText = "Fill in the values for this snippet."
        a.addButton(withTitle: "Run")
        a.addButton(withTitle: "Cancel")
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        var fields: [(String, NSTextField)] = []
        for v in s.variables {
            let label = NSTextField(labelWithString: v.name)
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            let f = NSTextField(string: v.defaultValue)
            f.placeholderString = v.defaultValue.isEmpty ? v.name : v.defaultValue
            f.frame = NSRect(x: 0, y: 0, width: 300, height: 22)
            f.widthAnchor.constraint(equalToConstant: 300).isActive = true
            stack.addArrangedSubview(label)
            stack.addArrangedSubview(f)
            fields.append((v.name, f))
        }
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: CGFloat(fields.count) * 46)
        a.accessoryView = stack
        a.window.initialFirstResponder = fields.first?.1
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        return Dictionary(fields.map { ($0.0, $0.1.stringValue) }, uniquingKeysWith: { a, _ in a })
    }
}

// MARK: - Panel

struct SnippetsPanel: View {
    @ObservedObject var window: WindowModel
    @ObservedObject private var store = SnippetStore.shared
    @State private var query = ""
    @State private var editing: Snippet?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                PanelHeader(title: "Snippets", subtitle: window.active.map { "Runs in \($0.title)" } ?? "Open a terminal tab to run one")
                Button { editing = Snippet(name: "", command: "") } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless).help("New snippet").padding(.trailing, 10)
            }
            TextField("Filter", text: $query).textFieldStyle(.roundedBorder).controlSize(.small)
                .padding(.horizontal, 10).padding(.bottom, 6)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(filtered, id: \.0) { group, items in
                        Text(group.isEmpty ? "OTHER" : group.uppercased()).font(.system(size: 9.5, weight: .semibold)).tracking(0.6)
                            .foregroundStyle(.tertiary).padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 2)
                        ForEach(items) { s in row(s) }
                    }
                }
            }
            Text("Use {{name}} or {{name:default}} for values asked at run time; {{host}}, {{user}} and {{session}} fill in from the tab.")
                .font(.system(size: 9.5)).foregroundStyle(.tertiary).padding(10)
        }
        .sheet(item: $editing) { s in SnippetEditor(snippet: s) { store.upsert($0) } }
    }

    private var filtered: [(String, [Snippet])] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return store.groups }
        return store.groups.compactMap { g, items in
            let m = items.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.command.localizedCaseInsensitiveContains(q) || g.localizedCaseInsensitiveContains(q) }
            return m.isEmpty ? nil : (g, m)
        }
    }

    private func row(_ s: Snippet) -> some View {
        HStack(spacing: 8) {
            Image(systemName: s.isRunbook ? "list.number" : "chevron.right.square").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(s.name).font(.system(size: 12)).lineLimit(1)
                Text(verbatim: s.lines.first ?? "").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button { SnippetRunner.run(s, in: window) } label: { Image(systemName: "play.fill").font(.system(size: 10)) }
                .buttonStyle(.borderless).help("Run in the current tab").disabled(window.active?.hasTerminal != true)
        }
        .padding(.horizontal, 10).frame(minHeight: 30)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { SnippetRunner.run(s, in: window) }
        .contextMenu {
            Button("Run in This Tab") { SnippetRunner.run(s, in: window) }
            Button("Run in All Visible Tabs") { SnippetRunner.run(s, in: window, target: .visibleTabs) }
            Button("Copy Command") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s.command, forType: .string) }
            Divider()
            Button("Edit…") { editing = s }
            Button("Duplicate") { var c = s; c.id = UUID(); c.name += " copy"; store.upsert(c) }
            Button("Delete", role: .destructive) { store.delete(s.id) }
        }
        .help(s.notes.isEmpty ? s.command : s.notes + "\n\n" + s.command)
    }
}

struct SnippetEditor: View {
    @State var snippet: Snippet
    let save: (Snippet) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(snippet.name.isEmpty ? "New Snippet" : "Edit Snippet").font(.headline)
            Form {
                TextField("Name", text: $snippet.name)
                TextField("Group", text: $snippet.group, prompt: Text("e.g. Diagnostics"))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Command (one per line for a runbook; lines starting with # are skipped)").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $snippet.command).font(.system(size: 12, design: .monospaced)).frame(minHeight: 120)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(DS.hairline))
                }
                TextField("Notes", text: $snippet.notes, axis: .vertical).lineLimit(2...4)
                if !snippet.variables.isEmpty {
                    Text("Asks for: " + snippet.variables.map(\.name).joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(snippet); dismiss() }.keyboardShortcut(.defaultAction)
                    .disabled(snippet.name.trimmingCharacters(in: .whitespaces).isEmpty || snippet.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18).frame(width: 520)
    }
}
