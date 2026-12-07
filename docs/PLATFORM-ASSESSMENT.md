# TermDeck → Infrastructure Support Workstation: Assessment

Status: **draft for review**. No major refactoring starts until this is approved (spec §12).
Snapshot: 2026-11-26, about 6,400 lines of Swift in one SwiftPM executable plus a C bridge to FreeRDP.

Legend: ✅ implemented · [~] partial · ❌ missing · [?] needs investigation · [!] blocked
Layer: **Core** platform · **BI** built-in module · **OPT** optional module · **CON** external connector · **3P** future third-party plugin

---

## 1. Existing application feature audit

| Area | What exists today | Verified how |
|---|---|---|
| SSH terminal | System OpenSSH (`/usr/bin/ssh`) in a SwiftTerm PTY, with ControlMaster multiplexing, jump host (ProxyCommand), keys, startup command, extra args, X11 (`-Y`), agent (`-A`) and compression (`-C`) | Live login by you (host-key and password dialogs) |
| Credential vault | macOS login Keychain (`TermDeck` service, keyed `user@host` or `key:/path`). The app binary is its own `SSH_ASKPASS`, with retry detection so a rejected password isn't looped | Live login by you |
| Session library | JSON at `~/Library/Application Support/TermDeck/library.json`: nested folders, folder icon, color and logo, session icon and color, recent, drag-and-drop, search | Build plus the MobaXterm import |
| MobaXterm import | `.ini` bookmarks → 122 sessions in 65 folders, jump hosts, CrossOver `Z:\` key paths | Ran on your file, and every key path resolved |
| Tabs and windows | Tabs, Home tab, multi-window, drag tabs between windows, detach, split 2, 2 or 2×2, focus mode, full screen, ⌘1–9 | Build only (not visually confirmed) |
| Terminal features | Select to copy, right-click paste, find (SwiftTerm find bar), zoom, 11 themes with ANSI palettes, padding, copy all, save output, clear and reset, logging via `script(1)`, bell, activity badges | Build only |
| MultiExec | Broadcast keystrokes to every tab in a window, with per-tab exclusion | Build only |
| Keepalive and reconnect | Global and per-session `ServerAliveInterval`/`CountMax`, press R to reconnect, optional auto-reconnect on exit 255 | Build only |
| SFTP | `/usr/bin/sftp` batch mode over the same ControlMaster: browse, upload (including drag and drop), download, mkdir, rename, delete, edit-in-place with auto re-upload. Shown as a sidebar pane or as its own tab | Build only |
| Server info bar | Polls every 3 s over the mux: CPU, RAM, disk, network rate, load, uptime, users and latency (Linux) | Build only |
| Tunnels | Saved `-L`, `-R` and `-D` tunnels with start/stop, auto-start and error capture | Build only |
| VPN status | Toolbar shield and panel for WARP, NetBird, FortiClient, GlobalProtect, WireGuard, SecoClient, ProtonVPN and others. Detected via `scutil --nc`, `warp-cli`, `netbird` and tunnel interfaces. Includes connect/disconnect where possible, VPN Hub launch, and a warning when a `[VPN: X]` folder's VPN is down | Status commands checked on your Mac |
| RDP | Session type and options. External `.rdp` launch works. An embedded FreeRDP 3 engine (C bridge, drive and clipboard redirection, certificate prompt) is **in progress** | Not yet |
| Appearance | Light, dark and system modes, plus a separate light-mode terminal theme | Build only |

## 2. Current architecture

```mermaid
flowchart LR
  subgraph App["TermDeck.app (single SwiftPM executable)"]
    UI["SwiftUI shell: MainWindow, Sidebar, TabStrip, Home, Settings"]
    Tabs["TabItem / WindowModel (tabs, split, MultiExec)"]
    Term["TDTerminalView (SwiftTerm)"]
    Files["RemoteFilesModel + FileBrowserView"]
    Stats["ServerStatsModel"]
    Tun["TunnelManager"]
    VPN["VPNMonitor"]
    RDP["RDPEngine → ExternalRDP / FreeRDPEngine"]
    Store["SessionStore (JSON)"]
    Vault["Vault (Keychain)"]
    Ask["AskPass (same binary)"]
  end
  UI --> Tabs --> Term
  Tabs --> Files & Stats & RDP
  UI --> Store & VPN & Tun
  Term -->|PTY| SSH["/usr/bin/ssh (ControlMaster)"]
  Files -->|"sftp -b over mux"| SSH
  Stats -->|"ssh sh -s over mux"| SSH
  Tun --> SSH2["/usr/bin/ssh -N"]
  SSH -->|SSH_ASKPASS| Ask --> Vault
  RDP --> FreeRDP["libfreerdp3 (bundled dylibs)"]
  VPN --> sys["scutil / warp-cli / netbird / getifaddrs"]
