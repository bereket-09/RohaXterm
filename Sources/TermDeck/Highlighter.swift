import AppKit
import SwiftUI

// MARK: - Rules

/// One keyword-highlighting rule (Settings → Terminal → Keyword Highlighting).
struct HighlightRule: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    /// Comma-separated words/phrases, or a regular expression when `isRegex`.
    var pattern: String
    var isRegex = false
    var caseSensitive = false
    var color: HighlightColor
    var bold = true
    var inverse = false
    var enabled = true

    var sgr: String {
        var p: [String] = []
        if bold { p.append("1") }
        if inverse { p.append("7") }
        p.append(color.sgr)
        return "\u{1b}[" + p.joined(separator: ";") + "m"
    }

    /// Whole-word match that skips identifiers, paths and file names
    /// ("error.log", "--no-error", "ERROR_CODE" are left alone).
    func compiled() -> NSRegularExpression? {
        let body: String
        if isRegex {
            body = pattern
        } else {
            let words = pattern.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !words.isEmpty else { return nil }
            let alts = words.sorted { $0.count > $1.count }
                .map { NSRegularExpression.escapedPattern(for: $0).replacingOccurrences(of: " ", with: "\\s+") }
                .joined(separator: "|")
            body = #"(?<![\w./\-])(?:"# + alts + #")(?![\w/\-]|\.\w)"#
        }
        return try? NSRegularExpression(pattern: body, options: caseSensitive ? [] : [.caseInsensitive])
    }

    static let defaults: [HighlightRule] = [
        HighlightRule(name: "Errors", pattern: "error, errors, err, fatal, failed, failure, fail, fails, critical, crit, emerg, emergency, panic, exception, traceback, denied, refused, unreachable, timed out, timeout, aborted, abort, segmentation fault, core dumped, killed, oom, not found, no such file or directory, permission denied, command not found, connection refused, connection reset, unable to, cannot, invalid, corrupt, corrupted, stopped, dead, inactive, down, offline, rejected, disconnected, exited",
                      color: .red),
        HighlightRule(name: "Warnings", pattern: "warn, warning, warnings, deprecated, retry, retrying, alert, caution, degraded, skipped, skipping, pending, unknown, expired, expiring", color: .yellow),
        HighlightRule(name: "Success", pattern: "ok, success, successful, successfully, succeeded, succeed, pass, passed, done, completed, complete, finished, active, running, enabled, online, connected, healthy, ready, started, accepted, up to date, listening, established, valid", color: .green),
        HighlightRule(name: "Info", pattern: "info, information, notice, note, hint", color: .cyan, bold: false),
        HighlightRule(name: "Debug", pattern: "debug, trace, verbose", color: .gray, bold: false),
        HighlightRule(name: "IP addresses", pattern: #"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:/\d{1,2})?(?![\d.]\d)"#,
                      isRegex: true, color: .magenta, bold: false, enabled: false),
        HighlightRule(name: "HTTP 5xx / 4xx", pattern: #"\b(?:HTTP/\d(?:\.\d)?\s+)?[45]\d{2}(?=\s+[A-Z][a-z])"#, isRegex: true, caseSensitive: true, color: .orange, enabled: false),
    ]
}

enum HighlightColor: String, Codable, CaseIterable, Identifiable {
    case red, orange, yellow, green, cyan, blue, magenta, gray, white
    var id: String { rawValue }
    var sgr: String {
        switch self {
        case .red: "91"
        case .orange: "38;5;208"
        case .yellow: "93"
        case .green: "92"
        case .cyan: "96"
        case .blue: "94"
        case .magenta: "95"
        case .gray: "90"
        case .white: "97"
        }
    }
    var swiftUI: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .cyan: .cyan
        case .blue: .blue
        case .magenta: .purple
        case .gray: .gray
        case .white: .white
        }
    }
}

/// Persistent rule set shared by every terminal.
@MainActor
final class HighlightSettings: ObservableObject {
    static let shared = HighlightSettings()
    private let key = "highlightRules"

    @Published var enabled: Bool { didSet { UserDefaults.standard.set(enabled, forKey: "highlightEnabled"); bump() } }
    @Published var rules: [HighlightRule] { didSet { save(); bump() } }
    /// Incremented on any change; highlighters recompile when it moves.
    @Published private(set) var revision = 0

