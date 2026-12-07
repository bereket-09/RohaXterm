import AppKit
import Foundation
import SwiftUI

// MARK: - Conversation model + history

struct AIMessage: Codable, Identifiable, Equatable {
    var id = UUID()
    var role: AIChatTurn.Role
    /// What the user sees and the model receives as the question / the model's answer. Already redacted.
    var content: String
    /// Redacted context that was sent with this message (user messages only).
    var context: String?
    var contextTitles: [String] = []
    var notes: [String] = []
    var date = Date()
    /// Images attached to a user message.
    var images: [AIImage] = []
}

extension AIMessage {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        role = try c.decode(AIChatTurn.Role.self, forKey: .role)
        content = try c.decode(String.self, forKey: .content)
        context = try c.decodeIfPresent(String.self, forKey: .context)
        contextTitles = try c.decodeIfPresent([String].self, forKey: .contextTitles) ?? []
        notes = try c.decodeIfPresent([String].self, forKey: .notes) ?? []
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date()
        images = try c.decodeIfPresent([AIImage].self, forKey: .images) ?? []
    }
}

struct AIConversation: Codable, Identifiable, Equatable {
    var id = UUID()
    var sessionID: UUID?
    var sessionName: String
    var title = "New chat"
    var created = Date()
    var updated = Date()
    var messages: [AIMessage] = []
}

/// JSON files under ~/Library/Application Support/TermDeck/ai/ (redacted content only, no keys).
@MainActor
enum AIHistory {
    static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TermDeck/ai", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return d
    }
    static var directoryOverride: URL?
    private static var root: URL { directoryOverride ?? dir }

    static func save(_ c: AIConversation) {
        guard AIConfig.shared.saveHistory || directoryOverride != nil else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(c) {
            let url = root.appendingPathComponent("\(c.id.uuidString).json")
            try? d.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    static func loadAll() -> [AIConversation] {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? dec.decode(AIConversation.self, from: Data(contentsOf: $0)) }
            .sorted { $0.updated > $1.updated }
    }

    static func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent("\(id.uuidString).json"))
    }

    static func deleteAll() {
        for c in loadAll() { delete(c.id) }
    }
}

// MARK: - Pending run (approval sheet)

struct PendingRun: Identifiable {
    let id = UUID()
    /// The tab shown in the approval sheet; the command runs there or nowhere.
    var tabID: UUID
    var command: String
    var sessionName: String
    var subtitle: String
    var findings: [CommandSafety.Finding]
}

enum SummaryKind: String { case incident, customer }

// MARK: - Copilot

@MainActor
final class Copilot: ObservableObject {
    static let shared = Copilot()
    static let openRequestedNotification = Notification.Name("TermDeckCopilotOpenRequested")

    static let systemPrompt = """
    You are TermDeck Copilot, an assistant for infrastructure support engineers who troubleshoot Linux/Unix servers, \
    Docker hosts and network services over SSH.

    Rules:
    - Be concise and concrete. Lead with the most likely cause, then the evidence from the supplied context, then the fix.
    - Only use facts that are in the context or the conversation. If something is missing, say what to check and give the exact command to check it.
    - Put every shell command in a fenced code block tagged ```bash. One logical command (or short pipeline) per block; add a one-line explanation outside the block.
    - Prefer read-only diagnostics first. Clearly warn before any command that deletes data, stops or restarts services, changes firewall rules or reboots, and say what the impact is.
    - The user reviews and approves every command before it runs. Never claim you executed anything.
    - Context may contain placeholders such as [REDACTED], [IP-1] or [HOST-1] where sensitive values were removed. Keep using the placeholders; never ask for passwords, keys or tokens.
    - Use Markdown. Keep answers short unless asked for detail.
    - The context normally includes the CURRENT TERMINAL SCREEN (the latest output the user is looking at), the server's live stats and its Docker containers. Read them first and answer directly from them. If the screen or the stats already contain the answer (for example a version string, an error, a service status), state the answer and quote the evidence; do NOT tell the user to run a command whose output is already on screen.
    - Only suggest a command when the needed information is genuinely not in the context, and say why it is needed.
    - If Docker containers are listed in the context, Docker is installed and running on that server.
    - ANNOTATED SCREENSHOTS: TermDeck can draw the user's terminal with numbered boxes, arrows and labels. \
    Only make one when the user asks for a screenshot or asks you to show/point out/highlight something. \
    It must answer the user's specific question and nothing else: highlight ONLY the 1–3 lines that are the evidence for that answer. \
    Never annotate every step, the commands that were typed, or unrelated output (for example an earlier permission error the user already worked around). \
    Do not highlight things that are fine unless the user asked about them. Labels are short findings ("No reply from 192.0.2.34 on TCP 3869"), not narration. \
    Write exactly one fenced block tagged ```annotate containing JSON: \
    {"title": "the answer in a few words", "highlights": [{"text": "exact text copied from ONE line of the terminal screen", "label": "short finding, max ~10 words", "color": "red|orange|yellow|green|blue|purple"}], "scope": "focus"}. \
    "text" must be a distinctive substring copied character-for-character from a single line of the screen in the context (3–80 characters, no line breaks). \
    Colours: red = the failure/cause, orange = warning, blue = key value, green = confirms something works. \
    "scope": "focus" (default) crops the image to the highlighted lines; use "screen" only when the user wants the whole screen shown. \
    After the block, explain in at most 3 short sentences: the answer, and the single next thing to check. No step-by-step recap.
    """

