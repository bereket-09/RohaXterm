import Foundation

enum SessionKind: String, Codable, CaseIterable, Identifiable {
    case ssh, sftp, rdp, local, ssm, telnet, vnc
    var id: String { rawValue }
    var label: String {
        switch self {
        case .ssh: "SSH"
        case .sftp: "SFTP"
        case .rdp: "RDP"
        case .local: "Local shell"
        case .ssm: "AWS SSM"
        case .telnet: "Telnet"
        case .vnc: "VNC"
        }
    }
    var symbol: String {
        switch self {
        case .ssh: "terminal"
        case .sftp: "folder.badge.gearshape"
        case .rdp: "display"
        case .local: "apple.terminal"
        case .ssm: "cloud"
        case .telnet: "network"
        case .vnc: "rectangle.on.rectangle"
        }
    }
    var defaultPort: Int {
        switch self {
        case .ssh, .sftp: 22
        case .rdp: 3389
        case .local, .ssm: 0
        case .telnet: 23
        case .vnc: 5900
        }
    }
}

/// Settings for RDP sessions. Rendering is external for now; the embedded
/// FreeRDP engine (phase 2) reads the same options.
struct RDPOptions: Codable, Hashable {
    var domain: String = ""
    /// 0 x 0 means "fit the tab".
    var width: Int = 0
    var height: Int = 0
    /// Share a Mac folder into the remote session as drive "Mac" (like MobaXterm's drive mount).
    /// Which folder is set app-wide in Settings → Connection (default ~/TermDeck Shared).
    var redirectDrives: Bool = true
    var redirectClipboard: Bool = true
    var redirectAudio: Bool = false
    var fullscreen: Bool = false
}

/// AWS Systems Manager session. The target (instance ID or managed node) is the session's host.
struct SSMOptions: Codable, Hashable {
    var region: String = ""
    var profile: String = ""
    /// Run through AWS-StartInteractiveCommand (works when only that document is allowed).
    /// Empty = the account's default shell document.
    var shellCommand: String = "bash -l"

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        region = try c.decodeIfPresent(String.self, forKey: .region) ?? ""
        profile = try c.decodeIfPresent(String.self, forKey: .profile) ?? ""
        shellCommand = try c.decodeIfPresent(String.self, forKey: .shellCommand) ?? "bash -l"
    }
}

