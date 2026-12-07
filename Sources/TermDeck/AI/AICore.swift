import Foundation
import SwiftUI

// MARK: - Provider kinds

enum AIProviderKind: String, Codable, CaseIterable, Identifiable {
    case anthropic, openai, gemini, antigravity
    var id: String { rawValue }
    var label: String {
        switch self {
        case .anthropic: "Anthropic Claude"
        case .openai: "OpenAI-compatible"
        case .gemini: "Google Gemini (beta)"
        case .antigravity: "Google Antigravity CLI"
        }
    }
    /// False for providers that sign in through their own CLI (no key in TermDeck).
    var usesKey: Bool { self != .antigravity }
    /// Everything except Ollama/LM Studio-style endpoints sends data off this Mac; Antigravity sends it to Google.
    var isCloudOnly: Bool { self != .openai }
    /// Keychain account used through `Vault`.
    var keyAccount: String { "ai:\(rawValue)" }
    var defaultModel: String {
        switch self {
        case .anthropic: "claude-opus-5-5"
        case .openai: "gpt-4o-mini"
        case .gemini: "gemini-2.5-flash"
        case .antigravity: "gemini-4-hydrogen-medium"
        }
    }
    var defaultBaseURL: String {
        switch self {
        case .anthropic: "https://api.anthropic.com"
        case .openai: "http://localhost:11434/v1"
        case .gemini: "https://generativelanguage.googleapis.com"
        case .antigravity: ""
        }
    }
    var suggestedModels: [String] {
        switch self {
        case .anthropic: ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]
        case .openai: ["gpt-4o-mini", "gpt-4o", "llama3.2", "qwen2.5-coder"]
        case .gemini: ["gemini-2.5-flash", "gemini-2.5-pro"]
        case .antigravity: ["gemini-4-hydrogen-medium", "gemini-3.8-flash-medium", "claude-sonnet-4-6"]
        }
    }
}

struct OpenAIPreset: Identifiable, Hashable {
    let id: String, name: String, baseURL: String
    static let all = [
        OpenAIPreset(id: "ollama", name: "Ollama (local)", baseURL: "http://localhost:11434/v1"),
        OpenAIPreset(id: "lmstudio", name: "LM Studio (local)", baseURL: "http://localhost:1234/v1"),
        OpenAIPreset(id: "openai", name: "OpenAI", baseURL: "https://api.openai.com/v1"),
    ]
}

// MARK: - Errors

enum AIError: LocalizedError {
    case noKey(AIProviderKind)
    case cloudBlocked(String)
    case badURL(String)
    case http(Int, String)
    case decode(String)
    case remote(String)
    case notConnected

    var errorDescription: String? {
        switch self {
        case .noKey(let k): "No API key saved for \(k.label). Add one in Settings → AI."
        case .cloudBlocked(let h): "“Local models only” is on, and \(h) is not a local endpoint. Nothing was sent."
        case .badURL(let s): "Invalid URL: \(s)"
        case .http(let c, let m):
            (c == 404 && m.lowercased().contains("model"))
                ? "HTTP \(c): \(m). That model isn't available on this server. Open Settings → AI, press Fetch models and choose one that is installed."
                : "HTTP \(c): \(m)"
        case .decode(let m): "Unexpected response: \(m)"
        case .remote(let m): m
        case .notConnected: "The SSH connection is not ready yet, so the remote command could not run."
        }
    }
}

// MARK: - Wire types

struct AIChatTurn: Equatable, Codable {
    enum Role: String, Codable { case user, assistant }
    var role: Role
    var text: String
    /// Images the user attached to this turn (screenshots, photos). Sent natively to providers that accept them.
    var images: [AIImage] = []

    init(role: Role, text: String, images: [AIImage] = []) {
        self.role = role; self.text = text; self.images = images
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decode(Role.self, forKey: .role)
        text = try c.decode(String.self, forKey: .text)
        images = try c.decodeIfPresent([AIImage].self, forKey: .images) ?? []
    }
}

enum AIStop: Equatable {
    case endTurn
    case maxTokens
    case refusal(String?)
    case other(String)
}

enum AIStreamEvent: Equatable {
    case text(String)
    case info(String)
    case stop(AIStop)
}

struct AIRequest {
    var system: String
    var turns: [AIChatTurn]
    var model: String
    var maxTokens: Int = 32_000
}

