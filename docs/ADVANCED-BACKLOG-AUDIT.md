# Advanced Platform Backlog: Audit and Sequencing

Status: **draft for your review.** No major refactor or new module starts until you approve the sequence in §16.
Snapshot: 2026-11-26. TermDeck is about 8,000 lines of Swift plus a FreeRDP C bridge. This audit builds on [PLATFORM-ASSESSMENT.md](PLATFORM-ASSESSMENT.md).

**Status:** ✅ implemented · [~] partial · ❌ missing · [?] needs investigation · [!] blocked
**Class:** **CORE** platform · **BI** built-in module · **OPT** optional module · **CON** external connector · **3P** future third-party plugin
**Complexity:** S = up to 1 day · M = 2–4 days · L = 1–2 weeks · XL = more than 2 weeks
**Shared foundations** that many rows depend on, none of which exist yet (F5 was dropped after the connector descoping in §8):
- **F1 Event store:** SQLite activity database plus an in-process EventBus.
- **F2 Customer model:** customer, environment and server entities.
- **F3 Remote exec service:** runs commands over the SSH ControlMaster, single or multi-host, capturing stdout, stderr and exit code.
- **F4 AI provider layer.**
- ~~**F5 Connector framework.**~~ Dropped.
- **F6 Notification service.**

What already exists and gets reused:
- ControlMaster multiplexing, which **F3** builds on.
- The askpass broker, Vault and Touch ID gate.
- ServerStats collector.
- Highlighter and stream pipeline, which captures terminal output.
- SFTPRunner.
- TunnelManager.
- VPNMonitor.

---

## 1. AI Infrastructure Copilot (BI, depends on F4 and F3)

Nothing exists yet. Every row is ❌ unless noted.

| Feature | Status | Class | Cx | Notes / dependencies |
|---|---|---|---|---|
| Explain commands / errors / output, Linux and Windows | ❌ | BI | M | Selected text or the last N lines of a tab (the stream pipeline already has them) plus the provider layer |
| Natural language → command | ❌ | BI | S | Shown with "Insert into terminal". Never auto-run |
| Bash / PowerShell script generation | ❌ | BI | S | Same chat surface. Save to the Command Library (§6) |
| Explain config files | ❌ | BI | S | Open the file via SFTP, then "Ask AI" |
| Troubleshooting procedures, performance tips | ❌ | BI | S | Prompting plus context (server stats, OS) |
| SSH / RDP connectivity help | ❌ | BI | M | Feed `ssh -v` output, VPN state and RDP error codes as context |
| **Log Analyzer:** summarize, recurring errors, anomalies, root cause, critical errors, next steps | ❌ | BI | M | Pull the log via F3 (`tail -n`, `journalctl`). Chunk large logs and summarize hierarchically. **No silent truncation** |
| Compare logs across servers | ❌ | BI | M | F3 multi-host |
| **Remote Support:** RDP screenshot analysis | ❌ | BI | S | Capture a frame from the FreeRDP buffer (already in memory) and send it as an image. Vision-capable models only |
| Event Viewer / PowerShell / service failures | ❌ | BI | S | Prompting. A Windows host needs WinRM or RDP clipboard input [?] |
| **Context awareness:** customer, server, protocol, permitted output/files, activity | ❌ | BI | M | Needs F2 and F1. Every attachment shows as a removable chip before sending |
| **Providers:** Anthropic Claude, OpenAI, Gemini, Ollama, OpenAI-compatible | ❌ | CORE (F4) | M | One `AIProvider` protocol and URLSession HTTPS clients (no official Swift SDKs). Claude defaults to `claude-opus-5-5`, with others selectable. Local models via Ollama / LM Studio at localhost |
| Model selection, API keys, conversation history | ❌ | CORE | S | Keys in the Keychain. History in SQLite (F1) |
| **Safety:** approval before execution, destructive-command highlighting, command preview | ❌ | CORE | M | Execution goes through F3 with an approval sheet. A destructive-pattern classifier (rm -rf, mkfs, dd, DROP, shutdown, iptables -F…) adds a red banner |
| Redaction, never expose keys or passwords | [~] | CORE | S | The vault is already isolated from everything (broker). Add a redaction pass for tokens, keys, passwords and optionally IPs, plus a preview of what's sent |
| Execution history | ❌ | CORE | S | F1 |

## 2. Activity Center and Audit Trail (BI, depends on F1)