```

**Strengths worth keeping:**
- Delegating to OpenSSH means full compatibility with your `~/.ssh/config`, agent, FIDO keys, certificates and every cipher.
- The ControlMaster design means one login feeds the terminal, the file browser, stats and future tools.

**Limitations:**
1. Everything is in one target. Views reach singletons (`SessionStore.shared`, `AppSettings.shared`) directly, and there are no module boundaries, no event bus and no navigation registry.
2. There is no persistence beyond the session library: no workspaces, activity log or notes history.
3. "Customer" exists only implicitly, as a top-level folder name.
4. There's a security gap in the askpass helper (see §8).
5. Ad-hoc signing makes the Keychain re-ask after every rebuild.

## 3. Proposed modular architecture

```mermaid
flowchart TB
  subgraph Core["TermDeckCore (no UI)"]
    M[Models & Storage<br/>SQLite + JSON]:::c
    EB[EventBus]:::c
    CE[Connection engine<br/>ConnectionProvider protocol]:::c
    V[Vault broker<br/>Keychain + Touch ID]:::c
    MR[ModuleRegistry<br/>manifests, lifecycle, permissions]:::c
    CR[ConnectorRegistry]:::c
    AI[AI framework<br/>provider protocol, approval gate]:::c
    WS[Workspace manager]:::c
  end
  subgraph Shell["TermDeckShell (UI)"]
    Nav[Navigation registry]:::u
    CP[Command palette]:::u
    DSys[Design system]:::u
  end
  subgraph Mods["Built-in modules (separate SwiftPM targets)"]
    T[Terminal/SSH]:::m
    R[Remote Desktop]:::m
    F[Files/SFTP]:::m
    Cu[Customers]:::m
    Ac[Activity]:::m
    Mo[Monitoring]:::m
    Lg[Logs]:::m
    Nt[Network tools]:::m
    Tn[Tunnels + VPN]:::m
    Au[Automation]:::m
    Cop[AI Copilot]:::m
  end
  subgraph Conn["Connectors"]
    J[Jira]:::k
    S[Slack]:::k
    G[Grafana/Prometheus]:::k
    Cl[AWS/Azure/GCP]:::k
  end
  Mods --> Core
  Shell --> Core
  Mods --> Shell
  Conn --> Core
  classDef c fill:#1f3b5c,color:#fff
  classDef u fill:#3b2f5c,color:#fff
  classDef m fill:#1f5c3b,color:#fff
  classDef k fill:#5c4a1f,color:#fff
```

**Contracts in Core** (sketch):

```swift
struct ModuleManifest: Codable {
    let id: String              // "termdeck.files"
    let name, description, version, author: String
    let kind: ModuleKind        // .builtIn, .optional, .thirdParty
    let permissions: Set<Permission>   // .credentials(.reference), .network, .filesystem(.downloads), .exec(.remote)
    let dependencies: [String: VersionRange]
    let appVersions: VersionRange
    let navigation: [NavEntry]  // rail item, tab kinds, command-palette actions
    let settingsSchema: SettingsSchema?
    let capabilities: Set<Capability>  // .tabContent(kind), .sidebarPane, .sessionAction, .eventConsumer
}

@MainActor protocol TermDeckModule: AnyObject {
    static var manifest: ModuleManifest { get }
    init(context: ModuleContext)       // scoped access to Core services, filtered by permissions
    func activate() async throws
    func deactivate() async
    func health() -> ModuleHealth
}