    init() {
        UserDefaults.standard.register(defaults: ["highlightEnabled": true])
        enabled = UserDefaults.standard.bool(forKey: "highlightEnabled")
        if let d = UserDefaults.standard.data(forKey: key), let r = try? JSONDecoder().decode([HighlightRule].self, from: d) {
            rules = r
        } else {
            rules = HighlightRule.defaults
        }
    }

    func resetDefaults() { rules = HighlightRule.defaults }
    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(rules), forKey: key) }
    private func bump() { revision += 1 }

    struct Compiled { let regex: NSRegularExpression; let sgr: String }
    var compiled: [Compiled] {
        rules.filter(\.enabled).compactMap { r in r.compiled().map { Compiled(regex: $0, sgr: r.sgr) } }
    }
}

// MARK: - Stream highlighter

/// Rewrites terminal output so matching keywords are colored, without
/// breaking escape sequences or full-screen programs.
///
/// - Escape sequences pass through untouched (CSI, OSC, DCS and friends).
/// - Nothing is touched while a full-screen app has the alternate screen
///   (vim, htop, less …).
/// - After a highlight, the program's own colors are restored by replaying the
///   SGR attributes it set before, so colored `ls` output stays intact.
/// - A word split across two reads is held back briefly and joined.
final class KeywordHighlighter {
    var enabled = true
    var rules: [HighlightSettings.Compiled] = []

    private enum State { case ground, esc, escIntermediate, csi, oscLike, oscEsc }
    private var state: State = .ground
    private var escBuf: [UInt8] = []
    private var pending: [UInt8] = []
    private var altScreen = false
    /// SGR sequences in effect since the last reset.
    private var sgr: [UInt8] = []