struct Session: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var kind: SessionKind = .ssh
    /// Folder path, one entry per level, e.g. ["NMB Bank", "PROD"].
    var folder: [String] = []
    var host: String = ""
    var port: Int = 22
    var username: String = ""
    var keyPath: String = ""
    /// Password manager reference used after the Keychain: op://vault/item/field or bw:item.
    var secretRef: String = ""
    var jumpHost: String = ""
    var jumpPort: Int = 22
    var jumpUser: String = ""
    var jumpKeyPath: String = ""
    var extraArgs: String = ""
    var startupCommand: String = ""
    var notes: String = ""
    var rdp = RDPOptions()
    var ssm = SSMOptions()
    var lastUsed: Date?
    // Appearance & behaviour
    /// SF Symbol name; empty = default for the kind.
    var icon: String = ""
    /// TagColor raw value; empty = none.
    var color: String = ""
    /// Seconds between SSH keepalives. -1 = app default, 0 = off.
    var keepAlive: Int = -1
    /// 0 = app default.
    var fontSize: Double = 0
    /// Empty = app default.
    var themeID: String = ""
    var logOutput: Bool = false
    var x11Forwarding: Bool = false
    var agentForwarding: Bool = false
    var compression: Bool = false
    /// Don't type TermDeck's shell aliases into this session.
    var noShellAliases: Bool = false
    /// Ask before risky commands: automatic (production only), always or never.
    var commandGuard: GuardSetting = .auto
    /// Local commands run before connecting (a non-zero exit cancels) and after the tab closes.
    var hooks = SessionHooks()
    /// Logo key of the OS last seen on this server (e.g. "debian"); set on connect.
    var osID: String = ""
    /// Free-form labels such as "db", "smsc", "primary" (shown on the customer page).
    var tags: [String] = []

    var symbol: String { icon.isEmpty ? kind.symbol : icon }
    /// The OS logo to show instead of the kind's symbol (a chosen icon always wins).
    var osLogo: String { icon.isEmpty ? osID : "" }

    /// Everything that decides which machine and account a connection reaches.
    /// Two sessions with the same endpoint talk to the same server the same way.
    struct Endpoint: Hashable {
        let kind: SessionKind, host: String, port: Int, username: String, keyPath: String
        let jumpHost: String, jumpPort: Int, jumpUser: String, jumpKeyPath: String, extraArgs: String
        let ssmRegion: String, ssmProfile: String
    }
    var endpoint: Endpoint {
        Endpoint(kind: kind, host: host, port: port, username: username, keyPath: keyPath,
                 jumpHost: jumpHost, jumpPort: jumpPort, jumpUser: jumpUser, jumpKeyPath: jumpKeyPath, extraArgs: extraArgs,
                 ssmRegion: ssm.region, ssmProfile: ssm.profile)
    }

    var vaultAccount: String { "\(username)@\(host)" }
    var jumpVaultAccount: String { "\(jumpUser)@\(jumpHost)" }

    var subtitle: String {
        switch kind {
        case .local: return "Local shell"
        case .ssm:
            return ([host, ssm.region, ssm.profile].filter { !$0.isEmpty }).joined(separator: " · ")
        default:
            let u = username.isEmpty ? "" : "\(username)@"
            let p = port == kind.defaultPort ? "" : ":\(port)"
            return "\(u)\(host)\(p)"
        }
    }

    static func blank(kind: SessionKind = .ssh, folder: [String] = []) -> Session {
        Session(name: "", kind: kind, folder: folder, port: kind.defaultPort)
    }

    // Tolerant decoding so new fields never break an older library file.
    init(id: UUID = UUID(), name: String, kind: SessionKind = .ssh, folder: [String] = [], host: String = "", port: Int = 22, username: String = "") {
        self.id = id; self.name = name; self.kind = kind; self.folder = folder
        self.host = host; self.port = port; self.username = username
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        kind = try c.decodeIfPresent(SessionKind.self, forKey: .kind) ?? .ssh
        folder = try c.decodeIfPresent([String].self, forKey: .folder) ?? []
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? kind.defaultPort
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        keyPath = try c.decodeIfPresent(String.self, forKey: .keyPath) ?? ""
        secretRef = try c.decodeIfPresent(String.self, forKey: .secretRef) ?? ""
        jumpHost = try c.decodeIfPresent(String.self, forKey: .jumpHost) ?? ""
        jumpPort = try c.decodeIfPresent(Int.self, forKey: .jumpPort) ?? 22
        jumpUser = try c.decodeIfPresent(String.self, forKey: .jumpUser) ?? ""
        jumpKeyPath = try c.decodeIfPresent(String.self, forKey: .jumpKeyPath) ?? ""
        extraArgs = try c.decodeIfPresent(String.self, forKey: .extraArgs) ?? ""
        startupCommand = try c.decodeIfPresent(String.self, forKey: .startupCommand) ?? ""
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        rdp = try c.decodeIfPresent(RDPOptions.self, forKey: .rdp) ?? RDPOptions()
        ssm = try c.decodeIfPresent(SSMOptions.self, forKey: .ssm) ?? SSMOptions()
        lastUsed = try c.decodeIfPresent(Date.self, forKey: .lastUsed)
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? ""
        color = try c.decodeIfPresent(String.self, forKey: .color) ?? ""
        keepAlive = try c.decodeIfPresent(Int.self, forKey: .keepAlive) ?? -1
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 0
        themeID = try c.decodeIfPresent(String.self, forKey: .themeID) ?? ""
        logOutput = try c.decodeIfPresent(Bool.self, forKey: .logOutput) ?? false
        x11Forwarding = try c.decodeIfPresent(Bool.self, forKey: .x11Forwarding) ?? false
        agentForwarding = try c.decodeIfPresent(Bool.self, forKey: .agentForwarding) ?? false
        compression = try c.decodeIfPresent(Bool.self, forKey: .compression) ?? false
        noShellAliases = try c.decodeIfPresent(Bool.self, forKey: .noShellAliases) ?? false
        osID = try c.decodeIfPresent(String.self, forKey: .osID) ?? ""
        commandGuard = try c.decodeIfPresent(GuardSetting.self, forKey: .commandGuard) ?? .auto
        hooks = try c.decodeIfPresent(SessionHooks.self, forKey: .hooks) ?? SessionHooks()
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
    }
}