// MARK: - Settings (no secrets here; keys live in the Keychain via Vault)

@MainActor
final class AIConfig: ObservableObject {
    static let shared = AIConfig()
    private let d = UserDefaults.standard

    @Published var provider: AIProviderKind { didSet { d.set(provider.rawValue, forKey: "ai.provider") } }
    @Published var localOnly: Bool { didSet { d.set(localOnly, forKey: "ai.localOnly") } }
    @Published var redactSecrets: Bool { didSet { d.set(redactSecrets, forKey: "ai.redact.secrets") } }
    @Published var redactIPs: Bool { didSet { d.set(redactIPs, forKey: "ai.redact.ips") } }
    @Published var redactHosts: Bool { didSet { d.set(redactHosts, forKey: "ai.redact.hosts") } }
    @Published var tailLines: Int { didSet { d.set(tailLines, forKey: "ai.tailLines") } }
    @Published var saveHistory: Bool { didSet { d.set(saveHistory, forKey: "ai.saveHistory") } }
    /// Send the current terminal screen, server info and Docker status with every question.
    @Published var autoContext: Bool { didSet { d.set(autoContext, forKey: "ai.autoContext") } }
    /// Executable of the selected Antigravity account (a `~/.local/bin/antigravN` wrapper or the custom path).
    @Published var antigravityPath: String { didSet { d.set(antigravityPath, forKey: "ai.antigravity.path") } }
    /// Optional extra executable (any wrapper around the Antigravity CLI).
    @Published var antigravityCustomPath: String { didSet { d.set(antigravityCustomPath, forKey: "ai.antigravity.custom") } }
    @Published private var models: [String: String]
    @Published private var baseURLs: [String: String]

    private init() {
        provider = AIProviderKind(rawValue: d.string(forKey: "ai.provider") ?? "") ?? .anthropic
        localOnly = d.bool(forKey: "ai.localOnly")
        redactSecrets = d.object(forKey: "ai.redact.secrets") as? Bool ?? true
        redactIPs = d.bool(forKey: "ai.redact.ips")
        redactHosts = d.bool(forKey: "ai.redact.hosts")
        let t = d.integer(forKey: "ai.tailLines")
        tailLines = t > 0 ? t : 120
        saveHistory = d.object(forKey: "ai.saveHistory") as? Bool ?? true
        autoContext = d.object(forKey: "ai.autoContext") as? Bool ?? true
        antigravityPath = d.string(forKey: "ai.antigravity.path") ?? ""
        antigravityCustomPath = d.string(forKey: "ai.antigravity.custom") ?? ""
        models = d.dictionary(forKey: "ai.models") as? [String: String] ?? [:]
        baseURLs = d.dictionary(forKey: "ai.baseURLs") as? [String: String] ?? [:]
    }

    /// Settings key for a model: Antigravity accounts each keep their own.
    private func modelKey(_ k: AIProviderKind) -> String {
        k == .antigravity ? "antigravity:\(antigravityAccount?.path ?? "")" : k.rawValue
    }
    func model(for k: AIProviderKind) -> String {
        let m = models[modelKey(k)] ?? ""
        return m.isEmpty ? k.defaultModel : m
    }
    func setModel(_ m: String, for k: AIProviderKind) {
        models[modelKey(k)] = m
        d.set(models, forKey: "ai.models")
    }

    // MARK: Antigravity accounts

    var antigravityAccounts: [AntigravityAccount] { AntigravityAccount.all(custom: antigravityCustomPath) }
    /// The selected account, or the first discovered one when nothing valid is selected.
    var antigravityAccount: AntigravityAccount? {
        let all = antigravityAccounts
        return all.first { $0.path == antigravityPath } ?? all.first
    }
    /// Provider label including the account, e.g. "Antigravity · account 1".
    var providerLabel: String { provider == .antigravity ? (antigravityAccount?.label ?? provider.label) : provider.label }