    /// Processes a chunk. Returns bytes to display now; `hasHeld` says some
    /// text is held back and `flush()` should be called shortly.
    func process(_ input: ArraySlice<UInt8>) -> (out: [UInt8], hasHeld: Bool) {
        var out: [UInt8] = []
        out.reserveCapacity(input.count + 32)
        for b in input {
            switch state {
            case .ground:
                if b == 0x1B {
                    emitText(&out, final: true, holdWords: false)
                    escBuf = [b]
                    state = .esc
                } else {
                    pending.append(b)
                }
            case .esc:
                escBuf.append(b)
                switch b {
                case UInt8(ascii: "["): state = .csi
                case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "X"), UInt8(ascii: "^"), UInt8(ascii: "_"): state = .oscLike
                case 0x20...0x2F: state = .escIntermediate
                default: finishEscape(&out)
                }
            case .escIntermediate:
                escBuf.append(b)
                if b >= 0x30 { finishEscape(&out) }
            case .csi:
                escBuf.append(b)
                if b >= 0x40 && b <= 0x7E { inspectCSI(); finishEscape(&out) }
                else if escBuf.count > 256 { finishEscape(&out) }
            case .oscLike:
                escBuf.append(b)
                if b == 0x07 { finishEscape(&out) }
                else if b == 0x1B { state = .oscEsc }
            case .oscEsc:
                escBuf.append(b)
                if b == UInt8(ascii: "\\") { finishEscape(&out) } else { state = .oscLike }
            }
        }
        // Only bulk output can split a word between reads; small reads (typed
        // characters echoing back) are shown immediately so typing never lags.
        if state == .ground { emitText(&out, final: false, holdWords: input.count >= 8) }
        return (out, !pending.isEmpty || state != .ground)
    }

    /// Emits anything held back (called a few milliseconds after `process`).
    func flush() -> [UInt8] {
        var out: [UInt8] = []
        emitText(&out, final: true, holdWords: false)
        if state != .ground { out += escBuf; escBuf = []; state = .ground }
        return out
    }

    private func finishEscape(_ out: inout [UInt8]) {
        out += escBuf
        escBuf = []
        state = .ground
    }

    private func inspectCSI() {
        guard let final = escBuf.last, escBuf.count >= 3 else { return }
        let params = escBuf[2..<(escBuf.count - 1)]
        if final == UInt8(ascii: "m") {
            let p = String(decoding: params, as: UTF8.self)
            if p.isEmpty || p == "0" { sgr = [] }
            else if p.hasPrefix("0;") { sgr = escBuf }
            else { sgr += escBuf }
            if sgr.count > 512 { sgr = Array(sgr.suffix(256)) }
        } else if final == UInt8(ascii: "h") || final == UInt8(ascii: "l"), params.first == UInt8(ascii: "?") {
            let p = String(decoding: params.dropFirst(), as: UTF8.self)
            if p.split(separator: ";").contains(where: { $0 == "1049" || $0 == "1047" || $0 == "47" }) {
                altScreen = final == UInt8(ascii: "h")
            }
        }
    }

    private static func isWordByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b >= 0x80
    }

    /// Bytes at the end of `b` that start a UTF-8 character not yet complete.
    private static func incompleteUTF8Tail(_ b: [UInt8]) -> Int {
        var i = b.count - 1, n = 0
        while i >= 0, n < 4 {
            let c = b[i]
            if c & 0xC0 == 0x80 { n += 1; i -= 1; continue }
            let need = c >= 0xF0 ? 4 : c >= 0xE0 ? 3 : c >= 0xC0 ? 2 : 1
            return need > n + 1 ? n + 1 : 0
        }
        return 0
    }

    private func emitText(_ out: inout [UInt8], final: Bool, holdWords: Bool) {
        guard !pending.isEmpty else { return }
        var text = pending
        var held: [UInt8] = []
        if !final {
            var cut = text.count - Self.incompleteUTF8Tail(text)
            if holdWords {
                // Hold a trailing partial word so a keyword split across reads is joined.
                while cut > 0, Self.isWordByte(text[cut - 1]), text.count - cut < 48 { cut -= 1 }
            }
            if cut < text.count { held = Array(text[cut...]); text = Array(text[..<cut]) }
        }
        pending = held
        guard !text.isEmpty else { return }
        guard enabled, !altScreen, !rules.isEmpty, let s = String(bytes: text, encoding: .utf8) else {
            out += text
            return
        }
        out += highlight(s)
    }

    private func highlight(_ s: String) -> [UInt8] {
        let ns = s as NSString
        let full = NSRange(location: 0, length: ns.length)
        var hits: [(NSRange, String)] = []
        for r in rules {
            for m in r.regex.matches(in: s, range: full) where m.range.length > 0 {
                if !hits.contains(where: { NSIntersectionRange($0.0, m.range).length > 0 }) {
                    hits.append((m.range, r.sgr))
                }
            }
        }
        guard !hits.isEmpty else { return Array(s.utf8) }
        hits.sort { $0.0.location < $1.0.location }
        var out = ""
        var pos = 0
        let restore = "\u{1b}[0m" + String(decoding: sgr, as: UTF8.self)
        for (range, code) in hits {
            out += ns.substring(with: NSRange(location: pos, length: range.location - pos))
            out += code + ns.substring(with: range) + restore
            pos = range.location + range.length
        }
        out += ns.substring(from: pos)
        return Array(out.utf8)
    }
}

// MARK: - Settings UI

struct HighlightSettingsView: View {
    @ObservedObject var hs = HighlightSettings.shared
    @State private var editing: HighlightRule?

    static let sample = [
        "[  OK  ] Started nginx.service - A high performance web server.",
        "2026-11-26 14:02:11 ERROR db: connection refused (10.0.4.12:5432)",
        "WARNING: disk usage 91% on /var — retrying in 5s",
        "INFO deploy completed successfully in 42s",
        "kernel: Out of memory: Killed process 4121 (java)",
    ]