    /// Short instructions for small local models (≤ 4B), which follow a long rulebook poorly.
    static let compactSystemPrompt = """
    You are TermDeck Copilot, a server troubleshooting assistant. You can see the user's terminal screen and server info. \
    Answer directly from them: if the answer is visible, state it and quote the line. \
    Only suggest a command when the information is missing; put commands in ```bash blocks. \
    Never run anything yourself; warn before risky commands. Keep answers short.
    """

    /// Model size in billions of parameters when the name says so (e.g. "qwen2.5:7b" → 7).
    static func modelSize(_ model: String) -> Double? { AIModelPicker.size(model) }

    func systemPrompt(for model: String) -> String {
        let local = config.provider == .openai && {
            let u = config.baseURL(for: .openai).lowercased()
            return u.contains("localhost") || u.contains("127.0.0.1") || u.contains("[::1]")
        }()
        if local, let size = Self.modelSize(model), size <= 4 { return Self.compactSystemPrompt }
        return Self.systemPrompt
    }

    /// Set when the selected local model is very small and tends to ignore context.
    var smallModelWarning: String? {
        let m = config.model(for: config.provider)
        guard config.provider == .openai, let size = Self.modelSize(m), size < 3 else { return nil }
        return "\(m) is a very small model and often ignores your screen. Pick a 3B–8B model (for example qwen2.5:7b) for real answers."
    }

    @Published var conversation: AIConversation
    @Published var chips: [ContextItem] = []
    /// Images waiting to be sent with the next message.
    @Published var pendingImages: [AIImage] = []
    /// The terminal text and screen height when the last question was sent (for annotated screenshots).
    private var screenSnapshot: (lines: [String], rows: Int, theme: TerminalTheme?, font: NSFont?)?
    /// Whether the Copilot text field has focus (⌘V then attaches clipboard images).
    var inputHasFocus = false
    @Published var input = ""
    @Published var streaming = false
    @Published var streamText = ""
    @Published var status: String?
    @Published var error: String?
    @Published var infoLines: [String] = []
    @Published var pendingRun: PendingRun?
    @Published var history: [AIConversation] = []
    /// Bumped by `ask(...)`; the lead's window code observes this (or the notification) to reveal the panel.
    @Published private(set) var openRequest = 0
    @Published var focusInput = 0

    private(set) weak var tab: TabItem?
    private var streamTask: Task<Void, Never>?
    private var bound = false
    private let config = AIConfig.shared

    private init() {
        conversation = AIConversation(sessionID: nil, sessionName: "General")
    }

    // MARK: Binding to a tab

    func bind(_ tab: TabItem?) {
        if bound, tab === self.tab { return }
        bound = true
        stop()
        self.tab = tab
        chips = []
        pendingImages = []   // a screenshot attached for one server is never sent for another
        error = nil
        infoLines = []
        reloadHistory()
        if let latest = history.first(where: { $0.sessionID == tab?.session.id }), !latest.messages.isEmpty {
            conversation = latest
        } else {
            conversation = Self.fresh(for: tab)
        }
        if let tab, tab.session.kind != .rdp { chips = [AIContextBuilder.tabInfo(tab)] }
    }

    private static func fresh(for tab: TabItem?) -> AIConversation {
        AIConversation(sessionID: tab?.session.id, sessionName: tab.map { $0.session.name.isEmpty ? $0.session.subtitle : $0.session.name } ?? "General")
    }

    func reloadHistory() {
        history = AIHistory.loadAll().filter { $0.sessionID == tab?.session.id }
    }