    /// One entry per selectable provider; Antigravity contributes one entry per account.
    struct ProviderChoice: Identifiable, Hashable { let id: String; let label: String }
    var providerChoices: [ProviderChoice] {
        var out = AIProviderKind.allCases.filter { $0 != .antigravity }.map { ProviderChoice(id: $0.rawValue, label: $0.label) }
        let accts = antigravityAccounts
        out += accts.isEmpty ? [ProviderChoice(id: "antigravity", label: AIProviderKind.antigravity.label)]
                             : accts.map { ProviderChoice(id: "antigravity:" + $0.path, label: $0.label) }
        return out
    }
    var providerChoiceID: String {
        get { provider == .antigravity ? (antigravityAccount.map { "antigravity:" + $0.path } ?? "antigravity") : provider.rawValue }
        set {
            if newValue.hasPrefix("antigravity") {
                provider = .antigravity
                if newValue.hasPrefix("antigravity:") { antigravityPath = String(newValue.dropFirst("antigravity:".count)) }
            } else if let k = AIProviderKind(rawValue: newValue) { provider = k }
        }
    }
    func baseURL(for k: AIProviderKind) -> String {
        let u = baseURLs[k.rawValue] ?? ""
        return u.isEmpty ? k.defaultBaseURL : u
    }
    func setBaseURL(_ u: String, for k: AIProviderKind) {
        baseURLs[k.rawValue] = u
        d.set(baseURLs, forKey: "ai.baseURLs")
    }

    var redactor: Redactor {
        Redactor(secrets: redactSecrets, ips: redactIPs, hostnames: redactHosts)
    }

    /// Builds the provider for the current settings, reading the key from the Keychain.
    func makeProvider(_ k: AIProviderKind? = nil) throws -> AIProvider {
        let kind = k ?? provider
        if kind == .antigravity {
            if localOnly { throw AIError.cloudBlocked("Google (Antigravity CLI)") }
            guard let a = antigravityAccount else {
                throw AIError.remote("No Antigravity CLI found. Install the wrappers in ~/.local/bin (antigrav1, antigrav2, …) or set a custom executable in Settings → AI.")
            }
            return AntigravityProvider(executable: a.path)
        }
        let key = Vault.password(for: kind.keyAccount) ?? ""
        let base = baseURL(for: kind)
        let p: AIProvider
        switch kind {
        case .anthropic: p = AnthropicProvider(apiKey: key, baseURL: base)
        case .openai: p = OpenAICompatProvider(apiKey: key, baseURL: base)
        case .gemini: p = GeminiProvider(apiKey: key, baseURL: base)
        case .antigravity: throw AIError.remote("Antigravity is handled above.")
        }
        if localOnly, !p.isLocalEndpoint { throw AIError.cloudBlocked(URL(string: base)?.host ?? base) }
        if p.requiresKey, key.isEmpty { throw AIError.noKey(kind) }
        return p
    }
}

// MARK: - Destructive command detection

enum CommandSafety {
    struct Finding: Equatable { let label: String }

