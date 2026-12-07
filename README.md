# RohaXterm: SSH, SFTP, RDP, VNC and AWS SSM client for Mac

[![Latest release](https://img.shields.io/github/v/release/bereket-09/termdeck?label=download)](https://github.com/bereket-09/termdeck/releases/latest)
![macOS 14+ on Apple Silicon](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-black?logo=apple)
[![MIT license](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

**RohaXterm is a free, open-source SSH client and session manager for macOS, with SFTP, RDP and AWS SSM built in, and the MobaXterm habits you already have.**

It gives you a folder tree of saved sessions, a Keychain vault so you aren't asked for passwords again, a file browser next to every SSH tab, live server stats, and a customer view of your fleet. It can also let AI tools run commands on your servers without ever seeing a password.

**Looking for an alternative?** If you want a MobaXterm alternative for macOS, or an open-source option next to Termius or Royal TSX, RohaXterm covers saved sessions, SSH tabs, SFTP, tunnels and RDP in one native app. It imports `MobaXterm.ini` bookmarks. It is Mac-only, has no cloud sync, team sharing or mobile app, and is much younger than those tools.

## Download

**[Download the latest release (.dmg)](https://github.com/bereket-09/termdeck/releases/latest)** for Apple Silicon Macs on macOS 14 or later.

1. Open the `.dmg` and drag **RohaXterm** into **Applications**.
2. The app is not notarized by Apple, so macOS blocks the first launch. Do one of these once:
   - Try to open it, then go to **System Settings → Privacy & Security** and click **Open Anyway** (on macOS 14, right-click the app → **Open** also works).
   - Or run:
     ```bash
     xattr -dr com.apple.quarantine /Applications/RohaXterm.app
     ```

Each release includes a `.sha256` file to check the download. The build is signed ad hoc, so after an update macOS may ask again for Keychain and folder access.

![RohaXterm: session tree, SSH terminal and live server stats](docs/screenshots/terminal.png)

> Screenshots use made-up sample data (an "Acme Shop" fleet plus one throwaway Alpine container), not real servers.

---

## Features: SSH client, SFTP browser, RDP and AWS SSM for macOS

**Sessions and vault**
- **Session tree**: nested folders, drag and drop of sessions and folders, search, Connect All on a folder, Move to…, duplicate, and per-session icon, color and theme. Each server shows its OS logo (Ubuntu, Debian, Alpine, Red Hat, Windows…) once you have connected to it.
- **MobaXterm import**: `File → Import from MobaXterm…` reads `MobaXterm.ini` bookmarks with their folders, jump hosts and key paths. Windows `Z:\…` paths are converted. It also works from the command line: `TermDeck --import-moba ~/Downloads/MobaXterm.ini`.
- **Vault**: passwords live in the macOS login Keychain (service `TermDeck`), keyed by `user@host`. One password covers every session and jump host with that login. If a saved password is rejected, you get one dialog instead of a loop. Manage them in Settings → Vault & Privacy.
- **Password managers**: on top of the Keychain, a session can point at 1Password (`op://Vault/Item/password`) or Bitwarden (`bw:item`). The Keychain is tried first, then the password manager, then you're asked. Values read from a password manager are never saved.
- **Command palette**: `⌘P` searches saved sessions, open tabs, snippets and every action. Start with `>` for actions only, `!` for snippets.
- **Snippets and runbooks**: saved commands with fill-in fields (`{{file}}`, `{{lines:100}}`, plus `{{host}}`, `{{user}}`), run in one tab or every visible tab. Multi-line snippets run as runbooks.
- **Production guard**: on sessions tagged `prod`/`production`/`live` or in a red folder, `rm -rf`, `reboot`, `DROP TABLE` and similar ask before they're sent. Per session: automatic, always or never.
- **Connect hooks**: local commands before connecting (VPN up, `aws sso login` …) and after disconnecting. A failing before-hook stops the connection.
- **More imports**: `~/.ssh/config` (with `Include` and `ProxyJump`), Ansible inventories (INI, YAML, or anything `ansible-inventory` reads) and Terraform state (AWS, GCP, Azure, DigitalOcean, Hetzner …). Existing sessions are never changed; hosts you already have are skipped.
- **Telnet and VNC**: Telnet uses a small built-in client (macOS no longer ships `telnet`); VNC opens in macOS Screen Sharing.
- **Quick connect** (⌘L): find a saved session, or type `user@host:port`.

**Terminal and connections**
- **SSH**: uses the system OpenSSH, so keys, the agent, `~/.ssh/config` and `known_hosts` all behave as usual.
  - Supports a jump host (ProxyCommand), a startup command, X11/agent forwarding, compression and extra options such as `-L`/`-A`.
  - Connections are multiplexed with ControlMaster, so SFTP, stats and agents reuse one login.
- **Terminal**: built on SwiftTerm.
  - Select to copy, and right-click to paste (Ctrl-click opens the menu).
  - 11+ themes with a separate light-mode theme, fonts, and Option as Meta.
  - Keyword highlighting that leaves full-screen apps alone.
  - Find, zoom, and logging. Press R to reconnect.
- **Tabs and windows**:
  - ⌘N for a new window. Drag tabs between windows, or use Move Tab to New Window.
  - Split 2 or 2×2, and focus mode.
  - ⌘1–9 picks a tab, ⇧⌘[ / ⇧⌘] moves between tabs.
- **MultiExec**: ⇧⌘B types into every tab in the window.
- **Local shell tabs**: typing `ssh host` in one is matched to the saved session it reaches.

**Files and server insight**
- **SFTP**: a sidebar file browser for the active SSH tab that shares its connection, so there is no second login.
  - Upload (drag and drop, or a file picker), download, mkdir, rename and delete.
  - Opening a file opens it in your editor, and every save is uploaded back.
  - It follows the terminal's folder when the shell sends OSC 7.
- **Server info bar**: OS, CPU, RAM, disk, network rate, load, uptime, users and latency for the active tab, polled over the shared connection.
- **Customers**: every top-level folder becomes a customer page. It shows servers by environment, connection state, known OS, disk warnings, notes and recent activity.
- **Docker, Kubernetes, AWS and Telecom panels**: read-only views for the server behind a tab.
  - Docker: containers.
  - Kubernetes: pods and logs.
  - AWS: EC2 host facts and cron jobs.
  - Telecom: SCTP associations, Diameter/SMPP/SIP links, and your own products' modules if you describe them in a [`products.json`](docs/products.md).
- **Activity Center**: a local SQLite log of connections, transfers and changes.

**Network and remote desktop**
- **Tunnels**: saved `-L`, `-R` and `-D` tunnels with start/stop, auto-start and error capture.
- **VPN status**: a toolbar shield for WARP, NetBird, FortiClient, GlobalProtect, WireGuard, SecoClient, ProtonVPN and others.
  - It warns you when a `[VPN: X]` folder's VPN is down.
  - It works with [VPN Hub](https://github.com/bereket-09/vpn-hub) through `termdeck://ssh?host=…&user=…` links.
- **RDP**: embedded RDP through FreeRDP 3, with drive sharing (`Settings → Connection` picks the folder; default `~/TermDeck Shared`), clipboard and a certificate prompt. Set `TERMDECK_RDP_EXTERNAL=1` to open a generated `.rdp` file in Windows App or Royal TSX instead.
- **AWS SSM**: sessions to EC2 instances or managed nodes through `aws ssm start-session`, with a region and profile per session.

**AI**
- **AI chat panel**: ask about what is on screen, using Anthropic, OpenAI-compatible or Google Gemini (beta) providers.
  - Context is redacted before it is sent.
  - History is stored as redacted JSON.
- **AI agents (MCP)**: covered [below](#ai-agents-mcp).

## Screenshots

| SFTP next to the terminal | Customer view |
|---|---|
| ![SFTP sidebar](docs/screenshots/sftp.png) | ![Customer page](docs/screenshots/customers.png) |

| Themes (Settings → Appearance) | AI Agents (Settings → AI Agents) |
|---|---|
| ![Theme picker](docs/screenshots/settings-themes.png) | ![AI agent settings](docs/screenshots/ai-agents.png) |

## Tech stack

- **Swift 6 / SwiftUI + AppKit**: a single SwiftPM executable target (`Sources/TermDeck`, about 23k lines).
- **[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)** for the terminal emulator.
- **FreeRDP 3** (Homebrew) through a small C module (`Sources/CFreeRDPBridge`).
- **System tools**: `/usr/bin/ssh` and `sftp` with ControlMaster, the macOS Keychain, `scutil`, and the `aws` CLI for SSM.
- **SQLite** for the activity log.

## Requirements

- macOS 14 (Sonoma) or later, on Apple Silicon.
- To only run RohaXterm, [download a release](#download); nothing below is needed except the optional tools.
- To build it yourself: Homebrew under `/opt/homebrew`.
- The Xcode Command Line Tools with a Swift 6 toolchain. Full Xcode is not needed.
- FreeRDP 3 from Homebrew: `brew install freerdp`.
- Optional: the AWS CLI and Session Manager plugin for SSM sessions. Windows App or Royal TSX for external RDP.

## Build from source

```bash
brew install freerdp            # once
scripts/build-app.sh            # builds dist/RohaXterm.app
scripts/build-app.sh --install  # also copies it to /Applications
open dist/RohaXterm.app
```

The script builds in release mode and bundles the FreeRDP, WinPR and OpenSSL dylibs into `Contents/Frameworks`, so the app is self-contained. It then signs the app with the hardened runtime.

A build against Homebrew's FreeRDP includes GPL codecs (see [NOTICE](NOTICE)). To build what the releases ship, without them (needs `cmake`):

```bash
scripts/build-rdp-deps.sh "$PWD/.build-rdp"
TERMDECK_RDP_PREFIX="$PWD/.build-rdp" scripts/build-app.sh
```

**Signing.** By default the app is signed ad hoc, and then macOS forgets Keychain "Always Allow" and folder-access approvals on every rebuild. To keep them:
1. Create a self-signed code-signing certificate named **`TermDeck Local`** in Keychain Access (Certificate Assistant → Create a Certificate → Code Signing). The script finds it automatically.
2. Or set `TERMDECK_SIGN_IDENTITY` to another identity.

Set `TERMDECK_SCRATCH` to move the SwiftPM build folder (default `.build`).

**Command-line helpers** (run the binary at `RohaXterm.app/Contents/MacOS/TermDeck`):

| Flag | What it does |
|---|---|
| `--import-moba <file>` | Import MobaXterm bookmarks |
| `--list` | Print saved sessions |
| `--mcp` | Run as an MCP server for AI tools |
| `--agent-selftest`, `--askpass-selftest`, `--ai-selftest`, `--customers-selftest`, `--activity-selftest`, `--docker-selftest`, `--telecom-selftest`, `--cloud-selftest` | Built-in self-tests with stubbed SSH |

## AI agents (MCP)

RohaXterm can serve your saved sessions to AI tools (Claude Code, VS Code, Claude Desktop, Cursor …) over the Model Context Protocol. An agent can then run commands on your servers **without opening a tab and without password prompts**. RohaXterm logs in with its own vault and reuses its ControlMaster connections, so the agent never sees a password or key.

1. Settings → **AI Agents** → turn on *Let AI tools use my sessions* (off by default).
2. Connect a tool: click **Add to Claude Code**, or run:
   ```bash
   claude mcp add --scope user termdeck -- /Applications/RohaXterm.app/Contents/MacOS/TermDeck --mcp
   ```
   For other clients, use `command: …/TermDeck` and `args: ["--mcp"]`.

Tools: `list_sessions`, `run_command`, `read_file`, `list_tabs`, `open_tab`, `read_terminal`, `screenshot_terminal`, `send_to_terminal`.

Safety:
- You choose how commands are approved: read-only commands run straight away and others wait for your approval in a floating RohaXterm window, or always ask, or trust everything.
- Destructive commands always ask.
- Folders can be hidden from agents.
- Only RohaXterm's own bridge binary can talk to the app's socket.
- Every call is recorded in the Activity Center.

`TermDeck --agent-selftest` exercises the whole path with stubbed SSH.

## Project layout

```
Package.swift                SwiftPM manifest (SwiftTerm + FreeRDP C target)
Sources/TermDeck/            the app
  App.swift, MainWindow.swift, Sidebar.swift, Tabs.swift   windows, session tree, tabs
  SSHCommand.swift, AskPass*.swift, Vault.swift            OpenSSH, ControlMaster, Keychain
  RemoteFiles.swift          SFTP browser
  ServerStats.swift, LiveStatus.swift                      info bar and live state
  Customers.swift            customer pages
  Docker.swift, Cloud*.swift, Telecom.swift, SSM.swift     server panels
  Tunnels.swift, VPN.swift, DeepLink.swift                 tunnels, VPN status, termdeck:// links
  RDP*.swift                 RDP engines (FreeRDP, external)
  AI/                        AI chat panel, providers, redaction
  Agent/                     MCP server, policy, approvals
  MobaImporter.swift         MobaXterm .ini import
Sources/CFreeRDPBridge/      C bridge to FreeRDP 3
scripts/build-app.sh         build, bundle dylibs, sign, install
scripts/bundle-dylibs.py     copies Homebrew dylibs into the .app
Resources/                   app icon, entitlements
docs/                        platform assessment, backlog audit, screenshots
```

## Files on disk

RohaXterm was called TermDeck; its data folder and Keychain service keep the old name so existing installs carry on unchanged.

- Library: `~/Library/Application Support/TermDeck/library.json` (no secrets)
- Customer host facts: `~/Library/Application Support/TermDeck/hostfacts.json`
- Products catalogue (optional, yours): `~/Library/Application Support/TermDeck/products.json`
- Activity log: `~/Library/Application Support/TermDeck/activity.sqlite` (passwords are never recorded)
- AI history: `~/Library/Application Support/TermDeck/ai/` (redacted)
- Snippets: `~/Library/Application Support/TermDeck/snippets.json`
- SSH control sockets: `~/Library/Caches/TermDeck/cm/`

## Status

RohaXterm is in daily personal use, at version **0.1.0**. It has no automated test suite yet; the built-in `--*-selftest` flags cover the vault, agent, AI, customer, Docker, Telecom and cloud paths.

Planned next, from [`docs/PLATFORM-ASSESSMENT.md`](docs/PLATFORM-ASSESSMENT.md) and [`docs/ADVANCED-BACKLOG-AUDIT.md`](docs/ADVANCED-BACKLOG-AUDIT.md):
- Monitoring and server health alerts
- A log explorer
- Automation workflows
- Support reports
- A network diagnostics toolbox
- Session export/import as JSON

## License

MIT. See [LICENSE](LICENSE). The released app also bundles FreeRDP, WinPR and OpenSSL (all Apache-2.0). [NOTICE](NOTICE) lists the bundled libraries, and the build copies their licence texts into the app.