    func newChat() {
        stop()
        conversation = Self.fresh(for: tab)
        error = nil
        infoLines = []
        chips = tab.map { [AIContextBuilder.tabInfo($0)] } ?? []
        pendingImages = []
    }

    func open(_ c: AIConversation) {
        stop()
        conversation = c
        error = nil
    }

    func deleteConversation(_ c: AIConversation) {
        AIHistory.delete(c.id)
        if c.id == conversation.id { newChat() }
        reloadHistory()
    }

    // MARK: Entry points for the rest of the app

    /// ⌘J / "Ask AI about selection": opens the copilot with `text` attached as context.
    func ask(about text: String, from tab: TabItem?) {
        if let tab { bind(tab) }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
            chips.removeAll { $0.kind == .selection }
            chips.append(AIContextBuilder.selectionItem(text))
        }
        requestOpen()
    }

    static func explainSelection(tab: TabItem?) {
        let c = Copilot.shared
        if let tab { c.bind(tab) }
        let sel = tab?.terminal?.getSelection() ?? ""
        if sel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            c.requestOpen()
            c.error = "Select some text in the terminal first, then ask again."
            return
        }
        c.ask(about: sel, from: tab)
        c.send("Explain the selected terminal text: what it means, whether it indicates a problem, and what to do next.")
    }

    func requestOpen() {
        openRequest += 1
        focusInput += 1
        NotificationCenter.default.post(name: Self.openRequestedNotification, object: self)
    }

    // MARK: Chips

    func addTabInfo() { guard let tab else { return }; replace(.tab, AIContextBuilder.tabInfo(tab)) }
    func addSelection() {
        guard let tab else { return }
        if let s = AIContextBuilder.selection(tab) { replace(.selection, s) } else { error = "Nothing is selected in the terminal." }
    }
    func addLastLines() {
        guard let tab else { return }
        if let s = AIContextBuilder.lastLines(tab, count: config.tailLines) { replace(.lines, s) } else { error = "The terminal has no output yet." }
    }
    func addDocker() {
        guard let tab else { return }
        if let s = AIContextBuilder.docker(tab) { replace(.docker, s) } else { error = "No Docker containers known for this tab (open the Docker panel first)." }
    }
    func addTelecom() {
        guard let tab else { return }
        if let s = AIContextBuilder.telecom(tab) { replace(.telecom, s) } else { error = "Nothing telecom or product-related found for this tab yet (open the Telecom panel first)." }
    }
    /// What the user is looking at, captured at the moment they ask: fresh tab
    /// info (live stats), the latest terminal screen, and Docker status.
    func attachLiveContext() {
        guard let tab, tab.session.kind != .rdp else { return }
        replace(.tab, AIContextBuilder.tabInfo(tab))
        // Automatic captures are always taken fresh: a snapshot from an earlier preview or question
        // must never stand in for what is on the screen now.
        chips.removeAll { $0.auto }
        if tab.hasTerminal, !chips.contains(where: { $0.kind == .lines || $0.kind == .remote }),
           let s = AIContextBuilder.lastLines(tab, count: config.tailLines) {
            var item = s
            item.title = "Screen: last \(config.tailLines) lines"
            item.auto = true
            chips.append(item)
        }
        if !chips.contains(where: { $0.kind == .docker }), tab.docker?.containers.isEmpty == false,
           var d = AIContextBuilder.docker(tab) {
            d.auto = true
            chips.append(d)
        }
        if !chips.contains(where: { $0.kind == .telecom }), var t = AIContextBuilder.telecom(tab) {
            t.auto = true
            chips.append(t)
        }
    }

    func add(_ item: ContextItem) { chips.append(item) }

    // MARK: Attachments

    func attach(_ loaded: [AIAttachmentLoader.Loaded]) {
        var problems: [String] = []
        for l in loaded {
            switch l {
            case .image(let img):
                if pendingImages.count >= AIImage.maxPerMessage { problems.append("Up to \(AIImage.maxPerMessage) images per message."); continue }
                pendingImages.append(img)
            case .text(let item): chips.append(item)
            case .rejected(let why): problems.append(why)
            }
        }
        if !problems.isEmpty { error = Array(Set(problems)).sorted().joined(separator: "\n") }
        if !loaded.isEmpty { focusInput += 1 }
    }
    func attach(urls: [URL]) { attach(urls.map(AIAttachmentLoader.load)) }
    func removeImage(_ id: UUID) { pendingImages.removeAll { $0.id == id } }

    /// Local models need a vision model to see images; cloud providers all accept them.
    var imageWarning: String? {
        guard !pendingImages.isEmpty else { return nil }
        let k = config.provider
        if k == .openai, AIHTTP.isLocal(config.baseURL(for: k)) {
            let m = config.model(for: k).lowercased()
            let vision = ["llava", "vl", "vision", "gemma3", "minicpm-v", "moondream", "pixtral", "mistral-small3", "llama4", "qwen3-vl", "granite3.2-vision"]
            if !vision.contains(where: { m.contains($0) }) {
                return "\(config.model(for: k)) probably can't see images. Use a vision model (e.g. qwen2.5vl, llava, gemma3) or a cloud provider."
            }
        }
        return "Images are sent as they are: redaction can't hide text inside them."
    }
    func removeChip(_ id: UUID) { chips.removeAll { $0.id == id } }

    private func replace(_ kind: ContextItem.Kind, _ item: ContextItem) {
        chips.removeAll { $0.kind == kind }
        chips.append(item)
    }

    func fetchRemote(_ src: RemoteSource, param: String, lines: Int) async throws -> ContextItem {
        guard let tab else { throw AIError.notConnected }
        let r = try await RemoteFetcher.fetch(src, param: param, lines: lines, tab: tab)
        let title = src.paramLabel != nil ? "\(src.title.components(separatedBy: " ").first ?? "log"): \(param)" : src.title
        return RemoteFetcher.item(r, title: title)
    }

    // MARK: Payload (shared by Send and the "What will be sent" preview)

    struct Payload {
        var turns: [AIChatTurn]
        var contextBlock: String
        var titles: [String]
        var userText: String
        var redactions: Int
    }

    var redactor: Redactor {
        var r = config.redactor
        r.knownHosts = AIContextBuilder.knownHosts(tab)
        return r
    }

    func buildPayload(question: String, chips: [ContextItem]? = nil, images: [AIImage] = []) -> Payload {
        let red = redactor
        var count = 0
        var parts: [String] = []
        for c in (chips ?? self.chips) {
            let r = red.redact(c.body)
            count += r.count
            // Clearly named sections: small local models use them far more reliably than generic headers.
            let tag: String
            switch c.kind {
            case .lines: tag = "terminal_screen"
            case .tab: tag = "server_info"
            case .docker: tag = "docker_containers"
            case .telecom: tag = "telecom_and_products"
            case .selection: tag = "selected_text"
            case .remote: tag = "remote_output"
            case .file: tag = "attached_file"
            }
            func attr(_ v: String) -> String { red.redact(v).text.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ") }
            var s = "<\(tag) title=\"\(attr(c.title))\"\(c.detail.isEmpty ? "" : " source=\"\(attr(c.detail))\"")>\n"
            if let n = c.truncationNote { s += "NOTE: \(red.redact(n).text)\n" }
            s += r.text + "\n</\(tag)>"
            parts.append(s)
        }
        let q = red.redact(question)
        count += q.count
        let block = parts.isEmpty ? "" : parts.joined(separator: "\n\n")

        var turns: [AIChatTurn] = []
        // Only the last two exchanges: long histories (and earlier wrong answers) pull models
        // away from the fresh screen, and overflow small local context windows.
        let prior = Array(conversation.messages.suffix(4))
        let lastUserIdx = prior.lastIndex { $0.role == .user }
        for (i, m) in prior.enumerated() {
            if m.role == .user {
                // Only the most recent earlier user turn keeps its (bulky) context.
                // ...unless a fresh screen capture is attached now: two screens confuse models about which is current.
                let freshScreen = (chips ?? self.chips).contains { $0.kind == .lines }
                let keep = lastUserIdx != nil && i == lastUserIdx && !freshScreen
                var text = m.content
                if let ctx = m.context, !ctx.isEmpty {
                    text = keep ? ctx + "\n\n" + m.content : "[Earlier context omitted (\(m.contextTitles.map { red.redact($0).text }.joined(separator: ", "))); use the CURRENT screen below]\n\n" + m.content
                }
                if !keep, !m.images.isEmpty { text = "[\(m.images.count) earlier image(s) omitted]\n\n" + text }
                turns.append(AIChatTurn(role: .user, text: text, images: keep ? m.images : []))
            } else {
                turns.append(AIChatTurn(role: .assistant, text: m.content))
            }
        }
        // Question first, then the live context with an explicit instruction, then the question again.
        let framed = block.isEmpty ? q.text : """
        Question: \(q.text)

        Below is what is on my terminal screen right now and information about this server. Use it to answer. \
        If the answer is already visible, state it and quote the line it comes from. Only suggest a command if the information is not there.

        \(block)

        Question again: \(q.text)
        """
        let imageNote = images.isEmpty ? "" : "\n\n(\(images.count) image\(images.count == 1 ? "" : "s") attached: \(images.map { red.redact($0.name).text }.joined(separator: ", ")). Look at \(images.count == 1 ? "it" : "them") carefully; they may be screenshots of errors, dashboards or other terminals.)"
        turns.append(AIChatTurn(role: .user, text: framed + imageNote, images: images))
        return Payload(turns: turns, contextBlock: block, titles: (chips ?? self.chips).map { red.redact($0.title).text }, userText: q.text, redactions: count)
    }

    /// Exactly what a send of `question` would transmit (system prompt + messages, after redaction).
    func previewText(question: String) -> String {
        let p = buildPayload(question: question.isEmpty ? "(your message)" : question, images: pendingImages)
        var s = "Provider: \(config.providerLabel) — model \(config.model(for: config.provider))\n"
        s += config.provider == .antigravity ? "Endpoint: Google, through the Antigravity CLI (\(config.antigravityAccount?.path ?? "not found"))\n" : "Endpoint: \(config.baseURL(for: config.provider))\n"
        s += "Redactions applied: \(p.redactions)  (secrets \(config.redactSecrets ? "on" : "OFF"), IPs \(config.redactIPs ? "on" : "off"), hostnames \(config.redactHosts ? "on" : "off"))\n"
        let big = chips.filter { $0.body.count > Self.mapThreshold }
        if !big.isEmpty {
            s += "Large sources (\(big.map(\.title).joined(separator: ", "))) are sent in chunks and condensed first (map → reduce); every chunk is redacted the same way.\n"
        }
        s += "\n===== SYSTEM =====\n\(systemPrompt(for: config.model(for: config.provider)))\n"
        for t in p.turns {
            s += "\n===== \(t.role == .user ? "USER" : "ASSISTANT") =====\n"
            for img in t.images { s += "[image: \(img.name), \(img.width)×\(img.height), \(img.sizeLabel) — sent as-is, not redacted]\n" }
            s += t.text + "\n"
        }
        return s
    }

    // MARK: Sending

    static let mapThreshold = 60_000
    static let chunkSize = 40_000

    func send(_ text: String? = nil) {
        var q = (text ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty, text == nil, !pendingImages.isEmpty { q = "What does the attached image show? Relate it to this server if relevant." }
        guard !q.isEmpty, !streaming else { return }
        let provider: AIProvider
        do { provider = try config.makeProvider() } catch { self.error = error.localizedDescription; return }
        if text == nil { input = "" }
        error = nil
        infoLines = []
        streaming = true
        streamText = ""
        status = nil
        if config.autoContext { attachLiveContext() }
        let usedChips = chips
        chips = chips.filter { $0.kind == .tab }   // the tab summary stays; one-off context is consumed
        if let tab, tab.hasTerminal {
            let rows = Int(tab.terminal?.getWindowSize().ws_row ?? 40)
            // Redacted, like everything else that leaves the terminal: annotated screenshots are drawn from this and saved in history.
            let r = Redactor(secrets: true)
            screenSnapshot = (tab.allText().components(separatedBy: "\n").map { r.redact($0).text }, rows, tab.theme, tab.terminal?.font)
        } else {
            screenSnapshot = nil
        }
        let usedImages = text == nil ? pendingImages : []
        if text == nil { pendingImages = [] }
        let model = config.model(for: config.provider)

        // The conversation this question belongs to. Switching tab or chat while it streams must
        // not drop the answer (or the question) into another server's conversation.
        let convID = conversation.id
        streamTask = Task { [weak self] in
            guard let self else { return }
            var notes: [String] = []
            var accumulated = ""
            var stop: AIStop?
            do {
                // Big sources: map → reduce so nothing is silently dropped.
                var effective = usedChips
                for (i, c) in usedChips.enumerated() where c.body.count > Self.mapThreshold {
                    let digest = try await self.condense(c, question: q, provider: provider, model: model)
                    effective[i].body = digest
                    effective[i].title += " (condensed)"
                    effective[i].truncationNote = [c.truncationNote, "Source was \(c.body.count / 1000) KB; it was summarized in chunks (map → reduce) before this question."].compactMap { $0 }.joined(separator: " ")
                    notes.append("“\(c.title)” was \(c.body.count / 1000) KB and was condensed in chunks before answering.")
                }
                if Task.isCancelled || self.conversation.id != convID { throw CancellationError() }
                let payload = self.buildPayload(question: q, chips: effective, images: usedImages)
                var msg = AIMessage(role: .user, content: payload.userText)
                msg.images = usedImages
                msg.context = payload.contextBlock.isEmpty ? nil : String(payload.contextBlock.prefix(100_000))
                msg.contextTitles = payload.titles
                for c in effective { if let n = c.truncationNote { notes.append(n) } }
                msg.notes = notes
                self.conversation.messages.append(msg)
                if self.conversation.messages.count == 1 { self.conversation.title = String(payload.userText.prefix(60)) }
                self.persist()

                let req = AIRequest(system: self.systemPrompt(for: model), turns: payload.turns, model: model)
                self.status = "Waiting for \(model)…"
                for try await ev in AIHTTP.stream(provider, req) {
                    switch ev {
                    case .text(let t): self.status = nil; accumulated += t; self.streamText = accumulated
                    case .info(let i): self.infoLines.append(i)
                    case .stop(let s):
                        if case .refusal? = stop { break }
                        stop = s
                    }
                }
            } catch {
                self.error = error.localizedDescription
            }
            self.finishStream(accumulated, stop: stop, cancelled: Task.isCancelled, conversationID: convID)
        }
    }

    /// Copilot is shared by all windows: before acting, make sure it is bound to the active tab of
    /// the window the user is working in. Returns false (and rebinds) when it was not, so the
    /// user sees which server the next question, Insert or Run is for before anything is sent.
    func ensureBound(to window: WindowModel?) -> Bool {
        guard let window, tab !== window.active else { return true }
        bind(window.active)
        error = "Copilot switched to this window's tab (\(tab.map { $0.title } ?? "no tab")). Check the context and try again."
        return false
    }

    private func finishStream(_ text: String, stop: AIStop?, cancelled: Bool, conversationID: UUID? = nil) {
        var notes: [String] = []
        switch stop {
        case .maxTokens?: notes.append("The answer was cut off because it reached the maximum output length (max_tokens). Ask it to continue.")
        case .refusal(let why)?: notes.append("The model declined to answer" + (why.map { " (\($0))" } ?? "") + ".")
        case .other(let r)?: notes.append("Stopped: \(r)")
        default: break
        }
        if cancelled { notes.append("Stopped before the answer finished.") }
        if !text.isEmpty || !notes.isEmpty {
            var m = AIMessage(role: .assistant, content: text)
            let (images, aNotes) = renderAnnotations(text)
            m.images = images
            notes += aNotes
            m.notes = notes
            if let id = conversationID, id != conversation.id {
                // The user moved to another tab or chat: the answer goes back to the conversation
                // it was asked in, never into the one now on screen.
                if var original = AIHistory.loadAll().first(where: { $0.id == id }) {
                    original.messages.append(m)
                    original.updated = Date()
                    AIHistory.save(original)
                    reloadHistory()
                }
            } else {
                conversation.messages.append(m)
                persist()
            }
        }
        streaming = false
        streamText = ""
        status = nil
        streamTask = nil
    }

    func stop() {
        streamTask?.cancel()
    }

    /// Renders every ```annotate block in an answer against the screen captured when the question was sent.
    /// Returns one image per block (in order) and notes about anything that could not be placed.
    func renderAnnotations(_ text: String) -> ([AIImage], [String]) {
        var images: [AIImage] = [], notes: [String] = []
        for case .code(_, let lang, let body, _) in MarkdownLite.parse(text) where lang == "annotate" {
            guard let spec = AnnotationSpec.parse(body) else { notes.append("The annotated screenshot could not be drawn (the model sent invalid JSON)."); continue }
            guard let snap = screenSnapshot ?? tab.map({ t in (t.allText().components(separatedBy: "\n"), 40, t.theme, t.terminal?.font) }) else {
                notes.append("No terminal to draw the annotated screenshot from."); continue
            }
            if let out = TerminalAnnotator.render(lines: snap.lines, screenRows: snap.rows, spec: spec, theme: snap.theme, font: snap.font,
                                                  name: spec.title ?? "Annotated screenshot") {
                images.append(out.image)
                if !out.missing.isEmpty { notes.append("Not found on screen, so not highlighted: " + out.missing.map { "“\($0)”" }.joined(separator: ", ")) }
            } else {
                notes.append("None of the highlighted text was found on the terminal screen, so no screenshot was drawn.")
            }
        }
        return (images, notes)
    }

    /// `focus`: what the user wants the picture to show. nil = just mark up what's on screen.
    func quickAnnotatedScreenshot(focus: String?) {
        if let f = focus?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty {
            send("Make an annotated screenshot that answers only this: \(f)\nHighlight just the 1–3 lines on my screen that prove the answer (scope \"focus\"). Then answer in at most 3 sentences.")
        } else {
            send("Make an annotated screenshot of what is on my screen right now (scope \"screen\"): mark only the 1–3 most important lines (errors or the key result). One sentence of explanation, no recap.")
        }
    }

    private func persist() {
        conversation.updated = Date()
        AIHistory.save(conversation)
        reloadHistory()
    }

    // MARK: Map → reduce

    private func condense(_ c: ContextItem, question: String, provider: AIProvider, model: String) async throws -> String {
        let red = redactor
        let redacted = red.redact(c.body).text
        let question = red.redact(question).text   // the question goes out with every chunk
        var pieces = LogChunker.chunks(redacted, size: Self.chunkSize)
        var level = 1
        var total = pieces.count
        let mapSystem = "You condense server logs for a troubleshooting assistant. Output a compact factual digest: distinct errors/warnings with first and last timestamps and counts, notable state changes, anomalies, and anything relevant to the user's question. Keep exact error strings and identifiers. No advice."
        while true {
            var next: [String] = []
            for (i, p) in pieces.enumerated() {
                if Task.isCancelled { throw CancellationError() }
                status = "Condensing “\(c.title)” — pass \(level), part \(i + 1) of \(pieces.count)…"
                let prompt = "User's question: \(question)\n\nLog part \(i + 1) of \(pieces.count) (pass \(level)):\n```\n\(p)\n```"
                let r = try await AIHTTP.complete(provider, AIRequest(system: mapSystem, turns: [AIChatTurn(role: .user, text: prompt)], model: model, maxTokens: 4000))
                next.append("[part \(i + 1)/\(pieces.count)]\n" + r.text)
            }
            let joined = next.joined(separator: "\n\n")
            if joined.count <= Self.mapThreshold || next.count == 1 || level >= 4 {
                total = next.count
                return "Digest of \(total) parts of a \(c.body.count / 1000) KB source (map → reduce, \(level) pass\(level == 1 ? "" : "es")):\n\n" + joined
            }
            pieces = LogChunker.chunks(joined, size: Self.chunkSize)
            level += 1
        }
    }

    // MARK: Quick actions

    func quickExplainSelection() {
        guard let tab else { return }
        guard let s = AIContextBuilder.selection(tab) else { error = "Select some text in the terminal first."; return }
        replace(.selection, s)
        send("Explain the selected terminal text: what it means, whether it indicates a problem, and what to do next.")
    }

    func quickExplainLastError() {
        guard tab != nil else { return }
        if !chips.contains(where: { $0.kind == .lines || $0.kind == .remote }) { addLastLines() }
        guard chips.contains(where: { $0.kind == .lines || $0.kind == .remote }) else { return }
        send("Find the most recent error or failure in the attached output. Explain the root cause, how sure you are, and the exact commands to confirm and fix it.")
    }

    func quickNextSteps() {
        guard tab != nil else { return }
        if !chips.contains(where: { $0.kind == .lines }) { addLastLines() }
        if !chips.contains(where: { $0.kind == .docker }), tab?.docker?.containers.isEmpty == false { addDocker() }
        if !chips.contains(where: { $0.kind == .telecom }), tab?.telecom?.isEmpty == false { addTelecom() }
        send("Based on the context and our conversation, suggest the next troubleshooting steps in priority order. Start with read-only checks and give exact commands.")
    }

    func quickWriteScript() {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty {
            input = "Write a shell script that "
            focusInput += 1
        } else {
            send("Write a robust, commented shell script for this task. Use `set -euo pipefail`, avoid destructive actions unless required, and explain how to run it.\n\nTask: \(t)")
            input = ""
        }
    }

    func quickSummarize(_ kind: SummaryKind) {
        guard tab != nil else { return }
        if !chips.contains(where: { $0.kind == .lines }) { addLastLines() }
        let ask: String
        switch kind {
        case .incident:
            ask = "Write an incident summary in Markdown for this troubleshooting session using exactly these sections: ## Summary, ## Impact, ## Timeline, ## Root cause (state confidence), ## Actions taken, ## Follow-ups. Use only facts from the context and our conversation; mark unknowns as \"unknown\"."
        case .customer:
            ask = "Write a short, plain-language customer update in Markdown (no jargon, no internal hostnames, no blame): what happened, current status, what we did, what happens next, and when we will update them again (leave the time as a placeholder for the engineer to fill in). Use only facts from the context and our conversation."
        }
        send(ask)
    }

    func analyzeLog(_ item: ContextItem) {
        chips.removeAll { $0.kind == .remote }
        chips.append(item)
        send("Analyze this log. Identify errors and warnings grouped by cause, the likely root cause, a timeline of key events, and the commands to confirm and fix. If the log is clean, say so.")
    }

    // MARK: Running commands (always through the approval sheet)

    func requestRun(_ command: String) {
        guard let tab else { error = "No active terminal to run this in."; return }
        let c = CommandSafety.clean(command)
        if TerminalInjector.hasControlCharacters(c) {
            error = "This command contains hidden control characters, so RohaXterm won't type it. Copy it and check it yourself."
            return
        }
        pendingRun = PendingRun(tabID: tab.id, command: c, sessionName: tab.session.name.isEmpty ? tab.session.subtitle : tab.session.name,
                                subtitle: tab.session.subtitle, findings: CommandSafety.findings(in: c))
    }

    func confirmRun(_ run: PendingRun) {
        pendingRun = nil
        guard let tab, tab.hasTerminal, tab.status == .connected else { error = "The terminal is not connected; nothing was sent."; return }
        guard tab.id == run.tabID else { error = "The active tab changed after you approved, so nothing was sent. Ask again in the tab you want."; return }
        guard let p = TerminalInjector.payload(run.command, bracketed: bracketedPaste(tab), execute: true) else { return }
        tab.sendTextToThisTabOnly(p)
        // Audit trail: AI-suggested commands the user approved (Activity Center).
        Activity.log(.ai, "run", "Ran AI-suggested command (approved)", session: tab.session,
                     detail: Redactor().redact(run.command).text + (run.findings.isEmpty ? "" : "\nWarnings shown: " + run.findings.map { "\($0)" }.joined(separator: "; ")),
                     status: .info)
    }

    func insert(_ command: String) {
        guard let tab, tab.hasTerminal, tab.status == .connected else { error = "The terminal is not connected."; return }
        let c = CommandSafety.clean(command)
        if TerminalInjector.hasControlCharacters(c) {
            error = "This text contains hidden control characters, so RohaXterm won't type it."
            return
        }
        guard let p = TerminalInjector.payload(c, bracketed: bracketedPaste(tab), execute: false) else {
            error = "This terminal does not support bracketed paste, so a multi-line block cannot be typed safely without running it. Use Copy, or Run (with approval)."
            return
        }
        tab.sendTextToThisTabOnly(p)
        tab.focus()
    }

    func canInsertMultiline() -> Bool { tab.map(bracketedPaste) ?? false }

    private func bracketedPaste(_ tab: TabItem) -> Bool {
        tab.terminal?.terminalStateSnapshot().bracketedPasteMode ?? false
    }

    // MARK: Connection test

    static func testConnection(_ kind: AIProviderKind) async -> Result<String, Error> {
        let started = Date()
        do {
            let cfg = AIConfig.shared
            let provider = try cfg.makeProvider(kind)
            let model = cfg.model(for: kind)
            let r = try await AIHTTP.complete(provider, AIRequest(system: "You are a connectivity test. Answer with one short word.",
                                                                 turns: [AIChatTurn(role: .user, text: "Reply with: ok")], model: model, maxTokens: 1024))
            if case .refusal(let why)? = r.stop { return .failure(AIError.remote("Connected, but the model declined the test prompt\(why.map { ": \($0)" } ?? "").")) }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let reply = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return .success("Connected to \(model) in \(ms) ms" + (reply.isEmpty ? "" : " — replied “\(reply.prefix(40))”"))
        } catch {
            return .failure(error)
        }
    }
}


extension Copilot {
    /// Switches the local server to the best installed model (used by the small-model warning).
    func switchToBestLocalModel() {
        Task {
            do {
                let p = try config.makeProvider(.openai)
                let models = try await AIHTTP.listModels(p)
                if let best = AIModelPicker.best(models) {
                    config.setModel(best, for: .openai)
                    newChat()   // earlier answers from the small model would steer the new one
                    infoLines = ["Switched to \(best) and started a fresh chat."]
                } else {
                    error = "No suitable model is installed. Try: ollama pull qwen2.5:7b"
                }
            } catch {
                self.error = "Could not list installed models: \(error.localizedDescription)"
            }
        }
    }
}