| Feature | Status | Class | Cx | Notes |
|---|---|---|---|---|
| SSH / RDP connection history, timestamps, duration, failures, reconnects, status changes | ❌ | BI | M | Tabs already emit every state change. Persist them to F1 |
| Active session overview | [~] | BI | S | Status dots and "N open" exist. Needs a dashboard list |
| File activity: uploads, downloads, sizes, source/destination, failures | [~] | BI | S | `RemoteFilesModel` performs these. Size and error capture need adding, then F1 |
| Terminal session history and transcripts | [~] | BI | S | Raw output logging to `~/Library/Logs/TermDeck` exists. Link the log files to sessions in F1 |
| Command history, timestamps, exit codes | ❌ | BI | L | **Only with shell integration** (OSC 133 prompt marks, injected or opt-in rc snippet). It is labeled "locally captured, best effort", never "audited". Server-side audit (auditd) is a separate connector [?] |
| Admin activity: profile, credential, workspace, module, integration, AI and automation changes | ❌ | BI | S | Emit events from SessionStore, Vault, settings and modules |
| Dashboard: timeline, search, filters, export, ticket references, notes | ❌ | BI | M | SQLite FTS5 for search. CSV/Markdown/PDF export. Ticket keys are plain text (no Jira connector) |

## 3. Customer Infrastructure Manager (BI, CORE data model F2)

| Feature | Status | Class | Cx | Notes |
|---|---|---|---|---|
| Customer profiles, inventory, PROD/STAGING/DEV, grouping | [~] | CORE+BI | M | Implicit today: top-level folders plus environment detection (PROD/DEV/DR icons), and the VPN tag is parsed. Migrate folders to real entities **without breaking the tree** |
| Server tags | ❌ | CORE | S | `Session.tags` |
| Customer docs and notes | [~] | BI | S | Per-session `notes` exists. Add customer-level Markdown notes |
| SSH / RDP association | ✅ | — | — | Sessions already live in customer folders |
| Health overview | [~] | BI | M | ServerStats works per open tab. Needs background polling (§4) |
| Recent activity, tickets, troubleshooting history | ❌ | BI | S each | Need F1 and §7 |
| Customer command library and monitoring config | ❌ | BI | S | Scoped by customer in §6 and §4 |

## 4. Monitoring and Server Health (BI, depends on F3, F1, F6)

| Feature | Status | Class | Cx | Notes |
|---|---|---|---|---|
| CPU, RAM, disk, network, uptime, latency, OS | [~] | BI | — | ✅ live for the **active** SSH tab (server info bar) |
| Availability monitoring without an open tab | ❌ | BI | M | Background TCP/SSH probe. Needs a master connection or a key/vault login, so a monitoring pool must respect VPN state |
| Service status, process monitoring | ❌ | BI | S | `systemctl is-active`, `ps` via F3 |
| Usage history and charts | ❌ | BI | M | Store samples in SQLite with downsampling. Swift Charts |
| Thresholds and alerts | ❌ | BI | S | F6 |
| Health dashboard, multi-server and customer overview | ❌ | BI | M | |
| Optional agent | ❌ | OPT | XL | Not recommended initially. Agentless over SSH covers the need |
| External monitoring (Prometheus/Grafana/Zabbix…) | ❌ | CON | M each | §8 |

## 5. Log Explorer (BI, depends on F3)

| Feature | Status | Class | Cx | Notes |
|---|---|---|---|---|
| Live streaming, multiple sources, multi-server | ❌ | BI | M | `tail -F` / `journalctl -f` / `docker logs -f` / `kubectl logs -f` over the mux into a virtualized list |
| Search, regex, severity filter, error highlighting | [~] | BI | S | The keyword highlighter rules can be reused for severity tagging |
| Saved queries, comparison, export | ❌ | BI | S | |
| AI analysis, pattern detection, incident summaries | ❌ | BI | M | §1 |
| Sources: syslog, journald, nginx, apache, auth.log, Java, Docker, k8s | ❌ | BI | S each | Presets with parsers |
| Windows Event Logs | ❌ [?] | CON | L | Needs WinRM/PowerShell remoting or an SSH-enabled Windows host |

## 6. Automation and Workflow Engine (BI, depends on F3, F1)

| Feature | Status | Class | Cx | Notes |
|---|---|---|---|---|
| Command library: saved, categories, variables, templates, favorites, customer-scoped | ❌ | BI | M | `{{var}}` prompts. Paste into a tab or run via F3 |
| Shell / PowerShell scripts, multi-server, sequential, per-host results | ❌ | BI | M | F3. Results grid with exit codes |
| Conditional workflows, failure handling, templates | ❌ | BI | L | Small declarative step model (run / if exit / collect), not a general language |
| Scheduled jobs | ❌ | BI | M | Only while the app runs (a launchd helper later) [?] |
| Example workflows (health check, disk, services, SMSC, connectivity, log collection) | ❌ | BI | S each | Ship as templates |
| Target list and approval for dangerous steps | ❌ | CORE | S | Shared with AI safety |
| Existing related: MultiExec keystroke broadcast | ✅ | — | — | Typing fan-out stays separate from captured multi-server execution |