    var body: some View {
        Form {
            Section {
                Toggle("Highlight keywords in terminal output", isOn: $hs.enabled)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Self.sample, id: \.self) { line in preview(line) }
                }
                .font(.system(size: 11.5, design: .monospaced))
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: AppSettings.shared.theme.background), in: RoundedRectangle(cornerRadius: 8))
                .opacity(hs.enabled ? 1 : 0.5)
            } footer: {
                Text("Colors are added as output arrives. Full-screen programs (vim, htop, less) are never touched, and the program's own colors come back after each keyword.")
            }
            Section("Rules") {
                ForEach($hs.rules) { $rule in
                    HStack(spacing: 10) {
                        Toggle("", isOn: $rule.enabled).labelsHidden().toggleStyle(.switch).controlSize(.mini)
                        Circle().fill(rule.color.swiftUI).frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(rule.name).font(.system(size: 12, weight: .medium))
                            Text(rule.isRegex ? "regex: \(rule.pattern)" : rule.pattern)
                                .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button("Edit") { editing = rule }.controlSize(.small)
                    }
                }
                .onDelete { hs.rules.remove(atOffsets: $0) }
                HStack {
                    Button("Add Rule") {
                        let r = HighlightRule(name: "New rule", pattern: "keyword", color: .blue)
                        hs.rules.append(r); editing = r
                    }
                    Spacer()
                    Button("Restore Defaults") { hs.resetDefaults() }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { r in
            RuleEditor(rule: r) { updated in
                if let i = hs.rules.firstIndex(where: { $0.id == updated.id }) { hs.rules[i] = updated }
            } delete: { id in hs.rules.removeAll { $0.id == id } }
        }
    }

    /// SwiftUI preview using the same matching as the terminal.
    private func preview(_ line: String) -> Text {
        let fg = Color(nsColor: AppSettings.shared.theme.foreground)
        guard hs.enabled else { return Text(line).foregroundColor(fg) }
        let ns = line as NSString
        var hits: [(NSRange, HighlightRule)] = []
        for r in hs.rules where r.enabled {
            guard let re = r.compiled() else { continue }
            for m in re.matches(in: line, range: NSRange(location: 0, length: ns.length))
            where !hits.contains(where: { NSIntersectionRange($0.0, m.range).length > 0 }) {
                hits.append((m.range, r))
            }
        }
        hits.sort { $0.0.location < $1.0.location }
        var t = Text("")
        var pos = 0
        for (range, r) in hits {
            t = t + Text(ns.substring(with: NSRange(location: pos, length: range.location - pos))).foregroundColor(fg)
            var seg = Text(ns.substring(with: range)).foregroundColor(r.inverse ? Color(nsColor: AppSettings.shared.theme.background) : r.color.swiftUI)
            if r.bold { seg = seg.bold() }
            t = t + seg
            pos = range.location + range.length
        }
        return t + Text(ns.substring(from: pos)).foregroundColor(fg)
    }
}

struct RuleEditor: View {
    @State var rule: HighlightRule
    var save: (HighlightRule) -> Void
    var delete: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Highlight rule").font(.headline)
            Form {
                TextField("Name", text: $rule.name)
                Toggle("Regular expression", isOn: $rule.isRegex)
                TextField(rule.isRegex ? "Pattern" : "Words (comma-separated)", text: $rule.pattern, axis: .vertical)
                    .font(.system(size: 12, design: .monospaced)).lineLimit(3...6)
                if rule.compiled() == nil { Text("Invalid pattern").foregroundStyle(.red).font(.caption) }
                Toggle("Match case", isOn: $rule.caseSensitive)
                Picker("Color", selection: $rule.color) {
                    ForEach(HighlightColor.allCases) { c in
                        HStack { Circle().fill(c.swiftUI).frame(width: 9, height: 9); Text(c.rawValue.capitalized) }.tag(c)
                    }
                }
                Toggle("Bold", isOn: $rule.bold)
                Toggle("Inverse (badge style)", isOn: $rule.inverse)
            }
            .formStyle(.grouped)
            HStack {
                Button("Delete", role: .destructive) { delete(rule.id); dismiss() }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(rule); dismiss() }.keyboardShortcut(.defaultAction).disabled(rule.compiled() == nil)
            }
        }
        .padding(18)
        .frame(width: 480)
    }
}

// MARK: - Self-test (`TermDeck --highlight-selftest`)