protocol Connector { static var manifest: ConnectorManifest { get }; func test() async -> ConnectorStatus /* auth, actions, refresh */ }
```

- **Modules vs connectors:** A connector supplies data and actions from an external service, such as Jira tickets. A module owns UI and workflows. A connector never registers navigation on its own.
- **Third-party plugins [?]:** These should load out of process, as XPC services with a signed bundle, an explicit permission manifest and no direct Keychain access (credentials only through the vault broker by reference). Loading Swift dylibs in-process would be faster to build but cannot isolate failures or permissions, so it is not recommended. Developer ID signing is needed before shipping this.

## 4–5. Feasibility matrix and existing vs missing

| # | Feature | Status | Layer | Feasibility / approach |
|---|---|---|---|---|
| **01 Connection Manager** |||||
| | SSH, jump host, ProxyCommand | ✅ | Core | OpenSSH |
| | ProxyJump (`-J`) chains | [~] | Core | One jump via ProxyCommand. Multi-hop is easy (`-J a,b`) |
| | RDP | [~] | BI | FreeRDP 3 embedded engine in progress. External launch works |
| | VNC | ❌ | BI | Easy: hand `vnc://` to Screen Sharing. Embedded needs libvncclient (GPL) [?] |
| | Telnet | ❌ | Core | macOS has no telnet binary. Write a small Swift client (Network.framework) or use `nc` |
| | Serial | ❌ | Core | POSIX termios on `/dev/cu.*` straight into SwiftTerm. Easy |
| | Mosh | ❌ | Core | Shell out to `mosh` (brew), same PTY model. Easy |
| | SFTP / SCP | ✅ / [~] | BI | SFTP done. SCP is used implicitly; add an explicit mode |
| | FTP/FTPS | ❌ | OPT | Use libcurl (ships with macOS). Medium effort |
| | Profiles, groups, recent, search | ✅ | Core | |
| | Favorites | ❌ | Core | Trivial |
| | Import `~/.ssh/config` | ❌ | Core | Parse `Host` blocks, resolve with `ssh -G`. Easy |
| | Import/export profiles | [~] | Core | MobaXterm import only. JSON export is trivial |
| | Auto-reconnect | ✅ | Core | |
| | Connection health and history | [~] | Core | Status dots and latency exist. History needs the Activity store |
| **02 Terminal Engine** |||||
| | Tabs, split panes, local and remote | ✅ | Core | Splits are fixed 2/2/4. Free-form nested splits come later |
| | Themes, fonts, ANSI, scrollback, search | ✅ | Core | |
| | Shell profiles | ❌ | Core | Easy (local shell, args, env) |
| | Command history | ❌ | BI | Per-host history needs shell integration (OSC 133). Medium |
| | Session recording | [~] | Core | `script(1)` log. Asciinema-style replay is medium |
| | Broadcast / multi-server exec | ✅ / [~] | Core | Keystroke broadcast done. Command fan-out with results belongs in Automation |
| | Persistent workspaces | ❌ | Core | See 05 |
| **03 Remote Desktop** |||||
| | RDP embedded, full screen, clipboard, drives, audio, resolution | [~] | BI | In progress (FreeRDP). Audio [?] |
| | Multi-monitor | [?] | BI | FreeRDP `/multimon` maps to multiple NSWindows. Hard |
| | Reconnect, saved profiles | [~] | BI | |
| **04 Vault** |||||
| | Keychain, keys, passphrases, host key verification | ✅ | Core | |
| | SSH agent integration | [~] | Core | Uses the system agent through OpenSSH. No UI to list or add keys |
| | Touch ID, vault timeout | ❌ | Core | `LAContext` gating before release, with a time window. Easy |
| | Credential profiles (shared logins) | [~] | Core | Implicit through `user@host`. Named profiles need a model change |
| | Masking and redaction | [~] | Core | Never shown in the UI. Logs aren't redacted (see §8) |
| | External secret managers (1Password, Vault) | ❌ | CON | `op` CLI and HashiCorp Vault API [?] |
| **05 Workspace Manager** | All | ❌ | Core | Serialize windows, tabs (session IDs), layout and panel state. Medium |
| **06 SFTP & Files** |||||
| | Remote browse, transfer, edit, permissions view | ✅ | BI | |
| | Dual pane local and remote | ❌ | BI | Medium |
| | Transfer queue, pause/resume, history | [~] | BI | Per-op spinner only. A queue needs progress parsing; resume via `reget`/`reput` |
| | chmod, compare, sync, rsync | ❌ | BI | `chmod` over sftp, `rsync -e ssh` over the mux. Medium |
| **07 Infrastructure Overview** | Live stats per open tab | [~] | BI | Collector exists. Needs a background poller per server and a dashboard |
| **08 Activity & Audit** | All | ❌ | BI | SQLite event store fed by an EventBus. Local app activity only, clearly labeled. Remote command audit is out of scope unless shell integration is enabled |
| **09 Network Toolbox** | Ping, trace, DNS, port, TLS, HTTP, whois | ❌ | BI | System tools plus Network.framework. Easy to medium. Packet capture is [!] (needs root/BPF) |
| **10 Monitoring** | Alerts, history, multi-server | ❌ | BI | Extend ServerStats with storage and thresholds plus UserNotifications |
| **11 Log Explorer** | Streaming, search, highlighting | ❌ | BI | `ssh … tail -F`/`journalctl -f` over the mux into a virtualized list. Medium |
| **12 Command Library & Automation** | Snippets to workflows | ❌ | BI | Snippets are easy. Multi-server runs over the mux with per-host result capture. Medium |
| **13 AI Assistant** | All | ❌ | BI | Provider protocol (Anthropic, OpenAI, Gemini, local Ollama). Approval gate before any execution, plus redaction of secrets and IPs on request |
| **14 Docker** | All | ❌ | OPT | `docker` CLI over the mux, with JSON output. Medium |
| **15 Kubernetes** | All | ❌ | OPT | Local `kubectl` contexts, or over the mux. Medium |
| **16 Database** | All | ❌ | OPT | PostgresNIO, MySQLNIO, RediStack, MongoKitten through an SSH tunnel. Large |
| **17 X11** | `-Y` forwarding | [~] | OPT | Needs XQuartz installed and a detection UI. XDMCP [?] |
| **Customers (§6)** | | ❌ ([~] via folders) | BI | Promote top-level folders to Customer entities with environments. Migration is straightforward because your folders are already "Customer › PROD/DEV" |
| **VPN awareness** | | ✅ | BI | Already maps the `[VPN: X]` folder tag. Move it into Customer.vpn |
| **Connectors (§5)** | Jira first | ❌ | CON | Jira Cloud REST v3 with an API token in the vault. Slack and Grafana after that |
| **Command palette, global search** | | [~] | Core | The quick-connect search exists. A full ⌘K palette needs the nav registry |
| **Plugin architecture (§8)** | | ❌ | Core | See §3 |