## 7. Support Reporting (BI)

| Feature | Status | Class | Cx | Notes |
|---|---|---|---|---|
| Incident / investigation / session / log summaries, customer updates, timelines | ❌ | BI | M | AI with F1 activity and transcripts |
| Notes linked to customers and tickets | ❌ | BI | S | |
| Export to Markdown / PDF / text, report templates | ❌ | BI | S | PDF via WebKit print |
| ~~Jira integration~~ | descoped | — | — | Reports copy as Jira-ready Markdown instead. Ticket keys can still be typed as plain references on activities and customers |

## 8. External Connectors: **descoped** (decision 2026-11-26)

**Decision:** no SaaS connectors. That drops Jira, Confluence, Slack, Teams, GitHub/GitLab/Bitbucket, Grafana/Prometheus/Zabbix/Datadog/New Relic/Checkmk/PagerDuty, VMware/Proxmox, Elasticsearch/OpenSearch/Graylog and the secret-manager APIs. This removes F5 (the connector framework) from the plan. Reports (§7) export to Markdown/PDF/text and the clipboard instead of posting anywhere.

**Kept:**

| Connector | Status | Class | Cx | Notes |
|---|---|---|---|---|
| **AWS (via the `aws` CLI)** | ❌ | OPT | M | Use your existing `aws` profiles and credential chain, with no keys stored in TermDeck. Features: list EC2 instances per profile and region, import them as sessions under a customer (host, key name, tags → session tags), and SSM Session Manager connect (`aws ssm start-session`) for instances without public SSH. Read-only, apart from starting SSM sessions |

Docker and Kubernetes stay as **OPT modules over SSH**, not connectors, because they run `docker`/`kubectl` on the server.

## 9. Network Diagnostics Toolbox (BI)

| Feature | Status | Cx | Notes |
|---|---|---|---|
| Ping, traceroute, DNS, reverse DNS | ❌ | S | Local tools, with "run from server X" via F3 too |
| TCP port test, UDP test | ❌ | S / M | Network.framework. UDP results are inherently ambiguous |
| Interfaces, routes, listening ports | ❌ | S | Local and remote (`ip`, `ss`) |
| TLS certificate check | ❌ | S | Also feeds certificate-expiry alerts (§10) |
| HTTP / API tester | ❌ | M | |
| Packet capture | ❌ [!] | L | Local capture needs root/BPF permissions. A remote `tcpdump` over SSH into a downloadable pcap is feasible |
| Network scanning | ❌ | M | Limit to user-specified ranges, with a clear warning |
| IP info / whois | ❌ | S | `whois` CLI. Geo lookups need an external service (opt-in) |

## 10. Notification Center (CORE F6)

| Feature | Status | Cx | Notes |
|---|---|---|---|
| macOS native notifications and history | ❌ | S | UserNotifications plus history in F1 |
| Disconnect / failed connection | [~] | S | Events exist in tabs. Just route them |
| Threshold, service, certificate-expiry alerts | ❌ | S | Fed by §4 and §9 |
| Automation long-running / failure, transfer complete | ❌ | S | Fed by §6 and SFTP |
| Integration failures, custom rules | ❌ | S / M | |

## 11. Productivity

| Feature | Status | Class | Cx | Notes |
|---|---|---|---|---|
| Persistent / customer workspaces, restore, templates, layouts | ❌ | CORE | M | Serialize windows, tabs (session IDs), splits and panels |
| Customer docs, server and connection notes, reference library, procedures, snippets | [~] | BI | M | Session notes exist |
| Command palette (⌘K), Spotlight-style search | [~] | CORE | M | The quick-connect search exists. Extend it to commands, customers and actions via the nav registry |
| Quick connect, recents | ✅ | — | — | |
| Favorite servers and commands | ❌ | CORE | S | |
| Keyboard shortcuts | ✅ | — | — | Extensive already |
| Multi-server ops: run, compare output, health checks, collect logs, consolidated reports | ❌ | BI | M | F3. Same engine as §6 |

## 12. Security and Compliance

| Feature | Status | Cx | Notes |
|---|---|---|---|
| macOS Keychain vault | ✅ | — | |
| Encrypted vault beyond the Keychain | [~] | — | The Keychain is encrypted at rest. A separate vault file isn't recommended |
| Host key verification | ✅ | — | OpenSSH known_hosts with the TermDeck prompt. RDP certificates via FreeRDP known-hosts |
| Credential access controls | ✅ | — | Broker: ancestry, token and account scoping. Self-tests and an attack test pass |
| Touch ID | ✅ | — | Optional gate with grace period |
| Secret redaction | ❌ | S | Shared with AI |
| Session recording controls, retention policies | [~] | S | Logging is per tab or session. Add retention and auto-purge |
| Activity log protection, audit export | ❌ | M | Append-only table plus hash chain for tamper evidence. Export with F1 |
| Secure configuration backups | ❌ | S | Export library (no secrets) plus an optional encrypted Keychain export [?] |
| Enterprise policies, RBAC for shared environments | ❌ | XL | Needs team sync and a server component. Out of scope until P3 |
| Stable code-signing identity | ❌ | S | Local self-signed now, Developer ID for distribution |