/// Look of a folder in the tree: SF Symbol, tint and optional logo image.
struct FolderMeta: Codable, Hashable {
    var icon: String = ""
    var color: String = ""
    /// File name inside SessionStore.logosDir.
    var logo: String = ""
}

enum TunnelKind: String, Codable, CaseIterable, Identifiable {
    case local, remote, dynamic
    var id: String { rawValue }
    var label: String {
        switch self {
        case .local: "Local (-L)"
        case .remote: "Remote (-R)"
        case .dynamic: "SOCKS (-D)"
        }
    }
}

struct Tunnel: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String = ""
    var kind: TunnelKind = .local
    var listenPort: Int = 8080
    var destHost: String = "localhost"
    var destPort: Int = 80
    /// Session whose host/credentials carry the tunnel.
    var viaSession: UUID?
    var autoStart: Bool = false

    var summary: String {
        switch kind {
        case .local: "localhost:\(listenPort) → \(destHost):\(destPort)"
        case .remote: "remote:\(listenPort) → \(destHost):\(destPort)"
        case .dynamic: "SOCKS on localhost:\(listenPort)"
        }
    }
}

/// Profile for a customer. Every top-level folder is a customer; the profile is
/// optional extra information keyed by that folder's name.
struct CustomerProfile: Codable, Hashable {
    var displayName: String = ""
    /// VPN this customer needs (overrides the "[VPN: …]" tag in the folder name).
    var vpn: String = ""
    var notes: String = ""
    var contacts: String = ""
    /// One link per line, "Title | https://…" or just a URL.
    var links: String = ""
    /// Ticket key prefixes, e.g. "OPS" (used to collect related tickets from activity notes).
    var ticketPrefixes: String = ""
    var created: Date = Date()

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        vpn = try c.decodeIfPresent(String.self, forKey: .vpn) ?? ""
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        contacts = try c.decodeIfPresent(String.self, forKey: .contacts) ?? ""
        links = try c.decodeIfPresent(String.self, forKey: .links) ?? ""
        ticketPrefixes = try c.decodeIfPresent(String.self, forKey: .ticketPrefixes) ?? ""
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
    }
}

struct SessionLibrary: Codable {
    var version = 1
    var folders: [[String]] = []
    var sessions: [Session] = []
    var folderMeta: [String: FolderMeta] = [:]
    var tunnels: [Tunnel] = []
    /// Keyed by the customer's top-level folder name.
    var customers: [String: CustomerProfile] = [:]

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        folders = try c.decodeIfPresent([[String]].self, forKey: .folders) ?? []
        sessions = try c.decodeIfPresent([Session].self, forKey: .sessions) ?? []
        folderMeta = try c.decodeIfPresent([String: FolderMeta].self, forKey: .folderMeta) ?? [:]
        tunnels = try c.decodeIfPresent([Tunnel].self, forKey: .tunnels) ?? []
        customers = try c.decodeIfPresent([String: CustomerProfile].self, forKey: .customers) ?? [:]
    }
}

/// A folder in the session tree, built from the flat library.
struct FolderNode: Identifiable {
    var path: [String]
    var children: [FolderNode] = []
    var sessions: [Session] = []
    var id: String { FolderNode.key(path) }
    var name: String { path.last ?? "Sessions" }
    var totalCount: Int { sessions.count + children.reduce(0) { $0 + $1.totalCount } }

    static func key(_ path: [String]) -> String { path.joined(separator: "\u{1F}") }
}