## 6. Recommended module boundaries

| Target | Owns | Depends on |
|---|---|---|
| `TermDeckCore` | Models, storage (JSON to SQLite), EventBus, Vault broker, ConnectionProvider, ModuleRegistry, AI gate | Foundation, Security, SQLite3 |
| `TermDeckShell` | Design system, window, rail, tabs, palette, nav registry, settings host | Core |
| `ModTerminal` | SSH, local, serial, mosh, telnet tabs; MultiExec; logging | Core, Shell, SwiftTerm |
| `ModRemoteDesktop` | RDP (FreeRDP bridge), VNC | Core, Shell, CFreeRDPBridge |
| `ModFiles` | SFTP pane, dual pane, transfer queue | Core, Shell |
| `ModCustomers` | Customer profiles, inventory, environments, notes | Core, Shell |
| `ModActivity` | Event store UI, reports | Core, Shell |
| `ModMonitoring` | Collectors, dashboard, alerts | Core, Shell |
| `ModLogs`, `ModNetTools`, `ModAutomation`, `ModTunnelsVPN`, `ModCopilot` | As named | Core, Shell |
| `Connectors/*` | Jira, Slack, … | Core only |

Each module uses only Core and Shell, never another module. Modules talk to each other through EventBus events and Core service protocols. For example, Copilot asks for "terminal output of tab X" through a Core API, not by importing ModTerminal.

## 7. External libraries