## 13. Classification summary

- **CORE:**
  - F1 event store and EventBus
  - F2 customer model
  - F3 remote exec
  - F4 AI providers and safety gate
  - F6 notifications
  - Workspaces, command palette and favorites
  - Vault, redaction and retention
- **BI:**
  - Copilot, Activity Center, Customers, Monitoring, Log Explorer, Command Library and Automation, Reporting, Network Toolbox
  - The existing Terminal/SSH, Files, RDP, Tunnels and VPN features
- **OPT:** Docker, Kubernetes, Database studio, X11, the monitoring agent.
- **CON:** AWS via the `aws` CLI only. Other SaaS connectors were descoped on 2026-11-26.
- **3P:** custom monitoring, telecom tools, new protocols, customer workflows, custom AI agents. These come only after the out-of-process plugin SDK.

## 14. Do not duplicate

| Existing piece | Reuse it for |
|---|---|
| `ServerStats` | Monitoring §4 |
| Highlighter rules | Severity in the Log Explorer |
| MultiExec | Interactive fan-out only. Automation uses F3 |
| Raw terminal logging | Transcripts in §2 |
| `TunnelManager` / `VPNMonitor` | Notifications, customer VPN |
| SFTPRunner | File activity, log pulls |

## 15. Risks and investigations

| Topic | Status | Notes |
|---|---|---|
| Command capture | [?] | Accurate per-command exit codes require shell integration on each server. It can't be promised as an audit |
| Windows Event Logs | [?] | Need WinRM or an OpenSSH server on Windows hosts |
| Background monitoring | [?] | Blocked when a customer VPN is down. Must be VPN-aware and avoid account lockouts from repeated failed logins |
| AI and customer data | [?] | Customer data policy: allow a per-customer setting of "local model only" |
| Scheduled jobs | [?] | Run only while TermDeck is open, unless a launchd helper is added |
| Packet capture | [!] | Local capture needs privileges |

## 16. Recommended architecture and implementation sequence

**Approach:**
- Keep one app with shared Core services.
- Add F1–F3 as **Core services first**, inside the current target behind protocols, so nothing breaks.
- Split SwiftPM targets (Core / Shell / modules) once there are two or more modules using the services. Moving files is cheap when the boundaries already exist.

| Step | Deliverable | Why this order | Size |
|---|---|---|---|
| 1 | **F1 Event store + Activity Center v1** (connections, failures, durations, transfers, tunnels, admin changes, notes, search, export) | Your **P0**: connection activity and history. Every later module (AI context, reports, customers) reads from it | M |
| 2 | **Session restoration / workspaces** | **P0**. Small, high daily value | M |
| 3 | **F2 Customers module** (migrate folders → customers, environments, tags, notes, VPN, health, recent activity) | **P0**, the heart of the product. Uses step 1 | L |
| 4 | **F3 Remote exec + Command Library + multi-server run** | **P1**. Also the safe execution path the AI needs | M |
| 5 | **F4 AI Copilot v1** (providers: Claude, OpenAI-compatible, Ollama, Gemini; terminal assistant; log analyzer; approval-gated execution via F3; redaction; history) | **P2** in your list, but it can move forward because steps 1, 3 and 4 already give it customer context and safe execution | L |
| 6 | **Log Explorer** (+ AI analysis) | **P1** | M |
| 7 | **Monitoring dashboard + F6 Notifications** | **P1/P2** | M |
| 8 | **Network Toolbox** | **P1**. Independent, so it can run in parallel with any step | M |
| 9 | **Support reporting** (incident and investigation reports, customer updates, export to Markdown/PDF/clipboard) | **P2** | M |
| 10 | **AWS via the `aws` CLI** (EC2 inventory import, SSM connect) | Optional | M |
| 11 | Automation workflows / scheduling, Docker, Kubernetes, plugin SDK | **P2–P3** | — |

**Parallelism:** step 8, and later the Docker/Kubernetes work, touch no shared files, so they can run in parallel sessions while steps 1–5 proceed in order.

**Definition of done for every step:**
- Real data and no placeholders.
- A self-test where it can be automated, as with the existing `--askpass-selftest` and `--highlight-selftest`.
- Verified against a real host where it can't.
- Visible UI states for errors.
