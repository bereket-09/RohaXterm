import Foundation
import SwiftUI

// MARK: - Data

struct KubeContainerState: Hashable {
    var ready: Bool
    var restarts: Int
    var reason: String
    var image: String
}

struct KubePod: Identifiable, Hashable {
    var ns: String
    var name: String
    var phase: String
    var created: Date?
    var node: String
    var owner: String
    var containers: [KubeContainerState]
    var id: String { ns + "/" + name }

    static let badReasons: Set<String> = ["CrashLoopBackOff", "ImagePullBackOff", "ErrImagePull", "Error", "OOMKilled",
                                          "CreateContainerConfigError", "CreateContainerError", "InvalidImageName",
                                          "RunContainerError", "ContainerCannotRun", "DeadlineExceeded", "Evicted"]
    var restarts: Int { containers.reduce(0) { $0 + $1.restarts } }
    var readyText: String { "\(containers.filter(\.ready).count)/\(containers.count)" }
    var reason: String { containers.lazy.map(\.reason).first { !$0.isEmpty } ?? "" }
    var isCompleted: Bool { phase == "Succeeded" }
    var isRunning: Bool { phase == "Running" }
    var isProblem: Bool {
        if isCompleted { return false }
        if phase == "Failed" || phase == "Unknown" || KubePod.badReasons.contains(reason) { return true }
        if phase == "Pending", let c = created, Date().timeIntervalSince(c) > 300 { return true }
        return false
    }
    /// Running but not every container ready, or restarting a lot.
    var isWarning: Bool { !isProblem && ((isRunning && containers.contains { !$0.ready }) || restarts >= 5) }
    var status: String { reason.isEmpty || (isRunning && reason == "Completed") ? phase : reason }
    var images: [String] { Array(Set(containers.map(\.image))).sorted() }
}

struct KubeWorkload: Identifiable, Hashable {
    var kind: String, ns: String, name: String, desired: Int, ready: Int, images: [String]
    var id: String { "\(kind)/\(ns)/\(name)" }
    var isProblem: Bool { ready < desired }
}

struct KubeCronJob: Identifiable, Hashable {
    var ns: String, name: String, schedule: String, suspended: Bool
    var lastSchedule: Date?, lastSuccess: Date?, active: Int
    var id: String { ns + "/" + name }
    /// The most recent run didn't succeed (and none is running now).
    var lastRunFailed: Bool {
        guard active == 0, let s = lastSchedule else { return false }
        guard let ok = lastSuccess else { return true }
        return ok.addingTimeInterval(60) < s
    }
}

struct KubeNode: Hashable { var name: String, ready: Bool, version: String, type: String }
struct KubeEvent: Hashable, Identifiable { var ns: String, object: String, reason: String, time: Date?, message: String
    var id: String { "\(ns)|\(object)|\(reason)|\(message.prefix(60))" } }

struct CronEntry: Identifiable, Hashable {
    var user: String
    var source: String       // "crontab", "/etc/crontab", "/etc/cron.d/x", "cron.daily"
    var schedule: String
    var command: String
    var lastRun: String?
    var id: String { "\(user)|\(source)|\(schedule)|\(command)" }
    var tag: String? { CronText.tag(command) }
}

struct SystemTimer: Identifiable, Hashable {
    var unit: String, activates: String, next: String, passed: String
    var failed = false
    var id: String { unit }
    var isSystem: Bool { CronText.systemTimers.contains { unit.hasPrefix($0) } }
}

struct ServerFacts: Hashable {
    var hostname = "", os = "", uptime = ""
    /// EC2 instance metadata (instance-id, instance-type, placement/availability-zone, local-ipv4, ami-id).
    var imds: [String: String] = [:]
    /// `aws sts get-caller-identity` on the server itself ("account arn userid").
    var awsIdentity: String?
    var isEC2: Bool { !(imds["instance-id"] ?? "").isEmpty }
}

// MARK: - Model

/// Kubernetes, AWS host facts and scheduled jobs for one tab, read with one combined
/// script per refresh. Only what a visible panel needs is fetched, polling stops when no
/// panel is on screen, and scheduled jobs are read once (then on demand).
@MainActor
final class CloudModel: ObservableObject {
    enum KubeState: Equatable { case unknown, none, error(String), ok }

    @Published var host = ServerFacts()
    @Published var kube: KubeState = .unknown
    @Published var context = ""
    @Published var pods: [KubePod] = []
    @Published var workloads: [KubeWorkload] = []
    @Published var cronJobs: [KubeCronJob] = []
    @Published var nodes: [KubeNode] = []
    @Published var events: [KubeEvent] = []
    @Published var crons: [CronEntry] = []
    @Published var timers: [SystemTimer] = []
    @Published var cronsLoaded: Date?
    @Published var cronNote: String?
    @Published var lastUpdate: Date?
    @Published var error: String?
    @Published var loading = false
    /// SSM tabs: who the local profile is (`aws sts get-caller-identity`).
    @Published var localIdentity: String?

    let session: Session
    var shouldPoll: () -> Bool = { true }
    var isSSM: Bool { session.kind == .ssm }

    private var kubeViewers = 0, cronViewers = 0, otherViewers = 0
    private var task: Task<Void, Never>?
    private var cronRefreshWanted = false

    init(session: Session) { self.session = session }

    enum Viewer { case kube, cron, other }

    func appear(_ v: Viewer) {
        switch v { case .kube: kubeViewers += 1; case .cron: cronViewers += 1; case .other: otherViewers += 1 }
        restart()
    }

    func disappear(_ v: Viewer) {
        switch v { case .kube: kubeViewers -= 1; case .cron: cronViewers -= 1; case .other: otherViewers -= 1 }
        kubeViewers = max(0, kubeViewers); cronViewers = max(0, cronViewers); otherViewers = max(0, otherViewers)
        if kubeViewers + cronViewers + otherViewers == 0 { task?.cancel(); task = nil }
    }

    /// Tab closed: stop polling.
    func disappearAll() { kubeViewers = 0; cronViewers = 0; otherViewers = 0; task?.cancel(); task = nil }