| Need | Recommendation | Status |
|---|---|---|
| Terminal | SwiftTerm (MIT) | in use |
| SSH / SFTP / SCP / rsync | System OpenSSH and rsync | in use |
| RDP | FreeRDP 3 (Apache-2.0), bundled dylibs | in progress |
| VNC | Screen Sharing via `vnc://` first, then libvncclient (GPL-2, licensing check) [?] | |
| Storage | System `libsqlite3` (or GRDB.swift if we want migrations) | |
| FTP/FTPS | libcurl (system) | |
| Databases | PostgresNIO, MySQLNIO, RediStack, MongoKitten | P3 |
| AI | Plain URLSession clients per provider (no heavy SDKs) | |
| Charts | Swift Charts (system) | |

No new dependencies until the module that needs them is approved.

## 8. Security assessment

| Finding | Severity | Fix |
|---|---|---|
| **Askpass helper can be abused locally.** Any process running as you can start `TermDeck.app/Contents/MacOS/TermDeck` with `TERMDECK_ASKPASS=1` and a prompt like `root@host's password:`, and it prints the stored password. The Keychain ACL trusts the TermDeck binary, so there's no prompt. | **High** | Askpass becomes a thin client that asks the running app over a 0700 Unix socket with a per-connection random nonce. The app answers only for nonces it issued. The helper never reads the Keychain itself. **First task.** |
| Ad-hoc signing changes the designated requirement on every build, so the Keychain re-prompts and "Always Allow" can't stick | Medium | Stable signing identity (local self-signed now, Developer ID for distribution) |
| Session logs (`~/Library/Logs/TermDeck`) are plaintext and can capture typed secrets (sudo prompts echo nothing, but pasted tokens do) | Medium | Warn on enable, 0600 files, optional retention period |
| No Touch ID or timeout before secrets are used | Medium | `LAContext` gate with a configurable window |
| `library.json` holds hostnames, usernames and key paths (no secrets) | Low | Keep, optionally encrypt at rest later |
| Host keys handled by OpenSSH `known_hosts` with a confirmation dialog | OK | |
| ControlMaster sockets in a 0700 cache dir | OK | |
| VPN connect/disconnect calls `scutil`, `warp-cli` and `netbird` only on user click | OK | |
| AI (future): secrets in terminal output | n/a | Redaction pass, approval before any command, no credential access for AI |

## 9. Prioritized roadmap

- **P0, finish the foundation:**
  - Askpass broker
  - Stable signing and Touch ID
  - Embedded RDP done and tested on a real host
  - `~/.ssh/config` import
  - ProxyJump chains
  - Workspace restore
  - SFTP transfer queue
- **P1, support workstation:**
  - Core/module split
  - Customers module (folder migration)
  - Activity Center (SQLite)
  - Server inventory and background monitoring
  - Log Explorer
  - Network toolbox
  - Command library
  - ⌘K palette
- **P2, differentiation:**
  - AI Copilot with approval gate
  - Jira connector
  - Slack
  - Automation workflows
  - Docker
  - Kubernetes
- **P3, ecosystem:**
  - Database studio
  - Cloud connectors
  - Out-of-process plugin SDK
  - Team sharing

## 10. First five implementation tasks (after approval)

1. **Security: askpass broker and stable signing.** Close the local password-disclosure path. Add a local signing identity so Keychain approvals persist, and a Touch ID gate with a timeout.
2. **Core extraction (no behavior change).** Split into `TermDeckCore`, `TermDeckShell` and module targets. Add `ModuleManifest`, `ModuleRegistry`, `EventBus` and the nav registry. Re-home the existing features as built-in modules. Done when every current feature still works, with a smoke-test checklist.
3. **Activity store.** Add SQLite with events (connect, disconnect, failure, transfer, tunnel, RDP), session notes and a searchable timeline view. Label it as local app activity.
4. **Customers module.** Customer entity: name, VPN, environments, servers with tags/OS/notes, Jira keys. Migrate the top-level folders, so "NMB Bank [VPN: Cisco]" becomes customer *NMB Bank*, VPN *Cisco*, environments *PROD*, *PROD DR* and *DEV / LAB*. The profile page combines servers, recent activity and live status.
5. **Workspaces.** Save and restore windows, tabs, splits and panels. Add per-customer workspace templates.