    private static let rules: [(String, String)] = [
        (#"\brm\s+(-[a-zA-Z]*\s+)*-[a-zA-Z]*[rR]"#, "recursive delete (rm -r)"),
        (#"\brm\s+(-[a-zA-Z]*\s+)*--recursive"#, "recursive delete (rm --recursive)"),
        (#"\bmkfs(\.\w+)?\b"#, "formats a filesystem (mkfs)"),
        (#"\bdd\b[^\n]*\bof="#, "raw write with dd of="),
        (#"\b(shutdown|reboot|poweroff|halt)\b"#, "shuts down or reboots the machine"),
        (#"\binit\s+[06]\b"#, "changes runlevel (halt/reboot)"),
        (#"\bsystemctl\s+(stop|disable|mask|kill|restart|isolate)\b"#, "stops/disables/restarts a service"),
        (#"\bservice\s+\S+\s+(stop|restart)\b"#, "stops/restarts a service"),
        (#"\bkill\s+(-9|-KILL|-SIGKILL)\b"#, "kill -9"),
        (#"\b(pkill|killall)\b"#, "kills processes by name"),
        (#"\biptables\s+(-F|--flush|-X|-P)\b"#, "flushes or changes firewall policy"),
        (#"\b(nft\s+flush|ufw\s+(disable|reset)|firewall-cmd\s+--panic)"#, "disables the firewall"),
        (#"(?i)\b(drop|truncate)\s+(table|database|schema)\b"#, "SQL DROP/TRUNCATE"),
        (#"(?i)\bdelete\s+from\s+\w+\s*(;|$)"#, "SQL DELETE without WHERE"),
        (#"\bdocker\s+(rm|rmi|stop|kill|restart|prune|system\s+prune|volume\s+(rm|prune)|network\s+rm)\b"#, "removes/stops Docker objects"),
        (#"\bdocker[\s-]compose\s+(down|rm|stop|kill)\b"#, "docker compose down/stop"),
        (#"\bdocker\s+compose\s+(down|rm|stop|kill)\b"#, "docker compose down/stop"),
        (#"\bkubectl\s+(delete|drain|cordon|scale\s+[^\n]*--replicas=0)\b"#, "kubectl delete/drain/scale to zero"),
        (#"\bchmod\s+(-[a-zA-Z]+\s+)*(-R|--recursive)?\s*[0-7]*777\b"#, "chmod 777 (world-writable)"),
        (#"\bchmod\s+-R\b"#, "recursive chmod"),
        (#"\bchown\s+-R\b"#, "recursive chown"),
        (#">\s*/dev/(sd|nvme|vd|xvd|hd|disk)"#, "writes to a block device"),
        (#">\s*/etc/"#, "overwrites a file in /etc"),
        (#":\(\)\s*\{\s*:\|:&\s*\};:"#, "fork bomb"),
        (#"\b(curl|wget)\b[^\n|]*\|\s*(sudo\s+)?(ba|z)?sh\b"#, "pipes a download into a shell"),
        (#"\bmv\s+[^\n]*\s+/dev/null\b"#, "moves data to /dev/null"),
        (#"\b(userdel|groupdel|passwd\s+-l|deluser)\b"#, "removes/locks accounts"),
        (#"\bcrontab\s+-r\b"#, "removes the crontab"),
        (#"\b(wipefs|fdisk|parted|sgdisk|shred)\b"#, "partition/wipe tool"),
        (#"\b(mysqladmin\s+drop|dropdb|redis-cli\s+flush(all|db))\b"#, "drops a database"),
        (#"\bgit\s+(push\s+[^\n]*--force|reset\s+--hard|clean\s+-[a-z]*f)"#, "destructive git operation"),
        // Network changes that can cut the server (and this session) off.
        (#"\bip\s+(-\S+\s+)*l(i(nk?)?)?\s+s(et?)?\b[^\n]*\bdown\b"#, "takes a network interface down"),
        (#"\b(ifdown|ifconfig\s+\S+\s+down)\b"#, "takes a network interface down"),
        (#"\bnmcli\b[^\n]*\b(down|delete|disconnect)\b"#, "takes a network connection down"),
        (#"\bip\s+(-\S+\s+)*(a(d(dr?)?)?|address|r(o(u(te?)?)?)?|n(e(i(gh?)?)?)?)\s+(f(l(u(sh?)?)?)?|del(ete)?)\b"#, "removes IP addresses or routes"),
        (#"\bss\b[^\n]*(\s-[a-zA-Z]*K|\s--ki?l?l?\b)"#, "kills network sockets (ss --kill)"),
        (#"\bsort\b[^\n]*(\s-[a-zA-Z]*o|\s--o[a-z]*=?|\s--comp[a-z]*)"#, "sort writes a file or runs a program"),
    ]
    private static let compiled: [(NSRegularExpression, String)] = rules.compactMap { r, l in
        (try? NSRegularExpression(pattern: r, options: [])).map { ($0, l) }
    }

    static func findings(in command: String) -> [Finding] {
        let ns = command as NSString
        var out: [Finding] = []
        for (re, label) in compiled where re.firstMatch(in: command, range: NSRange(location: 0, length: ns.length)) != nil {
            if !out.contains(where: { $0.label == label }) { out.append(Finding(label: label)) }
        }
        if command.range(of: #"\bsudo\b"#, options: .regularExpression) != nil {
            out.append(Finding(label: "runs with sudo (root privileges)"))
        }
        return out
    }

    static func isDestructive(_ command: String) -> Bool {
        findings(in: command).contains { $0.label != "runs with sudo (root privileges)" }
    }

    /// Strips leading shell prompts ("$ ", "# ") from each line of a model-produced block.
    static func clean(_ block: String) -> String {
        block.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            var s = String(line)
            for p in ["$ "] where s.hasPrefix(p) { s.removeFirst(p.count); break }
            return s
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