    private func restart() {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.shouldPoll() { await self.refresh() }
                guard self.kubeViewers > 0 else { return }   // only pods change fast enough to poll
                try? await Task.sleep(nanoseconds: (self.isSSM ? 30 : 10) * 1_000_000_000)
            }
        }
    }

    /// One quick probe after login: is kubectl there, is this an EC2 instance.
    func detectOnce() {
        guard kube == .unknown, lastUpdate == nil else { return }
        Task { await refresh(force: false) }
    }

    func reloadCron() { cronRefreshWanted = true; Task { await refresh() } }

    func refresh(force: Bool = true) async {
        for _ in 0..<300 where loading { try? await Task.sleep(nanoseconds: 200_000_000) }
        guard !loading else { return }
        let wantKube = kubeViewers > 0
        let wantCron = cronViewers > 0 && (cronsLoaded == nil || cronRefreshWanted || Date().timeIntervalSince(cronsLoaded!) > 600)
        cronRefreshWanted = false
        loading = true
        defer { loading = false; LiveStatus.shared.refresh() }
        if isSSM, localIdentity == nil { Task { await loadLocalIdentity() } }
        let script = Self.script(kube: wantKube, cron: wantCron)
        let result: Result<String, SSMExec.Failure>
        if isSSM {
            result = await SSMExec.run(session, script: script)
        } else if let r = await RemoteExec.run(session, script: script, timeout: 30) {
            result = r.status == 255 && r.out.isEmpty ? .failure(.init(message: "Waiting for the SSH connection…")) : .success(r.out)
        } else {
            result = .failure(.init(message: "Waiting for the SSH connection…"))
        }
        switch result {
        case .failure(let f): error = f.message
        case .success(let out) where !Self.isComplete(out):
            // A read that failed or was cut off must not look like "no kubectl" or "no cron jobs":
            // keep what was shown before and say the read failed.
            error = "Could not read the server (the check did not finish). Showing the last good result."
        case .success(let out):
            error = nil
            apply(Self.parse(out), kube: wantKube, cron: wantCron)
            lastUpdate = Date()
        }
    }

    private func apply(_ p: Parsed, kube wantKube: Bool, cron wantCron: Bool) {
        if session.kind == .ssm, !p.host.os.isEmpty, host.os != p.host.os {
            let s = session, name = p.host.os
            Task { @MainActor in OSDetect.remember(s, prettyName: name) }
        }
        host = p.host
        if !p.hasKubectl { kube = .none }
        else if let e = p.kubeError, p.pods.isEmpty { kube = .error(e); context = p.context }
        else {
            context = p.context
            if wantKube {
                pods = p.pods; workloads = p.workloads; cronJobs = p.cronJobs; nodes = p.nodes; events = p.events
                kube = .ok
            } else if kube == .unknown || kube == .none { kube = .ok }
        }
        if wantCron { crons = p.crons; timers = p.timers; cronNote = p.cronNote; cronsLoaded = Date() }
    }

    private func loadLocalIdentity() async {
        guard let aws = SSMCommand.aws else { return }
        var args = ["sts", "get-caller-identity", "--output", "text", "--query", "[Account,Arn]"]
        if !session.ssm.profile.isEmpty { args += ["--profile", session.ssm.profile] }
        if !session.ssm.region.isEmpty { args += ["--region", session.ssm.region] }
        let out = await LocalRun.run(aws, args, env: SSMCommand.environment(), timeout: 15) ?? ""
        localIdentity = out.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\t", with: "  ")
    }

    // MARK: Derived

    var problemPods: Int { pods.filter(\.isProblem).count }
    var runningPods: Int { pods.filter(\.isRunning).count }
    var failedCronJobs: Int { cronJobs.filter(\.lastRunFailed).count }
    var eksCluster: String? {
        guard context.hasPrefix("arn:aws:eks:") else { return nil }
        return context.components(separatedBy: "cluster/").last
    }

    func podsByNamespace(showCompleted: Bool, filter: String) -> [(ns: String, pods: [KubePod])] {
        let q = filter.lowercased()
        let visible = pods.filter { p in
            (showCompleted || !p.isCompleted)
                && (q.isEmpty || p.name.lowercased().contains(q) || p.ns.lowercased().contains(q) || p.images.joined().lowercased().contains(q))
        }
        let g = Dictionary(grouping: visible, by: \.ns)
        return g.keys.sorted { a, b in
            let sa = CloudModel.isSystemNamespace(a), sb = CloudModel.isSystemNamespace(b)
            if sa != sb { return !sa }
            return a < b
        }.map { k in
            (k, g[k]!.sorted { ($0.isProblem ? 0 : $0.isWarning ? 1 : 2, $0.name) < ($1.isProblem ? 0 : $1.isWarning ? 1 : 2, $1.name) })
        }
    }

    static let systemNamespaces = ["kube-", "amazon-", "aws-", "cert-manager", "external-", "monitoring", "argocd", "ingress-",
                                   "reloader", "kubernetes-dashboard", "prometheus", "kube-state-metrics", "default", "calico",
                                   "tigera", "istio", "linkerd", "flux", "gatekeeper", "karpenter", "velero", "local-path", "longhorn",
                                   "metallb", "keda", "logging", "loki", "grafana", "observability"]
    static func isSystemNamespace(_ ns: String) -> Bool { systemNamespaces.contains { ns == $0 || ($0.hasSuffix("-") && ns.hasPrefix($0)) || ns.hasPrefix($0) } }

    // MARK: Commands typed into the terminal (read-only)

    func logsCommand(_ p: KubePod, follow: Bool = true, previous: Bool = false) -> String {
        "kubectl -n \(SSHCommand.shellQuote(p.ns)) logs \(follow ? "-f " : "")\(previous ? "--previous " : "")--tail=200 --all-containers \(SSHCommand.shellQuote(p.name))"
    }
    func describeCommand(_ p: KubePod) -> String { "kubectl -n \(SSHCommand.shellQuote(p.ns)) describe pod \(SSHCommand.shellQuote(p.name))" }
    func execCommand(_ p: KubePod) -> String {
        "kubectl -n \(SSHCommand.shellQuote(p.ns)) exec -it \(SSHCommand.shellQuote(p.name)) -- sh -c 'command -v bash >/dev/null && exec bash || exec sh'"
    }
    func cronJobHistoryCommand(_ c: KubeCronJob) -> String {
        "kubectl -n \(SSHCommand.shellQuote(c.ns)) get jobs --sort-by=.metadata.creationTimestamp | grep \(SSHCommand.shellQuote(c.name)) | tail -5"
    }

    // MARK: Script

    nonisolated static func script(kube: Bool, cron: Bool) -> String {
        var s = #"""
        echo @@host; hostname 2>/dev/null; (. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME"); uptime 2>/dev/null | sed 's/^ *//'
        if command -v curl >/dev/null 2>&1; then
          T=$(curl -s -m 1 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token 2>/dev/null)
          if [ -n "$T" ]; then echo @@imds
            for k in instance-id instance-type placement/availability-zone local-ipv4 ami-id; do
              printf '%s\t%s\n' "$k" "$(curl -s -m 1 -H "X-aws-ec2-metadata-token: $T" http://169.254.169.254/latest/meta-data/$k 2>/dev/null)"; done
          fi
        fi
        if command -v aws >/dev/null 2>&1; then echo @@awsid; aws sts get-caller-identity --output text --cli-connect-timeout 3 --cli-read-timeout 5 2>/dev/null | head -1; fi
        if command -v kubectl >/dev/null 2>&1; then
          K="kubectl --request-timeout=12s"
          echo @@kctx; $K config current-context 2>&1 | head -1
        """#
        if kube {
            s += "\n" + #"""
          P='{range .items[*]}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{.status.phase}{"\t"}{.metadata.creationTimestamp}{"\t"}{.spec.nodeName}{"\t"}{.metadata.ownerReferences[0].kind}{"\t"}{range .status.containerStatuses[*]}{.ready}|{.restartCount}|{.state.waiting.reason}{.state.terminated.reason}|{.image};{end}{"\n"}{end}'
          echo @@pods; $K get pods -A -o jsonpath="$P" 2>&1 || $K get pods -o jsonpath="$P" 2>&1
          echo @@work; $K get deploy,sts,ds -A -o jsonpath='{range .items[*]}{.kind}{"\t"}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{.spec.replicas}{.status.desiredNumberScheduled}{"\t"}{.status.readyReplicas}{.status.numberReady}{"\t"}{range .spec.template.spec.containers[*]}{.image} {end}{"\n"}{end}' 2>/dev/null
          echo @@cronjobs; $K get cronjobs -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{.spec.schedule}{"\t"}{.spec.suspend}{"\t"}{.status.lastScheduleTime}{"\t"}{.status.lastSuccessfulTime}{"\t"}{.status.active[*].name}{"\n"}{end}' 2>/dev/null
          echo @@nodes; $K get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.conditions[?(@.type=="Ready")].status}{"\t"}{.status.nodeInfo.kubeletVersion}{"\t"}{.metadata.labels.node\.kubernetes\.io/instance-type}{"\n"}{end}' 2>/dev/null
          echo @@events; $K get events -A --field-selector type=Warning -o jsonpath='{range .items[*]}{.metadata.namespace}{"\t"}{.involvedObject.kind}/{.involvedObject.name}{"\t"}{.reason}{"\t"}{.lastTimestamp}{"\t"}{.message}{"\n"}{end}' 2>/dev/null | tr -d '\r' | tail -40
        """#
        }
        s += "\nelse echo @@nokubectl; fi\n"
        if cron {
            s += #"""
        echo @@cron
        crontab -l 2>/dev/null | awk -v u="$(id -un)" '{print "user:" u "\t" $0}'
        for f in /etc/crontab /etc/cron.d/*; do [ -f "$f" ] && [ -r "$f" ] && awk -v s="file:$f" '{print s "\t" $0}' "$f"; done
        if [ "$(id -u)" = 0 ] || sudo -n true 2>/dev/null; then S=""; [ "$(id -u)" = 0 ] || S="sudo -n"
          for f in /var/spool/cron/crontabs/* /var/spool/cron/*; do [ -f "$f" ] && $S awk -v s="user:${f##*/}" '{print s "\t" $0}' "$f" 2>/dev/null; done
        else echo "@@cronnote	Other users' crontabs need root."; fi
        for d in hourly daily weekly monthly; do [ -d /etc/cron.$d ] && ls /etc/cron.$d 2>/dev/null | grep -v '^\.' | awk -v d=$d '{print "run:" d "\t" $0}'; done
        echo @@timers; systemctl list-timers --all --no-legend --no-pager 2>/dev/null | head -80
        echo @@failed; systemctl list-units --failed --no-legend --plain --no-pager 2>/dev/null | awk '{print $1}' | head -40
        echo @@cronlog
        L=$(journalctl -q --no-pager -n 300 -t CRON -t crond -t CROND -o short-iso 2>/dev/null | grep 'CMD (')
        [ -z "$L" ] && L=$(cat /var/log/syslog /var/log/cron /var/log/cron.log 2>/dev/null | grep 'CMD (' | tail -300)
        printf '%s\n' "$L"
        """#
        }
        return s + "\necho @@end\n"
    }

    /// True when the whole script ran: its last line is the end marker.
    nonisolated static func isComplete(_ out: String) -> Bool {
        out.split(separator: "\n").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "@@end" } ?? false
    }

    // MARK: Parse

    struct Parsed {
        var host = ServerFacts()
        var hasKubectl = false
        var context = ""
        var kubeError: String?
        var pods: [KubePod] = [], workloads: [KubeWorkload] = [], cronJobs: [KubeCronJob] = []
        var nodes: [KubeNode] = [], events: [KubeEvent] = []
        var crons: [CronEntry] = [], timers: [SystemTimer] = []
        var cronNote: String?
    }

    nonisolated static func parse(_ out: String) -> Parsed {
        var p = Parsed()
        var section = "", hostLines: [String] = [], failed = Set<String>(), cronLog: [String] = []
        var seenCron = Set<String>()
        for raw in out.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.hasPrefix("@@cronnote\t") { p.cronNote = String(line.dropFirst(11)); continue }
            if line.hasPrefix("@@") { section = line; if line == "@@kctx" { p.hasKubectl = true }; continue }
            let f = line.components(separatedBy: "\t")
            switch section {
            case "@@host": hostLines.append(line)
            case "@@imds": if f.count == 2 { p.host.imds[f[0]] = f[1] }
            case "@@awsid": if !line.isEmpty { p.host.awsIdentity = f.prefix(2).joined(separator: "  ") }
            case "@@kctx":
                if line.contains("error") || line.contains("Error") { p.kubeError = line } else { p.context = line }
            case "@@pods":
                if f.count >= 7 {
                    let cs = f[6].split(separator: ";").compactMap { c -> KubeContainerState? in
                        let x = c.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                        guard x.count >= 4 else { return nil }
                        return KubeContainerState(ready: x[0] == "true", restarts: Int(x[1]) ?? 0, reason: x[2], image: x[3])
                    }
                    p.pods.append(KubePod(ns: f[0], name: f[1], phase: f[2], created: iso(f[3]), node: f[4], owner: f[5], containers: cs))
                } else if line.hasPrefix("Error from server") || line.hasPrefix("error:") || line.contains("Unable to connect") {
                    p.kubeError = line
                }
            case "@@work":
                if f.count >= 6 {
                    p.workloads.append(KubeWorkload(kind: f[0], ns: f[1], name: f[2], desired: Int(f[3]) ?? 0, ready: Int(f[4]) ?? 0,
                                                    images: f[5].split(separator: " ").map(String.init)))
                }
            case "@@cronjobs":
                if f.count >= 7 {
                    p.cronJobs.append(KubeCronJob(ns: f[0], name: f[1], schedule: f[2], suspended: f[3] == "true",
                                                  lastSchedule: iso(f[4]), lastSuccess: iso(f[5]),
                                                  active: f[6].split(separator: " ").count))
                }
            case "@@nodes":
                if f.count >= 4 { p.nodes.append(KubeNode(name: f[0], ready: f[1] == "True", version: f[2], type: f[3])) }
            case "@@events":
                if f.count >= 5 {
                    p.events.append(KubeEvent(ns: f[0], object: f[1], reason: f[2], time: iso(f[3]),
                                              message: f[4...].joined(separator: " ")))
                }
            case "@@cron":
                if let e = cronEntry(line), seenCron.insert(e.id).inserted { p.crons.append(e) }
            case "@@timers":
                if let t = timer(line) { p.timers.append(t) }
            case "@@failed": failed.insert(line.trimmingCharacters(in: .whitespaces))
            case "@@cronlog": cronLog.append(line)
            default: break
            }
        }
        if hostLines.count > 0 { p.host.hostname = hostLines[0] }
        if hostLines.count > 1 { p.host.os = hostLines[1] }
        if hostLines.count > 2 { p.host.uptime = hostLines[2] }
        for i in p.timers.indices where failed.contains(p.timers[i].activates) || failed.contains(p.timers[i].unit) { p.timers[i].failed = true }
        // Last run of each cron command, from the cron log ("… CMD (command)").
        var last: [(cmd: String, time: String)] = []
        for l in cronLog {
            guard let r = l.range(of: "CMD (") else { continue }
            var cmd = String(l[r.upperBound...]); if cmd.hasSuffix(")") { cmd.removeLast() }
            let toks = l.split(separator: " ", omittingEmptySubsequences: true)
            let time = toks.first.map { $0.contains("T") ? String($0.prefix(19)).replacingOccurrences(of: "T", with: " ") : toks.prefix(3).joined(separator: " ") } ?? ""
            last.append((cmd.trimmingCharacters(in: .whitespaces), time))
        }
        for i in p.crons.indices {
            let c = p.crons[i].command
            if let hit = last.last(where: { $0.cmd == c || (c.count > 24 && $0.cmd.hasPrefix(String(c.prefix(40)))) }) { p.crons[i].lastRun = hit.time }
        }
        return p
    }

    nonisolated static func cronEntry(_ line: String) -> CronEntry? {
        guard let tab = line.firstIndex(of: "\t") else { return nil }
        let src = String(line[..<tab]), body = line[line.index(after: tab)...].trimmingCharacters(in: .whitespaces)
        if src.hasPrefix("run:") {
            let period = String(src.dropFirst(4))
            return CronEntry(user: "root", source: "cron.\(period)", schedule: "@\(period)", command: "/etc/cron.\(period)/\(body)")
        }
        guard !body.isEmpty, !body.hasPrefix("#"),
              body.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\s*="#, options: .regularExpression) == nil else { return nil }
        let hasUser = src.hasPrefix("file:")
        var toks = body.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        let schedLen = toks.first?.hasPrefix("@") == true ? 1 : 5
        guard toks.count > schedLen + (hasUser ? 1 : 0) else { return nil }
        let schedule = toks.prefix(schedLen).joined(separator: " ")
        toks.removeFirst(schedLen)
        let user = hasUser ? toks.removeFirst() : String(src.dropFirst(5))
        // "run-parts /etc/cron.daily" lines in /etc/crontab are shown per script instead.
        let cmd = toks.joined(separator: " ")
        if cmd.contains("run-parts") && cmd.contains("/etc/cron.") { return nil }
        return CronEntry(user: user, source: hasUser ? String(src.dropFirst(5)) : "crontab", schedule: schedule, command: cmd)
    }

    nonisolated static func timer(_ line: String) -> SystemTimer? {
        let toks = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard toks.count >= 2, toks[toks.count - 2].hasSuffix(".timer") else { return nil }
        func span(_ word: String) -> String {
            guard let r = line.range(of: #"(\d\d:\d\d:\d\d \S+ |n/a )([^:]+?) "# + word + #"\b"#, options: .regularExpression) else { return "" }
            let m = String(line[r])
            return m.replacingOccurrences(of: #"^(\d\d:\d\d:\d\d \S+ |n/a )"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: " " + word, with: "")
        }
        return SystemTimer(unit: toks[toks.count - 2], activates: toks[toks.count - 1], next: span("left"), passed: span("ago"))
    }

    nonisolated static func iso(_ s: String) -> Date? {
        s.isEmpty ? nil : ISO8601DateFormatter().date(from: s)
    }
}

// MARK: - Cron wording

enum CronText {
    static let systemTimers = ["apt-daily", "fstrim", "logrotate", "man-db", "motd-news", "systemd-tmpfiles", "e2scrub", "dpkg-db",
                               "ua-timer", "update-notifier", "sysstat", "snapd", "phpsessionclean", "fwupd", "plocate", "mlocate",
                               "unattended", "dnf-makecache", "raid-check", "mdcheck", "mdmonitor", "systemd-", "certbot", "xfs_scrub",
                               "atop", "pamac", "apport", "esm-cache", "launchpadlib", "refresh-policy-routes", "inspector", "amazon-", "update-motd", "chrony", "acpid", "rotate-", "pmlogger", "pmie"]

    static func describe(_ s: String) -> String {
        switch s {
        case "@reboot": return "at boot"
        case "@hourly": return "hourly"
        case "@daily", "@midnight": return "daily"
        case "@weekly": return "weekly"
        case "@monthly": return "monthly"
        case "@yearly", "@annually": return "yearly"
        default: break
        }
        let f = s.split(separator: " ").map(String.init)
        guard f.count == 5 else { return s }
        let (m, h, dom, mon, dow) = (f[0], f[1], f[2], f[3], f[4])
        let num = { (x: String) in Int(x) != nil }
        func time() -> String { num(h) && num(m) ? String(format: "%02d:%02d", Int(h)!, Int(m)!) : "\(h):\(m.count == 1 ? "0" + m : m)" }
        let restAny = dom == "*" && mon == "*" && dow == "*"
        if m == "*" && h == "*" && restAny { return "every minute" }
        if m.hasPrefix("*/") && h == "*" && restAny { return "every \(m.dropFirst(2)) min" }
        if num(m) && h == "*" && restAny { return "hourly at :\(m.count == 1 ? "0" + m : m)" }
        if num(m) && h.hasPrefix("*/") && restAny { return "every \(h.dropFirst(2)) h at :\(m.count == 1 ? "0" + m : m)" }
        if (num(m) || m.contains(",")) && !h.contains("*") && restAny { return "daily \(time())" }
        if num(m) && num(h) && dom == "*" && mon == "*" { return "\(days(dow)) \(time())" }
        if num(m) && num(h) && num(dom) && mon == "*" && dow == "*" { return "monthly on the \(dom)\(suffix(Int(dom)!)) \(time())" }
        return s
    }

    private static func days(_ dow: String) -> String {
        let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        if dow == "1-5" { return "weekdays" }
        if dow == "0,6" || dow == "6,0" { return "weekends" }
        return dow.split(separator: ",").map { p in
            if let i = Int(p), i < names.count { return names[i] }
            let r = p.split(separator: "-").compactMap { Int($0) }
            if r.count == 2, r[1] < names.count { return "\(names[r[0]])–\(names[r[1]])" }
            return String(p)
        }.joined(separator: ", ")
    }

    private static func suffix(_ d: Int) -> String { (11...13).contains(d % 100) ? "th" : ["th", "st", "nd", "rd"][min(d % 10, 4) < 4 ? d % 10 : 0] }

    static func tag(_ cmd: String) -> String? {
        let c = cmd.lowercased()
        let rules: [(String, [String])] = [
            ("metrics", ["pushgateway", "node_exporter", "textfile", "prometheus", "metric", "influx", "telegraf", "graphite", "statsd",
                         "zabbix", "cloudwatch", "datadog", "collectd", "snmp", "stats"]),
            ("backup", ["backup", "pg_dump", "mysqldump", "pg_basebackup", "dump", "rsync", "snapshot", "s3 cp", "s3 sync", "tar "]),
            ("cleanup", ["logrotate", "cleanup", "clean", "purge", "-delete", "-mtime", "rotate", "prune", "truncate", "rm -"]),
            ("health", ["health", "check", "monitor", "watchdog", "restart", "alive", "ping"]),
            ("cert", ["certbot", "acme", "renew"]),
        ]
        return rules.first { $0.1.contains { c.contains($0) } }?.0
    }

    /// Hides secrets that commonly appear in crontab lines before they are shown.
    static func redact(_ cmd: String) -> String {
        var s = cmd
        let rules: [(String, String)] = [
            (#"(?i)\b([A-Z_]*(PASSWORD|PASSWD|PWD|TOKEN|SECRET|API_?KEY|ACCESS_KEY)[A-Z_]*\s*=\s*)("[^"]*"|'[^']*'|\S+)"#, "$1•••"),
            (#"(?i)(--?(password|passwd|token|secret|api-?key)[= ])("[^"]*"|'[^']*'|\S+)"#, "$1•••"),
            (#"(?i)(authorization:\s*(bearer|basic|token)\s+)[^'"\s]+"#, "$1•••"),
            (#"(://[^:/@\s]+:)[^@\s]+@"#, "$1•••@"),
            (#"(?i)(\s-u\s*[^:\s]+:)\S+"#, "$1•••"),
        ]
        for (p, r) in rules { s = s.replacingOccurrences(of: p, with: r, options: .regularExpression) }
        if s.range(of: #"(?i)\bmysql(dump|admin)?\b"#, options: .regularExpression) != nil {
            s = s.replacingOccurrences(of: #"(\s-p)\S+"#, with: "$1•••", options: .regularExpression)
        }
        return s
    }
}

// MARK: - Shared bits

func shortAge(_ d: Date?) -> String {
    guard let d else { return "–" }
    let s = max(0, Int(Date().timeIntervalSince(d)))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m" }
    if s < 86400 { return "\(s / 3600)h" }
    return "\(s / 86400)d"
}

struct Pill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.system(size: 9, weight: .semibold))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .foregroundStyle(color)
            .background(color.opacity(0.13), in: Capsule())
            .lineLimit(1)
    }
}

func tagColor(_ tag: String) -> Color {
    switch tag {
    case "metrics": .purple
    case "backup": .blue
    case "cleanup": .gray
    case "health": .teal
    case "cert": .orange
    default: .secondary
    }
}

// MARK: - Self-test (`TermDeck --cloud-selftest`; set TERMDECK_SSM_PROBE="target region profile" for a live read)

enum CloudSelfTest {
    @MainActor static func run() async -> Int32 {
        var ok = true
        func check(_ name: String, _ c: Bool) { print((c ? "PASS " : "FAIL ") + name); ok = ok && c }

        // Cron wording
        check("every 5 min", CronText.describe("*/5 * * * *") == "every 5 min")
        check("hourly", CronText.describe("15 * * * *") == "hourly at :15")
        check("daily", CronText.describe("30 2 * * *") == "daily 02:30")
        check("weekdays", CronText.describe("0 9 * * 1-5") == "weekdays 09:00")
        check("monthly", CronText.describe("0 3 1 * *") == "monthly on the 1st 03:00")
        check("@reboot", CronText.describe("@reboot") == "at boot")
        check("odd schedule kept raw", CronText.describe("0 0 1 1,7 *") == "0 0 1 1,7 *")
        check("metrics tag", CronText.tag("/usr/local/bin/push_metrics.sh > /var/lib/node_exporter/textfile/x.prom") == "metrics")
        check("backup tag", CronText.tag("pg_dump smsc | gzip > /backup/smsc.sql.gz") == "backup")

        // Secret redaction
        let r1 = CronText.redact("mysqldump -uroot -pS3cret db > x.sql")
        check("mysql -p redacted", !r1.contains("S3cret") && r1.contains("-p•••"))
        let r2 = CronText.redact("PGPASSWORD=hunter2 psql -c 'x'; curl -H 'Authorization: Bearer abc.def' https://u:pw@h/x --token=zzz")
        check("env/bearer/url/flag secrets redacted", !r2.contains("hunter2") && !r2.contains("abc.def") && !r2.contains(":pw@") && !r2.contains("zzz"))
        check("mkdir -p untouched", CronText.redact("mkdir -p /tmp/x") == "mkdir -p /tmp/x")

        // Parse a combined answer
        let sample = """
        @@host
        bastion-01
        Ubuntu 24.04.1 LTS
        10:00:01 up 43 days,  2:11,  1 user,  load average: 0.10, 0.08, 0.05
        @@imds
        instance-id\ti-0abc
        instance-type\tt3.small
        placement/availability-zone\teu-central-1a
        @@awsid
        123456789012\tarn:aws:iam::123456789012:user/ops\tAIDA
        @@kctx
        arn:aws:eks:eu-central-1:123456789012:cluster/demo-eks
        @@pods
        app\tapi-7dd8-x1\tRunning\t2026-11-26T10:00:00Z\tnode-a\tReplicaSet\ttrue|0||registry/api:1.2;
        app\tworker-1\tRunning\t2026-11-26T10:00:00Z\tnode-a\tReplicaSet\tfalse|7|CrashLoopBackOff|registry/worker:1.2;
        app\tjob-123\tSucceeded\t2026-11-30T09:00:00Z\tnode-b\tJob\tfalse|0|Completed|registry/job:1;
        kube-system\tcoredns-1\tRunning\t2026-10-01T00:00:00Z\tnode-b\tReplicaSet\ttrue|0||coredns:1.11;
        @@work
        Deployment\tapp\tapi-7dd8\t1\t1\tregistry/api:1.2 
        @@cronjobs
        app\tmark-videos\t*/5 * * * *\tfalse\t2026-11-30T09:55:00Z\t2026-11-30T09:00:00Z\t
        @@nodes
        node-a\tTrue\tv1.31.2\tt3.large
        node-b\tFalse\tv1.31.2\tt3.large
        @@events
        app\tPod/worker-1\tBackOff\t2026-11-30T09:59:00Z\tBack-off restarting failed container
        @@cron
        user:ops\t# comment
        user:ops\tMAILTO=""
        user:ops\t*/5 * * * * /opt/scripts/push_metrics.sh >/dev/null 2>&1
        file:/etc/crontab\t17 *\t* * *\troot    cd / && run-parts --report /etc/cron.hourly
        file:/etc/cron.d/backup\t30 2 * * * root /usr/local/bin/backup.sh
        run:daily\tlogrotate
        @@cronnote\tOther users' crontabs need root.
        @@timers
        Mon 2026-11-30 12:00:00 UTC 1h 59min left Mon 2026-11-30 10:00:00 UTC 1min ago metrics-push.timer metrics-push.service
        n/a n/a Mon 2026-11-30 09:00:00 UTC 1h ago fstrim.timer fstrim.service
        @@failed
        metrics-push.service
        @@cronlog
        2026-11-30T09:55:01+0000 bastion-01 CRON[123]: (ops) CMD (/opt/scripts/push_metrics.sh >/dev/null 2>&1)
        @@end
        """
        let p = CloudModel.parse(sample)
        check("host facts", p.host.hostname == "bastion-01" && p.host.os.hasPrefix("Ubuntu") && p.host.isEC2 && p.host.imds["instance-type"] == "t3.small")
        check("server IAM identity", p.host.awsIdentity?.contains("user/ops") == true)
        check("kube context", p.hasKubectl && p.context.hasSuffix("cluster/demo-eks"))
        check("4 pods parsed", p.pods.count == 4)
        check("crashloop is a problem", p.pods.first { $0.name == "worker-1" }?.isProblem == true)
        check("completed job is not a problem", p.pods.first { $0.name == "job-123" }.map { $0.isCompleted && !$0.isProblem } == true)
        check("workload parsed", p.workloads.first?.desired == 1 && p.workloads.first?.ready == 1)
        check("cronjob last run failed", p.cronJobs.first?.lastRunFailed == true)
        check("node readiness", p.nodes.filter(\.ready).count == 1)
        check("warning event", p.events.first?.reason == "BackOff")
        check("cron: comments/env/run-parts skipped", p.crons.count == 3)
        check("cron: user crontab", p.crons.contains { $0.user == "ops" && $0.source == "crontab" && $0.schedule == "*/5 * * * *" })
        check("cron: /etc/cron.d with user", p.crons.contains { $0.user == "root" && $0.source == "/etc/cron.d/backup" })
        check("cron: cron.daily script", p.crons.contains { $0.command == "/etc/cron.daily/logrotate" })
        check("cron: last run from log", p.crons.first { $0.source == "crontab" }?.lastRun == "2026-11-30 09:55:01")
        check("cron note", p.cronNote?.contains("root") == true)
        check("timers parsed", p.timers.count == 2 && p.timers[0].next == "1h 59min" && p.timers[0].passed == "1min")
        check("failed timer flagged", p.timers[0].failed && !p.timers[1].failed)
        check("OS timer recognised", p.timers[1].isSystem && !p.timers[0].isSystem)

        let m = CloudModel(session: Session(name: "t", kind: .ssh, host: "h"))
        m.pods = p.pods
        let groups = m.podsByNamespace(showCompleted: false, filter: "")
        check("app namespace before system, completed hidden", groups.map(\.ns) == ["app", "kube-system"] && groups[0].pods.count == 2)
        check("problem pod sorted first", groups[0].pods.first?.name == "worker-1")
        check("logs command quoted", m.logsCommand(p.pods[0]) == "kubectl -n app logs -f --tail=200 --all-containers api-7dd8-x1")

        // SSM command lines
        let q = SSMCommand.quickSession(#"aws ssm start-session --target i-0abc --region eu-central-1 --profile demo --document-name AWS-StartInteractiveCommand --parameters command="bash -l""#)
        check("quick connect parses SSM command", q?.kind == .ssm && q?.host == "i-0abc" && q?.ssm.region == "eu-central-1" && q?.ssm.profile == "demo" && q?.ssm.shellCommand == "bash -l")
        if let q {
            let a = SSMCommand.terminalArgs(q)
            check("terminal args use interactive command", a.contains("AWS-StartInteractiveCommand") && a.last == #"{"command":["bash -l"]}"#)
            var t = Tunnel(); t.kind = .local; t.listenPort = 25432; t.destHost = "localhost"; t.destPort = 25432
            check("tunnel to instance port", SSMCommand.tunnelArgs(q, t)?.contains("AWS-StartPortForwardingSession") == true)
            t.destHost = "db.internal"
            check("tunnel to remote host", SSMCommand.tunnelArgs(q, t)?.contains("AWS-StartPortForwardingSessionToRemoteHost") == true)
            t.kind = .dynamic
            check("SOCKS refused for SSM", SSMCommand.tunnelArgs(q, t) == nil)
        }
        check("plain ssh text is not SSM", SSMCommand.quickSession("ops@10.0.0.1") == nil)

        // Remote framing round-trip through a local bash, as the SSM target would run it.
        let wrapped = SSMExec.remoteCommand("echo @@host; echo hello; printf 'a\\tb\\n'")
        let local = await LocalRun.run("/bin/bash", ["-c", wrapped.replacingOccurrences(of: "bash -l", with: "bash")
            .replacingOccurrences(of: "base64 -d", with: "base64 -D")], timeout: 20) ?? ""
        let pty = "Starting session with SessionId: x\r\n" + local.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n\r\nCannot perform start session: EOF\r\n"
        check("framed output decodes", SSMExec.decode(pty) == "@@host\nhello\na\tb\n")

        // The remote script must be valid sh.
        for (k, c) in [(true, true), (false, false)] {
            let out = await LocalRun.run("/bin/bash", ["-n"], stdin: Data(CloudModel.script(kube: k, cron: c).utf8), timeout: 10) ?? "x"
            check("script syntax ok (kube \(k), cron \(c))", out.isEmpty)
        }
        let runOut = await LocalRun.run("/bin/bash", ["-s"], stdin: Data(CloudModel.script(kube: false, cron: true).utf8), timeout: 30) ?? ""
        check("script runs locally and ends cleanly", runOut.contains("@@end") && runOut.contains("@@cron"))

        // Optional live read through SSM (read-only).
        if let spec = ProcessInfo.processInfo.environment["TERMDECK_SSM_PROBE"] {
            let f = spec.split(separator: " ").map(String.init)
            var s = Session(name: "probe", kind: .ssm, host: f.first ?? "")
            if f.count > 1 { s.ssm.region = f[1] }
            if f.count > 2 { s.ssm.profile = f[2] }
            let start = Date()
            switch await SSMExec.run(s, script: CloudModel.script(kube: true, cron: true)) {
            case .failure(let e): check("live SSM probe: \(e.message)", false)
            case .success(let out):
                let lp = CloudModel.parse(out)
                print(String(format: "  live: %.1fs, %d pods, %d workloads, %d cronjobs, %d nodes, %d cron, %d timers, host %@",
                             Date().timeIntervalSince(start), lp.pods.count, lp.workloads.count, lp.cronJobs.count, lp.nodes.count,
                             lp.crons.count, lp.timers.count, lp.host.hostname))
                for t in lp.timers.prefix(3) { print("  timer \(t.unit): next \(t.next) · last \(t.passed) · system \(t.isSystem)") }
                for c in lp.cronJobs { print("  cronjob \(c.name) \(CronText.describe(c.schedule)) failed=\(c.lastRunFailed)") }
                print("  problems: \(lp.pods.filter(\.isProblem).map(\.name).prefix(5)) · warnings: \(lp.pods.filter(\.isWarning).count) · completed: \(lp.pods.filter(\.isCompleted).count) · events \(lp.events.count)")
                check("live SSM probe answered", out.contains("@@end") && !lp.host.hostname.isEmpty)
            }
        }

        // ssh typed in a Local shell
        check("parse plain host", ShellLink.parse(["ssh", "gw-01"])?.destination == "gw-01")
        let t1 = ShellLink.parse(["ssh", "-p2222", "-i", "~/.ssh/k", "-o", "ServerAliveInterval=30", "ops@10.0.0.5", "uptime"])
        check("parse options, user and port", t1?.destination == "ops@10.0.0.5" && t1?.user == "ops" && t1?.port == 2222)
        check("parse -l user", ShellLink.parse(["/usr/bin/ssh", "-l", "root", "-A", "db1"])?.user == "root")
        check("ssh -O check is not a login", ShellLink.parse(["ssh", "-O", "check", "h"]) == nil)
        check("ssh -N tunnel is not a login", ShellLink.parse(["ssh", "-N", "-L", "1:h:2", "h"]) == nil)
        check("not ssh", ShellLink.parse(["vim", "x"]) == nil)
        var a1 = Session(name: "SMSC - 192.0.2.10 - gw-01", kind: .ssh, host: "192.0.2.10", port: 22, username: "ops")
        a1.folder = ["Citymesh", "PROD"]
        let other = Session(name: "Other", kind: .ssh, host: "192.0.2.11", port: 22, username: "ops")
        let rootOne = Session(name: "SMSC root", kind: .ssh, host: "192.0.2.10", port: 22, username: "root")
        let lib = [other, rootOne, a1]
        check("match by resolved IP and user", ShellLink.match(.init(alias: "smsc1", hostname: "192.0.2.10", user: "ops", port: 22), in: lib)?.id == a1.id)
        check("match by name when the alias isn't configured", ShellLink.match(.init(alias: "gw-01", hostname: "gw-01", user: "ops", port: 22), in: lib)?.id == a1.id)
        check("no match for an unknown host", ShellLink.match(.init(alias: "x9", hostname: "192.0.2.9", user: "u", port: 22), in: lib) == nil)

        // OS logos
        func os(_ out: String) -> String? { OSLogo.detect(output: out) }
        check("os: debian from os-release", os("@@osrel\nID=debian\nLIKE=\nNAME=Debian GNU/Linux 12\n@@issue\n@@uname\nLinux\n@@end") == "debian")
        check("os: ubuntu", os("@@osrel\nID=ubuntu\nLIKE=debian\nNAME=Ubuntu 22.04.4 LTS\n@@end") == "ubuntu")
        check("os: rocky", os("@@osrel\nID=\"rocky\"\nLIKE=\"rhel centos fedora\"\nNAME=Rocky Linux 9\n@@end") == "rockylinux")
        check("os: amazon linux", os("@@osrel\nID=\"amzn\"\nLIKE=\"centos rhel fedora\"\nNAME=Amazon Linux 2023\n@@end") == "amazon")
        check("os: arch", os("@@osrel\nID=arch\nLIKE=\nNAME=Arch Linux\n@@end") == "archlinux")
        check("os: unknown rhel-like falls back to Red Hat", os("@@osrel\nID=eurolinux\nLIKE=rhel fedora\nNAME=EuroLinux 9\n@@end") == "redhat")
        check("os: old CentOS from redhat-release only", os("@@osrel\n@@issue\nCentOS release 6.10 (Final)\nKernel \\r on an \\m\n@@uname\nLinux\n@@end") == "centos")
        check("os: RHEL 6 from issue", os("@@osrel\n@@issue\nRed Hat Enterprise Linux Server release 6.9 (Santiago)\n@@uname\nLinux\n@@end") == "redhat")
        check("os: sles", os("@@osrel\nID=sles\nNAME=SUSE Linux Enterprise Server 15\n@@end") == "suse")
        check("os: unknown Linux gets Tux", os("@@osrel\n@@issue\n@@uname\nLinux\n@@end") == "linux")
        check("os: nothing known", os("@@osrel\n@@issue\n@@uname\n@@end") == nil)
        check("os: SSM pretty name", OSLogo.fromText("Amazon Linux 2") == "amazon" && OSLogo.fromText("Ubuntu 24.04 LTS") == "ubuntu")
        check("os: every logo draws", OSLogo.all.values.allSatisfy { $0.image() != nil })
        var iconSet = Session(name: "x"); iconSet.osID = "debian"
        check("os: logo shown when no icon chosen", iconSet.osLogo == "debian")
        iconSet.icon = "star"
        check("os: chosen icon wins over logo", iconSet.osLogo == "")
        check("os: detect script parses in sh", { () -> Bool in
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-n", "-c", OSLogo.detectScript]
            try? p.run(); p.waitUntilExit(); return p.terminationStatus == 0 }())
        let me = ShellLink.arguments(of: getpid())
        check("reads a process's arguments", me?.first?.hasSuffix("TermDeck") == true && me?.contains("--cloud-selftest") == true)

        // Shell aliases typed into sessions
        let list = ShellAlias.defaults + [ShellAlias(name: "say", command: "echo \"it's ok\""), ShellAlias(name: "bad name", command: "x")]
        if let cmd = ShellAlias.injection(list, echoLines: 2) {
            check("injection starts with a space (kept out of history)", cmd.hasPrefix(" "))
            check("invalid alias skipped", !cmd.contains("bad name"))
            for shell in ["/bin/bash", "/bin/zsh"] {
                let script = "alias l='my own l'\n" + cmd + "\nalias ll; alias l; say\n"
                let out = await LocalRun.run(shell, ["-i"], env: ["HOME": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin", "TERM": "dumb", "PS1": ""],
                                             stdin: Data(script.utf8), timeout: 10) ?? ""
                check("\((shell as NSString).lastPathComponent): ll defined", out.contains("ls -alF"))
                check("\((shell as NSString).lastPathComponent): existing alias kept", out.contains("my own l"))
                check("\((shell as NSString).lastPathComponent): quotes survive", out.contains("it's ok"))
                check("\((shell as NSString).lastPathComponent): only the erase sequence is printed", out.contains("\u{1B}[2A\r\u{1B}[J"))
            }
            // HISTCONTROL=ignoreboth: the injected line is never recorded, so `history -d` must
            // not remove the user's previous command instead.
            let hist = "set -o history\necho keep-this-cmd >/dev/null\n" + cmd + "\nhistory\n"
            let out = await LocalRun.run("/bin/bash", ["--norc", "--noprofile", "-i"],
                                         env: ["HOME": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin", "TERM": "dumb", "PS1": "",
                                               "HISTCONTROL": "ignoreboth", "HISTFILE": "/dev/null"],
                                         stdin: Data(hist.utf8), timeout: 10) ?? ""
            check("bash ignoreboth: previous command stays in history", out.contains("echo keep-this-cmd"))
            let out2 = await LocalRun.run("/bin/bash", ["--norc", "--noprofile", "-i"],
                                          env: ["HOME": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin", "TERM": "dumb", "PS1": "", "HISTFILE": "/dev/null"],
                                          stdin: Data(hist.utf8), timeout: 10) ?? ""
            // Only numbered history entries count (the shell also echoes what it reads).
            let entries = out2.split(separator: "\n").filter { $0.range(of: #"^\s+\d+\s\s"#, options: .regularExpression) != nil }
            check("bash default: alias line removed, previous command kept",
                  entries.contains { $0.contains("echo keep-this-cmd") } && !entries.contains { $0.contains("td-aliases") })
        } else { check("injection built", false) }
        check("not a prompt: network appliance", !TabItem.isIdlePrompt("core-router-01#") && TabItem.isIdlePrompt("root@db:/srv# "))
        check("failed read is not a result", !CloudModel.isComplete("") && !CloudModel.isComplete("@@host\nweb1\n@@nokubectl\n"))
        check("finished read is a result", CloudModel.isComplete("@@host\nweb1\n@@end\n"))
        check("not a prompt: progress output", !TabItem.isIdlePrompt("45%") && !TabItem.isIdlePrompt("downloading 12.5%"))
        check("prompt detection: bash", TabItem.isIdlePrompt("ops@gw-01:~$ "))
        check("prompt detection: RHEL root", TabItem.isIdlePrompt("[root@db1 ~]# "))
        check("prompt detection: zsh", TabItem.isIdlePrompt("gw-01% "))
        check("not a prompt: password", !TabItem.isIdlePrompt("ops@gw-01's password: $"))
        check("not a prompt: typed text", !TabItem.isIdlePrompt("ops@gw-01:~$ ls -l"))

        print(ok ? "ALL PASS" : "SOME FAILED")
        return ok ? 0 : 1
    }
}