enum HighlighterSelfTest {
    @MainActor static func run() -> Int32 {
        var ok = true
        func make() -> KeywordHighlighter {
            let h = KeywordHighlighter()
            h.rules = HighlightRule.defaults.filter(\.enabled).compactMap { r in r.compiled().map { .init(regex: $0, sgr: r.sgr) } }
            return h
        }
        func feed(_ chunks: [String]) -> String {
            let h = make()
            var out: [UInt8] = []
            for c in chunks { out += h.process(Array(c.utf8)[...]).out }
            out += h.flush()
            return String(decoding: out, as: UTF8.self)
        }
        func check(_ name: String, _ cond: Bool, _ got: String) {
            print((cond ? "PASS " : "FAIL ") + name + (cond ? "" : "  got: " + got.debugDescription))
            ok = ok && cond
        }
        let red = "\u{1b}[1;91m", green = "\u{1b}[1;92m", yellow = "\u{1b}[1;93m"

        var o = feed(["2026 ERROR db: connection refused\r\n"])
        check("ERROR colored red", o.contains(red + "ERROR\u{1b}[0m"), o)
        check("phrase 'connection refused' colored", o.contains(red + "connection refused"), o)

        o = feed(["[  OK  ] Started nginx; deploy completed successfully\r\n"])
        check("OK / completed / successfully green", o.contains(green + "OK") && o.contains(green + "completed") && o.contains(green + "successfully"), o)

        o = feed(["WARNING: disk 91%\r\n"])
        check("WARNING yellow", o.contains(yellow + "WARNING"), o)

        o = feed(["tail /var/log/nginx/error.log --no-error ERROR_CODE errorHandler\r\n"])
        check("file names, flags and identifiers left alone", !o.contains("\u{1b}["), o)

        o = feed(["something went wrong and the whole deployment step FAI", "LED here, see the logs above for details\r\n"])
        check("keyword split across two reads is joined", o.contains(red + "FAILED"), o)

        o = feed(["\u{1b}[01;34mbin\u{1b}[0m  \u{1b}[01;32mrun.sh\u{1b}[0m failed \u{1b}[01;34mlogs\u{1b}[0m\r\n"])
        check("ls colors pass through untouched", o.contains("\u{1b}[01;34mbin\u{1b}[0m") && o.contains("\u{1b}[01;34mlogs\u{1b}[0m"), o)

        o = feed(["\u{1b}[33mbuild failed now\u{1b}[0m\r\n"])
        check("program color restored after keyword", o.contains(red + "failed\u{1b}[0m\u{1b}[33m now"), o)

        o = feed(["\u{1b}[?1049h", "ERROR inside vim\r\n", "\u{1b}[?1049l", "ERROR after vim\r\n"])
        check("full-screen apps untouched, normal again after", o.contains("ERROR inside vim") && !o.contains(red + "ERROR\u{1b}[0m inside") && o.contains(red + "ERROR\u{1b}[0m after"), o)

        o = feed(["\u{1b}]0;title ERROR\u{07}ok\r\n"])
        check("OSC title not modified", o.contains("\u{1b}]0;title ERROR\u{07}"), o)

        let euro = Array(("€ error " + String(repeating: "x", count: 80)).utf8)
        let h = make()
        var out = h.process(euro[0..<2]).out
        out += h.process(euro[2...]).out
        out += h.flush()
        let s = String(decoding: out, as: UTF8.self)
        check("UTF-8 split across reads stays valid", s.hasPrefix("€ ") && s.contains(red + "error"), s)

        // Prompt-based "follow terminal folder"
        func dirs(_ chunks: [String]) -> [String] {
            var d = PromptDirectoryDetector(), got: [String] = []
            for c in chunks { if let x = d.feed(Array(c.utf8)[...]) { got.append(x) } }
            return got
        }
        let pg = "\u{1b}[01;32m", pb = "\u{1b}[01;34m", pr = "\u{1b}[00m"
        check("debian colour prompt", dirs(["\u{1b}]0;ops@gw: /usr\u{07}\(pg)ops@gw-01\(pr):\(pb)/usr\(pr)$ "]) == ["/usr"], "")
        check("home prompt", dirs(["root@db01:~# "]) == ["~"], "")
        check("home subfolder", dirs(["ops@web-1:~/releases/v2$ "]) == ["~/releases/v2"], "")
        check("prompt split across reads", dirs(["ops@web-1:/var/", "log$ "]) == ["/var/log"], "")
        check("same folder not repeated", dirs(["a@b:/etc$ ", "ls\r\nhosts\r\na@b:/etc$ "]) == ["/etc"], "")
        check("output ending in $ is not a prompt", dirs(["price is 5$ "]).isEmpty, "")
        check("mid-output prompt text ignored", dirs(["echo a@b:/x$ \r\nhello\r\n"]).isEmpty, "")
        let cdSeq = dirs(["u@h:~$ ", "cd /opt\r\n", "u@h:/opt$ ", "cd app\r\n", "u@h:/opt/app$ "]); check("cd sequence", cdSeq == ["~", "/opt", "/opt/app"], "\(cdSeq)")

        print(ok ? "ALL PASS" : "SOME FAILED")
        return ok ? 0 : 1
    }
}
