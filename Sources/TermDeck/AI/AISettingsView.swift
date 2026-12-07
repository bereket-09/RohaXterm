import AppKit
import SwiftUI

/// Settings tab body for Settings → AI.
struct AISettingsView: View {
    @ObservedObject private var cfg = AIConfig.shared
    @State private var keyInput = ""
    @State private var hasKey = false
    @State private var fetched: [String] = []
    @State private var fetchState: String?
    @State private var fetching = false
    @State private var testing = false
    @State private var testResult: (ok: Bool, text: String)?
    @State private var confirmClear = false

    private var kind: AIProviderKind { cfg.provider }

    var body: some View {
        Form {
            Section {
                Picker("Active provider", selection: $cfg.providerChoiceID) {
                    ForEach(cfg.providerChoices) { Text($0.label).tag($0.id) }
                }
                if kind == .gemini {
                    Label("Beta: the request format follows Google's public docs but has not been verified against a live key yet.", systemImage: "flask")
                        .font(.caption).foregroundStyle(.orange)
                }
                if kind == .antigravity {
                    Label("Prompts are sent to Google through the Antigravity CLI. Redaction applies first, exactly as for other providers.", systemImage: "icloud.and.arrow.up")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if cfg.localOnly && kind != .openai {
                    Label("“Local models only” is on, so this provider is blocked. Pick OpenAI-compatible with a local URL.", systemImage: "hand.raised.fill")
                        .font(.caption).foregroundStyle(.red)
                }
            }

            Section("\(kind == .antigravity ? (cfg.antigravityAccount?.label ?? kind.label) : kind.label) connection") {
                if kind == .openai {
                    Picker("Preset", selection: presetBinding) {
                        Text("Custom").tag("")
                        ForEach(OpenAIPreset.all) { Text($0.name).tag($0.id) }
                    }
                }
                if kind == .antigravity {
                    antigravityConnection
                } else {
                    TextField(kind == .openai ? "Base URL" : "Base URL (advanced / gateway)", text: baseURLBinding)
                        .font(.system(.body, design: .monospaced))
                    LabeledContent(kind == .openai ? "API key (not needed for local servers)" : "API key") {
                        HStack(spacing: 8) {
                            SecureField("", text: $keyInput, prompt: Text(hasKey ? "•••••••• saved — paste to replace" : "Paste API key"))
                                .textFieldStyle(.roundedBorder)
                                .frame(minWidth: 220, maxWidth: 320)
                                .onSubmit { if !keyInput.isEmpty { saveKey() } }
                            Button("Save to Keychain") { saveKey() }.disabled(keyInput.isEmpty)
                            if hasKey { Button("Remove", role: .destructive) { removeKey() } }
                        }
                    }
                    Text(hasKey ? "A key is stored in your login Keychain (account “\(kind.keyAccount)”). It is never written to settings files." : "No key stored. Keys are saved only in the macOS Keychain.")
                        .font(.caption).foregroundStyle(.secondary)

                }

                HStack {
                    TextField("Model", text: modelBinding).font(.system(.body, design: .monospaced))
                    Menu("Choose") {
                        if modelChoices.isEmpty { Text(isLocalEndpoint ? "Press Fetch models to list installed models" : "No models yet") }
                        ForEach(modelChoices, id: \.self) { m in Button(m) { cfg.setModel(m, for: kind) } }
                    }.fixedSize()
                    Button(fetching ? "Fetching…" : "Fetch models") { fetchModels() }.disabled(fetching)
                }
                if let s = fetchState { Text(s).font(.caption).foregroundStyle(.secondary) }
                if isLocalEndpoint {
                    Text("Local servers can only run models installed on this Mac (ollama pull <model>). GPT-4o and other OpenAI models are cloud-only: choose the OpenAI preset and add an OpenAI API key to use them.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if kind == .anthropic {
                    Text("Uses adaptive thinking and streaming. For Opus 5.x and Sonnet 5.5 a server-side refusal fallback is requested (beta header server-side-fallback-2026-07-01, fallbacks: \"default\"), so a policy refusal is retried on a fallback model instead of failing. The system prompt is cached.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button(testing ? "Testing…" : "Test connection") { test() }.disabled(testing)
                    if let r = testResult {
                        Label(r.text, systemImage: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .font(.caption).foregroundStyle(r.ok ? .green : .red).textSelection(.enabled)
                    }
                }
            }

            Section("Privacy") {
                Toggle("Local models only (block cloud providers)", isOn: $cfg.localOnly)
                Text("When on, nothing is sent unless the endpoint is on this Mac or a private network, such as Ollama or LM Studio.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Redact secrets (private keys, passwords, tokens, AWS keys, JWTs, Authorization headers)", isOn: $cfg.redactSecrets)
                Toggle("Redact IPv4 addresses (replaced with consistent [IP-n] placeholders)", isOn: $cfg.redactIPs)
                Toggle("Redact hostnames and domain names", isOn: $cfg.redactHosts)
                Toggle("Automatically include the terminal screen, server info and Docker status with every question", isOn: $cfg.autoContext)
                Stepper("Terminal lines to include: \(cfg.tailLines)", value: $cfg.tailLines, in: 20...2000, step: 20)
                Toggle("Save chat history on this Mac", isOn: $cfg.saveHistory)
                HStack {
                    Text("History is redacted JSON in ~/Library/Application Support/TermDeck/ai/ and contains no keys.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Folder") { NSWorkspace.shared.open(AIHistory.dir) }
                    Button("Clear History…", role: .destructive) { confirmClear = true }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshKey()
            if kind == .antigravity { return }
            let url = cfg.baseURL(for: .openai).lowercased()
            if kind == .openai, url.contains("localhost") || url.contains("127.0.0.1") { fetchModels(autoSelect: true) }
        }
        .onChange(of: cfg.providerChoiceID) { refreshKey(); testResult = nil; fetched = []; fetchState = nil }
        .confirmationDialog("Delete all saved AI chats?", isPresented: $confirmClear) {
            Button("Delete All", role: .destructive) { AIHistory.deleteAll(); Copilot.shared.newChat(); Copilot.shared.reloadHistory() }
        } message: { Text("This cannot be undone.") }
    }

    // MARK: Antigravity

    @ViewBuilder private var antigravityConnection: some View {
        let accounts = cfg.antigravityAccounts
        if accounts.isEmpty {
            Label("No Antigravity wrapper found in ~/.local/bin (antigrav1, antigrav2, …). Set a custom executable below.", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
        } else if let a = cfg.antigravityAccount {
            LabeledContent("Executable") { Text(a.path).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
        }
        TextField("Custom executable (optional)", text: $cfg.antigravityCustomPath, prompt: Text("/path/to/antigrav-wrapper"))
            .font(.system(.body, design: .monospaced))
        Text("Signed in through the Antigravity CLI (separate profile). RohaXterm stores no key and never reads the CLI's profile. If the CLI reports it is not logged in, run \(cfg.antigravityAccount?.name ?? "antigrav1") once in Terminal to sign in. Requests run `\(cfg.antigravityAccount?.name ?? "antigrav1") -p … --sandbox --mode plan` in an empty temporary folder; the CLI's tools are never auto-approved.")
            .font(.caption).foregroundStyle(.secondary)
    }

    // MARK: Bindings

    private var modelBinding: Binding<String> {
        Binding(get: { cfg.model(for: kind) }, set: { cfg.setModel($0, for: kind) })
    }
    private var baseURLBinding: Binding<String> {
        Binding(get: { cfg.baseURL(for: kind) }, set: { cfg.setBaseURL($0, for: kind) })
    }
    private var presetBinding: Binding<String> {
        Binding(get: { OpenAIPreset.all.first { AIHTTP.normalize($0.baseURL) == AIHTTP.normalize(cfg.baseURL(for: .openai)) }?.id ?? "" },
                set: { id in
                    guard let p = OpenAIPreset.all.first(where: { $0.id == id }) else { return }
                    cfg.setBaseURL(p.baseURL, for: .openai)
                    fetched = []
                    if id == "openai" {
                        if !cfg.model(for: .openai).hasPrefix("gpt") && !cfg.model(for: .openai).hasPrefix("o") { cfg.setModel("gpt-4o-mini", for: .openai) }
                    } else {
                        // Local server: load what is installed and pick one if the current model isn't there.
                        fetchModels(autoSelect: true)
                    }
                })
    }
    /// A local server only offers what is installed on it; suggestions such as
    /// gpt-4o are cloud models and are shown only for a cloud endpoint.
    private var isLocalEndpoint: Bool {
        let u = cfg.baseURL(for: kind).lowercased()
        return kind == .openai && (u.contains("localhost") || u.contains("127.0.0.1") || u.contains("[::1]"))
    }
    private var modelChoices: [String] {
        if isLocalEndpoint { return fetched }
        var out = fetched
        for m in kind.suggestedModels where !out.contains(m) { out.append(m) }
        return out
    }

    // MARK: Actions

    private func refreshKey() {
        keyInput = ""
        hasKey = Vault.password(for: kind.keyAccount) != nil
    }
    private func saveKey() {
        if Vault.setPassword(keyInput.trimmingCharacters(in: .whitespacesAndNewlines), for: kind.keyAccount) { refreshKey() }
        else { testResult = (false, "Could not write to the Keychain.") }
    }
    private func removeKey() { Vault.delete(kind.keyAccount); refreshKey() }

    private func fetchModels(autoSelect: Bool = false) {
        fetching = true; fetchState = nil
        let k = kind
        Task {
            do {
                let p = try cfg.makeProvider(k)
                let models = try await AIHTTP.listModels(p)
                fetched = models
                let current = cfg.model(for: k)
                if (autoSelect || !models.isEmpty) && !models.isEmpty && !models.contains(current) {
                    // Prefer a general chat model over embedding models.
                    let pick = k == .antigravity ? (AntigravityDecoder.pickDefault(models) ?? models[0]) : (AIModelPicker.best(models) ?? models[0])
                    cfg.setModel(pick, for: k)
                    fetchState = "\(models.count) models installed. “\(current)” isn't one of them, so “\(pick)” was selected."
                } else {
                    fetchState = "\(models.count) models available."
                }
            } catch {
                fetchState = "Could not fetch models: \(error.localizedDescription)"
            }
            fetching = false
        }
    }

    private func test() {
        testing = true; testResult = nil
        let k = kind
        Task {
            switch await Copilot.testConnection(k) {
            case .success(let s): testResult = (true, s)
            case .failure(let e): testResult = (false, e.localizedDescription)
            }
            testing = false
        }
    }
}


/// Picks a sensible default from a local server's installed models: the
/// largest general chat model up to ~14B (bigger ones are usually too slow).
enum AIModelPicker {
    static func size(_ name: String) -> Double? {
        let n = name.lowercased()
        guard let r = n.range(of: #"(\d+(?:\.\d+)?)b\b"#, options: .regularExpression) else { return nil }
        return Double(n[r].dropLast())
    }
    static func best(_ models: [String]) -> String? {
        let chat = models.filter { m in
            let l = m.lowercased()
            return !l.contains("embed") && !l.contains("amharic") && !l.contains("vision") && !l.contains("whisper")
        }
        let sized = chat.compactMap { m in size(m).map { (m, $0) } }.filter { $0.1 <= 14 }
        return sized.max { $0.1 < $1.1 }?.0 ?? chat.first
    }
}
