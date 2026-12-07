import AppKit
import SwiftUI

// Telecom panel: SCTP associations (SIGTRAN, Diameter, S1AP…), Diameter/SMPP/SIP
// links and SCTP counters for the server behind an SSH tab. Strictly read-only:
// it reads /proc/net/sctp and runs `ss` over the tab's existing connection,
// never uses sudo, and only ever *types* read-only commands when you ask it to.

// MARK: - Protocol catalogue

enum TelecomProtocols {
    /// Well-known ports. SCTP and TCP share most of them.
    static let builtIn: [Int: String] = [
        3868: "Diameter", 3869: "Diameter", 5868: "Diameter TLS",
        2905: "M3UA", 2904: "M2UA", 3565: "M2PA", 14001: "SUA", 9900: "IUA", 2944: "H.248", 2945: "H.248",
        36412: "S1AP", 38412: "NGAP", 36422: "X2AP", 38422: "XnAP", 29118: "SGsAP", 29168: "SBcAP",
        2775: "SMPP", 2776: "SMPP", 3550: "SMPP TLS", 9971: "CIMD2", 3024: "UCP/EMI",
        5060: "SIP", 5061: "SIP TLS",
        2123: "GTP-C", 2152: "GTP-U", 3386: "GTP′",
        1812: "RADIUS", 1813: "RADIUS Acct", 1645: "RADIUS", 1646: "RADIUS Acct",
        161: "SNMP", 162: "SNMP Trap",
        1521: "Oracle", 1522: "Oracle", 3306: "MySQL", 5432: "PostgreSQL", 1433: "MSSQL", 50000: "DB2",
        6379: "Redis", 9042: "Cassandra", 27017: "MongoDB", 11211: "Memcached", 2181: "ZooKeeper", 9092: "Kafka",
        389: "LDAP", 636: "LDAPS",
    ]

    /// Databases and supporting services: listed after signalling and folded by default.
    static let dataProtocols: Set<String> = [
        "Oracle", "MySQL", "PostgreSQL", "MSSQL", "DB2", "Redis", "Cassandra", "MongoDB", "Memcached",
        "ZooKeeper", "Kafka", "LDAP", "LDAPS", "SNMP", "SNMP Trap",
    ]
    static func isData(_ proto: String) -> Bool { dataProtocols.contains(proto) }

    /// Process names that identify a telecom link on any port (gateways often use custom ports).
    static let processHints: [(String, String)] = [
        ("smpp", "SMPP"), ("smsc", "SMSC"), ("esme", "SMPP"), ("kannel", "SMPP"), ("bearerbox", "SMPP"), ("smsbox", "SMPP"),
        ("jasmin", "SMPP"), ("ussd", "USSD"), ("diam", "Diameter"), ("freediameter", "Diameter"), ("sigtran", "SIGTRAN"),
        ("m3ua", "M3UA"), ("sua", "SUA"), ("sctp", "SCTP"), ("camel", "CAMEL"), ("tcap", "TCAP"), ("sdp", "SDP"),
        ("ocs", "OCS"), ("pcrf", "PCRF"), ("hss", "HSS"), ("hlr", "HLR"), ("stp", "STP"), ("osmo", "Osmocom"),
        ("kamailio", "SIP"), ("opensips", "SIP"), ("asterisk", "SIP"), ("freeswitch", "SIP"),
    ]

    /// User-defined "port=Label" lines (Telecom ▸ Custom Ports…). Ports only ever reach the
    /// server as integers; labels stay on the Mac.
    static func custom(_ text: String) -> [Int: String] {
        var out: [Int: String] = [:]
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "," }).prefix(64) {
            let kv = raw.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let p = Int(kv[0]), (1...65535).contains(p) else { continue }
            let label = kv.count > 1 ? clean(kv[1], max: 24) : "Custom"
            out[p] = label.isEmpty ? "Custom" : label
        }
        return out
    }

    static func ports(custom: String) -> [Int: String] {
        builtIn.merging(Self.custom(custom)) { _, c in c }
    }

    static func name(local: Int, remote: Int, process: String?, table: [Int: String]) -> String? {
        if let n = table[remote] ?? table[local] { return n }
        if let p = process?.lowercased() {
            for (hint, n) in processHints where p.contains(hint) { return n }
        }
        return nil
    }

    static func clean(_ s: String, max: Int) -> String {
        String(s.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F && !(0x200B...0x206F).contains($0.value) }
            .map(Character.init).prefix(max))
    }
}

// MARK: - Model types

struct SCTPPath: Hashable {
    var address: String
    var state: Int?            // 0 inactive, 1 potentially failed, 2 active, 3 unconfirmed
    var rto: Int?
    var retrans: Int?
    var isPrimary: Bool
    var isUp: Bool { state == nil || state == 2 || state == 3 }
    var stateName: String {
        switch state { case 0: "inactive"; case 1: "potentially failed"; case 2: "active"; case 3: "unconfirmed"; default: "unknown" }
    }
}

struct SCTPAssoc: Identifiable, Hashable {
    var id: String
    /// Product module that owns this association ("SMSC · SS7 module"), when known.
    var owner: String?
    var assocID: String?
    var state: Int
    var localPort: Int
    var remotePort: Int
    var localAddrs: [String]
    var remoteAddrs: [String]
    var primary: String?
    var paths: [SCTPPath] = []
    var txQueue: Int?
    var rxQueue: Int?
    var uid: Int?
    var inode: String
    var hbInterval: Int?
    var inStreams: Int?
    var outStreams: Int?
    var rtx: Int?
    var rtxDelta = 0
    var process: String?
    var proto = "SCTP"

    var isUp: Bool { state == 3 }
    var stateName: String {
        switch state {
        case 0: "CLOSED"; case 1: "COOKIE-WAIT"; case 2: "COOKIE-ECHOED"; case 3: "ESTABLISHED"
        case 4: "SHUTDOWN-PENDING"; case 5: "SHUTDOWN-SENT"; case 6: "SHUTDOWN-RECEIVED"; case 7: "SHUTDOWN-ACK-SENT"
        default: "STATE \(state)"
        }
    }
    var pathsDown: Int { paths.filter { !$0.isUp }.count }
    var peer: String { primary ?? remoteAddrs.first ?? "?" }
    var isProblem: Bool { !isUp }
    var isWarning: Bool { isUp && (pathsDown > 0 || rtxDelta > 0) }
    var key: String { "\(inode)|\(localPort)|\(remotePort)|\(remoteAddrs.sorted().joined(separator: ","))" }
}

struct SCTPEndpoint: Hashable {
    var port: Int
    var addrs: [String]
    var inode: String
    var process: String?
}

struct TelecomLink: Identifiable, Hashable {
    var id: String { "\(transport)|\(local):\(localPort)|\(peer):\(peerPort)|\(state)" }
    var transport: String      // tcp / udp
    var state: String          // ESTAB, LISTEN, SYN-SENT…
    var recvQ: Int
    var sendQ: Int
    var local: String
    var localPort: Int
    var peer: String
    var peerPort: Int?
    var process: String?
    var proto: String

    var isListener: Bool { state == "LISTEN" || (transport == "udp" && peerPort == nil) }
    var isUp: Bool { state == "ESTAB" || isListener }
    var isProblem: Bool { ["SYN-SENT", "SYN-RECV", "CLOSE-WAIT", "LAST-ACK", "FIN-WAIT-1"].contains(state) }
    var isWarning: Bool { state == "ESTAB" && sendQ > 65_536 }
    /// Inbound if the peer connected to a port we listen on.
    var inbound = false
    /// Product module behind this link ("SMSC · SMPP server"), when known.
    var owner: String?
}

// MARK: - Model

@MainActor
final class TelecomModel: ObservableObject {
    enum Availability: Equatable { case unknown, checking, available, unreachable }

    @Published var availability: Availability = .unknown
    @Published var assocs: [SCTPAssoc] = []
    @Published var endpoints: [SCTPEndpoint] = []
    @Published var links: [TelecomLink] = []
    @Published var counters: [String: Int] = [:]
    @Published var counterDeltas: [String: Int] = [:]
    @Published var sctpLoaded = false
    @Published var ssMissing = false
    @Published var lastUpdate: Date?
    /// Known products found on this server and the state of their modules.
    @Published var products: [DetectedProduct] = []
    /// Containers from this tab's Docker model, so products in Docker are recognised too.
    var containers: () -> [ProductContainer] = { [] }
    private var wasRunning: Set<String> = []
    @Published var filter = ""
    @Published var showListeners = false
    /// Faster refresh while the panel is on screen.
    var panelVisible = false { didSet { if panelVisible != oldValue && panelVisible { kick() } } }
    /// Set by the tab: only poll while its SSH connection is up (never opens a new login).
    var shouldPoll: () -> Bool = { true }

    let session: Session
    private var task: Task<Void, Never>?
    private var prevRtx: [String: Int] = [:]
    private var prevCounters: [String: Int] = [:]
    private var prevStates: [String: Bool] = [:]
    private var loadedOnce = false

    init(session: Session) { self.session = session }

    @Published var customPorts = UserDefaults.standard.string(forKey: "telecom.customPorts") ?? "" {
        didSet { UserDefaults.standard.set(customPorts, forKey: "telecom.customPorts") }
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let secs = await self?.tick() else { return }
                try? await Task.sleep(nanoseconds: secs * 1_000_000_000)
            }
        }
    }

    func stop() { task?.cancel(); task = nil }
    private func kick() { stop(); start() }

    /// One poll; returns seconds until the next. Servers with nothing telecom are checked rarely.
    private func tick() async -> UInt64 {
        if shouldPoll() { await refresh() }
        if panelVisible { return 8 }
        return loadedOnce && isEmpty && !sctpLoaded ? 300 : 30
    }

    var isEmpty: Bool { assocs.isEmpty && links.isEmpty && endpoints.isEmpty && products.isEmpty }
    /// SCTP ports listening with no association on them.
    var sctpListenersWithoutPeers: [Int] {
        let used = Set(assocs.map(\.localPort))
        return Array(Set(endpoints.map(\.port)).subtracting(used)).sorted()
    }

    // MARK: Script

    /// Pulls only install-root paths and jar names out of process arguments, on the server,
    /// so passwords in -D options never leave it.
    nonisolated static func procAwk(roots: [String]) -> String {
        let esc = roots.map { $0.replacingOccurrences(of: ".", with: "\\.").replacingOccurrences(of: "/", with: "\\/") }
        let rootRE = esc.isEmpty ? "" : "(" + esc.joined(separator: "|") + ")\\/[A-Za-z0-9_.-]+(\\/[A-Za-z0-9_.-]+)?|"
        let filter = esc.isEmpty ? "\\.jar" : "\\.jar|" + esc.joined(separator: "|")
        return "$0 ~ /\(filter)/ && $0 !~ /awk / { out=$1; s=$0; n=0; while (n < 8 && match(s, /\(rootRE)[A-Za-z0-9_.-]+\\.jar/)) { out = out \" \" substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH); n++ } if (n > 0) print out }"
    }

    /// Product folders, units and processes, from the catalogue (nothing when it is empty).
    nonisolated static func productScript(_ cat: ProductCatalog) -> String {
        guard !cat.isEmpty else { return "" }
        let roots = cat.safeRoots
        let finds = roots.map { "find '\($0)' -mindepth 1 -maxdepth 4 -type d 2>/dev/null | sed -e 's#^\($0)/##'" }
        let units = cat.unitPatterns.map { "'\($0).service'" }.joined(separator: " ")
        return """
        # Known products: folder names, service states and path/jar tokens only (no full command lines).
        echo "@@pdirs"; { \(finds.isEmpty ? ":" : finds.joined(separator: "; ")); } | head -n 600
        echo "@@punits"; \(units.isEmpty ? ":" : "systemctl list-units --all --type=service --no-legend --plain \(units) 2>/dev/null | head -n 60")
        echo "@@pprocs"; { ps -eo pid=,args= 2>/dev/null || ps -o pid,args 2>/dev/null; } | awk '\(procAwk(roots: roots))' | head -n 200
        """
    }

    nonisolated static func script(ports: [Int], catalog: ProductCatalog = .current) -> String {
        let ps = Array(Set(ports.filter { (1...65535).contains($0) })).sorted().map(String.init).joined(separator: "|")
        // One `ss` pass per transport, filtered on the server by port or process name.
        let portRE = ":(\(ps.isEmpty ? "0" : ps))([[:space:]]|$)"
        let hints = TelecomProtocols.processHints.map(\.0).joined(separator: "|")
        return """
        export LC_ALL=C PATH="$PATH:/usr/sbin:/sbin"
        echo "@@assocs"; cat /proc/net/sctp/assocs 2>/dev/null | head -n 3000
        echo "@@remaddr"; cat /proc/net/sctp/remaddr 2>/dev/null | head -n 6000
        echo "@@eps"; cat /proc/net/sctp/eps 2>/dev/null | head -n 1000
        echo "@@snmp"; cat /proc/net/sctp/snmp 2>/dev/null
        if command -v ss >/dev/null 2>&1; then
          echo "@@ssS"; ss -Sanpe 2>/dev/null | grep -o -E 'users:\\(\\("[^"]{1,64}",pid=[0-9]+|ino:[0-9]+' | head -n 8000
          echo "@@tcp"; ss -tanp 2>/dev/null | grep -i -E '\(portRE)|users:\\(\\("[^"]*(\(hints))' | head -n 3000
          echo "@@udp"; ss -uanp 2>/dev/null | grep -E '\(portRE)' | head -n 1000
          echo "@@listen"; ss -Htln 2>/dev/null | head -n 400
        else echo "@@noss"; fi
        \(productScript(catalog))
        echo "@@end"
        """
    }

    func refresh() async {
        if availability == .unknown { availability = .checking }
        let table = TelecomProtocols.ports(custom: customPorts)
        guard let (_, out) = await RemoteExec.run(session, script: Self.script(ports: Array(table.keys)), timeout: 25),
              out.contains("@@end") else {
            if isEmpty { availability = .unreachable }
            return
        }
        var r = Self.parse(out, table: table)
        let found = ProductDetect.run(r.evidence, containers: containers(), wasRunning: wasRunning)
        Self.label(&r, products: found)
        if loadedOnce { logProductChanges(found) }
        wasRunning.formUnion(found.flatMap { p in p.components.filter { $0.state == .running }.map(\.id) })
        if found != products { products = found }
        // Retransmission deltas since the last look.
        for i in r.assocs.indices {
            let k = r.assocs[i].key
            if let now = r.assocs[i].rtx, let before = prevRtx[k] { r.assocs[i].rtxDelta = max(0, now - before) }
        }
        prevRtx = Dictionary(r.assocs.compactMap { a in a.rtx.map { (a.key, $0) } }, uniquingKeysWith: { a, _ in a })
        counterDeltas = prevCounters.isEmpty ? [:] : r.counters.reduce(into: [:]) { d, kv in
            if let b = prevCounters[kv.key], kv.value > b { d[kv.key] = kv.value - b }
        }
        prevCounters = r.counters
        if loadedOnce { logChanges(r) }
        assocs = r.assocs
        endpoints = r.endpoints
        links = r.links
        counters = r.counters
        sctpLoaded = r.sctpLoaded
        ssMissing = r.ssMissing
        availability = .available
        lastUpdate = Date()
        loadedOnce = true
        LiveStatus.shared.refresh()
    }

    /// Logs product modules that stop or come back.
    private func logProductChanges(_ now: [DetectedProduct]) {
        let before = Dictionary(products.flatMap { p in p.components.map { ($0.id, ($0.state, p.name)) } }, uniquingKeysWith: { a, _ in a })
        for p in now {
            for c in p.components {
                guard let (old, _) = before[c.id], old != c.state else { continue }
                if c.state == .failed {
                    Activity.log(.connection, "product-down", "\(p.name) \(c.name) stopped", session: session, status: .failed)
                } else if c.state == .running && old == .failed {
                    Activity.log(.connection, "product-up", "\(p.name) \(c.name) is running again", session: session, status: .info)
                }
            }
        }
    }

    /// Writes state changes (association down/up, path failure, link lost) to Activity.
    private func logChanges(_ r: Parsed) {
        var now: [String: Bool] = [:]
        for a in r.assocs { now["sctp|\(a.proto)|\(a.localPort)|\(a.peer):\(a.remotePort)"] = a.isUp && a.pathsDown == 0 }
        for l in r.links where !l.isListener { now["\(l.transport)|\(l.proto)|\(l.peer):\(l.peerPort ?? 0)"] = l.state == "ESTAB" }
        for (k, up) in now where prevStates[k] != up {
            if prevStates[k] == nil && up { continue }  // a new healthy link isn't news
            let parts = k.split(separator: "|")
            let what = "\(parts[1]) \(parts.last ?? "")"
            Activity.log(.connection, up ? "telecom-up" : "telecom-down",
                         up ? "\(what) is up" : "\(what) is down or degraded", session: session, status: up ? .info : .failed)
        }
        for (k, wasUp) in prevStates where now[k] == nil && wasUp {
            let parts = k.split(separator: "|")
            Activity.log(.connection, "telecom-gone", "\(parts[1]) \(parts.last ?? "") disappeared", session: session, status: .failed)
        }
        prevStates = now
    }

    // MARK: Parsing (pure, tested by --telecom-selftest)

    struct Parsed {
        var assocs: [SCTPAssoc] = []
        var endpoints: [SCTPEndpoint] = []
        var links: [TelecomLink] = []
        var counters: [String: Int] = [:]
        var sctpLoaded = false
        var ssMissing = false
        var evidence = ProductEvidence()
    }

    nonisolated static func parse(_ out: String, table: [Int: String]) -> Parsed {
        var sections: [String: [String]] = [:]
        var cur = ""
        for line in out.split(separator: "\n", omittingEmptySubsequences: false) {
            let l = String(line)
            if l.hasPrefix("@@") { cur = l; sections[cur, default: []] = []; continue }
            sections[cur, default: []].append(l)
        }
        var r = Parsed()
        r.ssMissing = sections["@@noss"] != nil
        let assocLines = sections["@@assocs"] ?? []
        r.sctpLoaded = !assocLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.isEmpty
            || !(sections["@@eps"] ?? []).filter { !$0.isEmpty }.isEmpty

        // inode -> process from `ss -Sanpe` fragments
        var procByInode: [String: String] = [:]
        var lastProc: String?
        for l in sections["@@ssS"] ?? [] {
            if l.hasPrefix("users:"), let m = l.range(of: #"\(\("([^"]+)",pid=(\d+)"#, options: .regularExpression) {
                let s = String(l[m]).dropFirst(3)
                let parts = s.components(separatedBy: "\",pid=")
                if parts.count == 2 { lastProc = "\(TelecomProtocols.clean(parts[0], max: 40)) (\(parts[1]))" }
            } else if l.hasPrefix("ino:") {
                let ino = String(l.dropFirst(4))
                if let p = lastProc, ino != "0" { procByInode[ino] = p }
                lastProc = nil
            }
        }

        r.endpoints = parseEndpoints(sections["@@eps"] ?? []).map { var e = $0; e.process = procByInode[e.inode]; return e }
        let sctpListening = Set(r.endpoints.map(\.port))
        r.assocs = parseAssocs(assocLines)
        let paths = parseRemaddr(sections["@@remaddr"] ?? [])
        for i in r.assocs.indices {
            if let id = r.assocs[i].assocID, let p = paths[id] {
                r.assocs[i].paths = p.map { var x = $0; x.isPrimary = x.address == r.assocs[i].primary; return x }
            }
            r.assocs[i].process = procByInode[r.assocs[i].inode]
            let a = r.assocs[i]
            let service = sctpListening.contains(a.localPort) || table[a.remotePort] == nil ? a.localPort : a.remotePort
            r.assocs[i].proto = table[service] ?? table[a.remotePort] ?? table[a.localPort]
                ?? TelecomProtocols.name(local: -1, remote: -1, process: a.process, table: [:]) ?? "SCTP"
        }

        r.counters = parseSNMP(sections["@@snmp"] ?? [])
        r.links = parseSS(sections["@@tcp"] ?? [], transport: "tcp", table: table)
            + parseSS(sections["@@udp"] ?? [], transport: "udp", table: table)
        r.evidence = ProductEvidence.parse(dirs: sections["@@pdirs"] ?? [], procs: sections["@@pprocs"] ?? [],
                                    units: sections["@@punits"] ?? [], listen: sections["@@listen"] ?? [])
        return r
    }

    /// Names links and associations after the product module behind them: by pid when
    /// `ss` shows it, otherwise by the module's documented listening port.
    nonisolated static func label(_ r: inout Parsed, products: [DetectedProduct], catalog: ProductCatalog = .current) {
        guard !products.isEmpty else { return }
        let byPid = ProductDetect.pidOwners(products), byPort = ProductDetect.owners(products, catalog: catalog)
        func pid(_ p: String?) -> Int? {
            guard let p, let o = p.lastIndex(of: "("), let c = p.lastIndex(of: ")") , o < c else { return nil }
            return Int(p[p.index(after: o)..<c])
        }
        for i in r.links.indices {
            let l = r.links[i]
            r.links[i].owner = pid(l.process).flatMap { byPid[$0] }
                ?? (l.inbound || l.isListener ? byPort[l.localPort] : nil)
        }
        for i in r.assocs.indices {
            r.assocs[i].owner = pid(r.assocs[i].process).flatMap { byPid[$0] } ?? byPort[r.assocs[i].localPort]
        }
    }

    /// "0000:0000:…:0001" (as the kernel prints it) → "::1".
    nonisolated static func compact(_ a: String) -> String {
        guard a.contains(":") else { return a }
        var buf = in6_addr()
        guard inet_pton(AF_INET6, a, &buf) == 1 else { return a }
        var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &buf, &out, socklen_t(out.count)) != nil else { return a }
        return String(cString: out)
    }

    private nonisolated static func isAddr(_ t: String) -> Bool {
        let s = t.hasPrefix("*") ? String(t.dropFirst()) : t
        return !s.isEmpty && (s.contains(".") || s.contains(":")) && s.allSatisfy { $0.isHexDigit || $0 == "." || $0 == ":" || $0 == "%" }
    }

    nonisolated static func parseAssocs(_ lines: [String]) -> [SCTPAssoc] {
        var pre = ["ASSOC", "SOCK", "STY", "SST", "ST", "HBKT", "ASSOC-ID", "TX_QUEUE", "RX_QUEUE", "UID", "INODE", "LPORT", "RPORT"]
        var post = ["HBINT", "INS", "OUTS", "MAXRT", "T1X", "T2X", "RTXC"]
        var out: [SCTPAssoc] = []
        for line in lines {
            let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard !t.isEmpty else { continue }
            if t[0] == "ASSOC" {
                if let li = t.firstIndex(of: "LADDRS") { pre = Array(t[..<li]) }
                if let ri = t.firstIndex(of: "RADDRS") { post = Array(t[(ri + 1)...]) }
                continue
            }
            guard let arrow = t.firstIndex(of: "<->"), arrow >= pre.count else { continue }
            func col(_ name: String) -> String? { pre.firstIndex(of: name).flatMap { $0 < t.count ? t[$0] : nil } }
            guard let st = col("ST").flatMap(Int.init), let lp = col("LPORT").flatMap(Int.init),
                  let rp = col("RPORT").flatMap(Int.init) else { continue }
            let laddrs = t[pre.count..<arrow].filter(isAddr).map(compact)
            var j = arrow + 1
            var raddrs: [String] = []
            var primary: String?
            while j < t.count, isAddr(t[j]) {
                var a = t[j]
                if a.hasPrefix("*") { a.removeFirst(); a = compact(a); primary = a } else { a = compact(a) }
                raddrs.append(a); j += 1
            }
            let rest = Array(t[j...])
            func pcol(_ name: String) -> Int? { post.firstIndex(of: name).flatMap { $0 < rest.count ? Int(rest[$0]) : nil } }
            let inode = col("INODE") ?? "0"
            let aid = col("ASSOC-ID")
            out.append(SCTPAssoc(
                id: "\(aid ?? inode)-\(lp)-\(rp)-\(raddrs.first ?? "")", assocID: aid, state: st, localPort: lp, remotePort: rp,
                localAddrs: Array(laddrs), remoteAddrs: raddrs, primary: primary ?? raddrs.first,
                txQueue: col("TX_QUEUE").flatMap(Int.init), rxQueue: col("RX_QUEUE").flatMap(Int.init),
                uid: col("UID").flatMap(Int.init), inode: inode,
                hbInterval: pcol("HBINT"), inStreams: pcol("INS"), outStreams: pcol("OUTS"), rtx: pcol("RTXC")))
        }
        return out
    }

    /// /proc/net/sctp/remaddr: one line per peer address (path) with its state.
    nonisolated static func parseRemaddr(_ lines: [String]) -> [String: [SCTPPath]] {
        var header = ["ADDR", "ASSOC_ID", "HB_ACT", "RTO", "MAX_PATH_RTX", "REM_ADDR_RTX", "START", "STATE"]
        var out: [String: [SCTPPath]] = [:]
        for line in lines {
            let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard !t.isEmpty else { continue }
            if t[0] == "ADDR" { header = t; continue }
            func col(_ n: String) -> String? { header.firstIndex(of: n).flatMap { $0 < t.count ? t[$0] : nil } }
            guard let addr = col("ADDR"), isAddr(addr), let aid = col("ASSOC_ID") else { continue }
            out[aid, default: []].append(SCTPPath(address: compact(addr.hasPrefix("*") ? String(addr.dropFirst()) : addr),
                                                  state: col("STATE").flatMap(Int.init), rto: col("RTO").flatMap(Int.init),
                                                  retrans: col("REM_ADDR_RTX").flatMap(Int.init), isPrimary: false))
        }
        return out
    }

    nonisolated static func parseEndpoints(_ lines: [String]) -> [SCTPEndpoint] {
        var pre = ["ENDPT", "SOCK", "STY", "SST", "HBKT", "LPORT", "UID", "INODE"]
        var out: [SCTPEndpoint] = []
        for line in lines {
            let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard !t.isEmpty else { continue }
            if t[0] == "ENDPT" { if let li = t.firstIndex(of: "LADDRS") { pre = Array(t[..<li]) }; continue }
            guard t.count > pre.count, let li = pre.firstIndex(of: "LPORT"), let port = Int(t[li]) else { continue }
            let ino = pre.firstIndex(of: "INODE").map { t[$0] } ?? "0"
            out.append(SCTPEndpoint(port: port, addrs: t[pre.count...].filter(isAddr).map(compact), inode: ino))
        }
        return out
    }

    nonisolated static func parseSNMP(_ lines: [String]) -> [String: Int] {
        var d: [String: Int] = [:]
        for line in lines {
            let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if t.count == 2, t[0].hasPrefix("Sctp"), let v = Int(t[1]) { d[String(t[0])] = v }
        }
        return d
    }

    /// Splits "10.0.0.1:3868", "[::ffff:10.0.0.1]:3868", ":::3868", "*:*", "10.0.0.1%eth0:2905".
    nonisolated static func splitHostPort(_ s: String) -> (String, Int?) {
        guard let i = s.lastIndex(of: ":") else { return (s, nil) }
        var host = String(s[..<i])
        let port = Int(s[s.index(after: i)...])
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasPrefix("::ffff:") { host = String(host.dropFirst(7)) }
        if let pct = host.firstIndex(of: "%") { host = String(host[..<pct]) }
        if host.isEmpty || host == "::" { host = "*" }
        return (host, port)
    }

    nonisolated static func parseSS(_ lines: [String], transport: String, table: [Int: String]) -> [TelecomLink] {
        typealias Raw = (state: String, rq: Int, sq: Int, lh: String, lp: Int, ph: String, pp: Int?, proc: String?)
        var raws: [Raw] = []
        for line in lines {
            let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard t.count >= 5, t[0] != "State", t[0] != "Netid", let rq = Int(t[1]), let sq = Int(t[2]) else { continue }
            let (lh, lp) = splitHostPort(t[3])
            let (ph, pp) = splitHostPort(t[4])
            guard let lport = lp else { continue }
            var proc: String?
            if let u = line.range(of: #"\(\("([^"]+)",pid=(\d+)"#, options: .regularExpression) {
                let parts = String(line[u]).dropFirst(3).components(separatedBy: "\",pid=")
                if parts.count == 2 { proc = "\(TelecomProtocols.clean(parts[0], max: 40)) (\(parts[1]))" }
            }
            raws.append((t[0], rq, sq, lh, lport, ph, pp, proc))
        }
        // Name each connection by its service side: the port we listen on, else the peer's port.
        // (A client's random source port can collide with a well-known one.)
        let listening = Set(raws.filter { $0.state == "LISTEN" || ($0.pp == nil) }.map(\.lp))
        var out: [TelecomLink] = []
        var seen = Set<String>()
        for r in raws {
            let isListener = r.state == "LISTEN" || r.pp == nil
            // Inbound: we listen on it, or only our side is a known port, or our side is a fixed
            // port and the peer's is in the ephemeral range (a client connecting to us).
            let inbound = !isListener && (listening.contains(r.lp) || (table[r.lp] != nil && table[r.pp ?? 0] == nil)
                                          || (r.lp < 32768 && (r.pp ?? 0) >= 32768))
            let service = isListener || inbound ? r.lp : (r.pp ?? r.lp)
            guard let name = table[service] ?? TelecomProtocols.name(local: -1, remote: -1, process: r.proc, table: [:]) else { continue }
            var link = TelecomLink(transport: transport, state: r.state, recvQ: r.rq, sendQ: r.sq, local: r.lh, localPort: r.lp,
                                   peer: r.ph, peerPort: r.pp, process: r.proc, proto: name)
            link.inbound = inbound
            if seen.insert(link.id).inserted { out.append(link) }
        }
        return out
    }

    // MARK: Views of the data

    struct LinkGroup: Identifiable {
        var id: String
        var title: String
        var subtitle: String
        var assocs: [SCTPAssoc] = []
        var links: [TelecomLink] = []
        var listening = false
        var up: Int { assocs.filter(\.isUp).count + links.filter { $0.state == "ESTAB" }.count }
        var total: Int { assocs.count + links.filter { !$0.isListener }.count }
        var problem: Bool { assocs.contains(where: \.isProblem) || links.contains(where: \.isProblem) }
        var warning: Bool { assocs.contains(where: \.isWarning) || links.contains(where: \.isWarning) }
        var isData: Bool { TelecomProtocols.isData(title) }
        var rowCount: Int { assocs.count + links.count }
        /// Big groups fold by default, and so do databases, unless something is wrong.
        var openByDefault: Bool { problem || !(isData || rowCount > LinkGroup.foldAbove) }
        static let foldAbove = 8

        var listeners: [TelecomLink] { links.filter(\.isListener) }
        var peerBuckets: [PeerBucket] {
            Dictionary(grouping: links.filter { !$0.isListener }, by: \.peer)
                .map { PeerBucket(id: "\(id)|\($0.key)", peer: $0.key, links: $0.value) }
                .sorted { a, b in
                    if a.problem != b.problem { return a.problem }
                    if a.links.count != b.links.count { return a.links.count > b.links.count }
                    return a.peer.localizedStandardCompare(b.peer) == .orderedAscending
                }
        }
        /// Many links from few peers (connection pools) read better as one row per peer.
        var usesBuckets: Bool {
            let n = links.filter { !$0.isListener }.count
            return n > LinkGroup.foldAbove && Set(links.map(\.peer)).count < n
        }
        var peerCount: Int { Set(assocs.map(\.peer) + links.filter { !$0.isListener }.map(\.peer)).count }
    }

    struct PeerBucket: Identifiable {
        var id: String
        var peer: String
        var links: [TelecomLink]
        var up: Int { links.filter { $0.state == "ESTAB" }.count }
        var problem: Bool { links.contains(where: \.isProblem) }
        var warning: Bool { links.contains(where: \.isWarning) }
        var inbound: Int { links.filter(\.inbound).count }
        var outbound: Int { links.count - inbound }
        /// "postgres", or "3 processes" when several programs talk to this peer.
        var process: String? {
            let names = Set(links.compactMap { $0.process?.components(separatedBy: " (").first })
            if names.count > 1 { return "\(names.count) processes" }
            return names.first
        }
        var localPorts: String {
            let ports = Set(links.filter(\.inbound).map(\.localPort))
            return ports.count == 1 ? ":\(ports.first!)" : ""
        }
    }

    var groups: [LinkGroup] {
        let q = filter.lowercased()
        func match(_ parts: [String?]) -> Bool { q.isEmpty || parts.contains { ($0 ?? "").lowercased().contains(q) } }
        var g: [String: LinkGroup] = [:]
        let listenPorts = Set(endpoints.map(\.port))
        for a in assocs where match([a.proto, a.peer, a.process, String(a.localPort), String(a.remotePort)] + a.remoteAddrs) {
            let k = "sctp|\(a.proto)|\(a.localPort)"
            g[k, default: LinkGroup(id: k, title: a.proto, subtitle: "SCTP :\(a.localPort)")].assocs.append(a)
            if listenPorts.contains(a.localPort) { g[k]?.listening = true }
        }
        if showListeners {
            for e in endpoints where !assocs.contains(where: { $0.localPort == e.port }) {
                let name = TelecomProtocols.name(local: e.port, remote: 0, process: e.process,
                                                 table: TelecomProtocols.ports(custom: customPorts)) ?? "SCTP"
                guard match([name, e.process, String(e.port)]) else { continue }
                let k = "sctp|\(name)|\(e.port)"
                g[k, default: LinkGroup(id: k, title: name, subtitle: "SCTP :\(e.port)")].listening = true
            }
        }
        for l in links where (showListeners || !l.isListener) && match([l.proto, l.peer, l.process, String(l.localPort), l.peerPort.map(String.init)]) {
            let k = "\(l.transport)|\(l.proto)"
            g[k, default: LinkGroup(id: k, title: l.proto, subtitle: l.transport.uppercased())].links.append(l)
            if l.isListener { g[k]?.listening = true }
        }
        return g.values.sorted { a, b in
            if a.isData != b.isData { return !a.isData }
            if a.problem != b.problem { return a.problem }
            if a.title != b.title { return a.title.localizedStandardCompare(b.title) == .orderedAscending }
            return a.subtitle.localizedStandardCompare(b.subtitle) == .orderedAscending
        }.map { var x = $0
            x.assocs.sort { ($0.isUp ? 1 : 0, $0.peer) < ($1.isUp ? 1 : 0, $1.peer) }
            x.links.sort { ($0.isListener ? 2 : $0.state == "ESTAB" ? 1 : 0, $0.peer) < ($1.isListener ? 2 : $1.state == "ESTAB" ? 1 : 0, $1.peer) }
            return x
        }
    }

    var sctpUp: Int { assocs.filter(\.isUp).count }
    var linkCount: Int { links.filter { !$0.isListener }.count }
    var linksUp: Int { links.filter { $0.state == "ESTAB" }.count }
    var problemCount: Int { assocs.filter(\.isProblem).count + links.filter(\.isProblem).count }
    var warningCount: Int { assocs.filter(\.isWarning).count + links.filter(\.isWarning).count }

    /// Counters worth watching; a rise in any of them is flagged.
    static let watchedCounters: [(String, String)] = [
        ("SctpCurrEstab", "Established now"), ("SctpAborteds", "Aborted"), ("SctpShutdowns", "Shutdowns"),
        ("SctpT3RtxExpireds", "T3 retransmit timeouts"), ("SctpFastRetransmits", "Fast retransmits"),
        ("SctpT1InitExpireds", "INIT timeouts"), ("SctpOutOfBlues", "Out-of-the-blue"),
        ("SctpChecksumErrors", "Checksum errors"), ("SctpInPktDiscards", "Packets discarded"),
    ]

    // MARK: Read-only commands

    static func safeAddr(_ s: String) -> String? {
        s.range(of: #"^[0-9A-Fa-f:.]{2,45}$"#, options: .regularExpression) != nil ? s : nil
    }

    func watchCommand(_ a: SCTPAssoc) -> String {
        if let ip = Self.safeAddr(a.peer) {
            return "watch -n 2 \"grep -E ' \(a.localPort) +\(a.remotePort) ' /proc/net/sctp/assocs; ss -Sanpi dst \(ip)\""
        }
        return "watch -n 2 cat /proc/net/sctp/assocs"
    }

    func ssCommand(_ l: TelecomLink) -> String {
        if let ip = Self.safeAddr(l.peer), let pp = l.peerPort {
            return "ss -\(l.transport == "udp" ? "u" : "t")anpi dst \(ip):\(pp)"
        }
        return "ss -\(l.transport == "udp" ? "u" : "t")anpi '( sport = :\(l.localPort) )'"
    }

    func captureCommand(port: Int, sctp: Bool, peer: String?) -> String {
        let host = peer.flatMap(Self.safeAddr).map { " and host \($0)" } ?? ""
        let expr = (sctp ? "sctp and " : "") + "port \(port)" + host
        return "sudo tcpdump -ni any -s0 '\(expr)' -w cap-\(port)-$(date +%Y%m%d-%H%M%S).pcap"
    }
}

// MARK: - Panel

struct TelecomPanel: View {
    @ObservedObject var model: TelecomModel
    @ObservedObject var tab: TabItem
    @ObservedObject var window: WindowModel
    /// Groups the user opened or closed by hand; everything else follows `openByDefault`.
    @State private var openOverride: [String: Bool] = TelecomPanel.loadOverrides()
    /// Peer rows inside a big group whose state the user flipped (problem peers start open).
    @State private var flippedPeers: Set<String> = []
    @State private var flippedProducts: Set<String> = []
    /// SCTP associations as one netstat-like line each (instead of a group per port).
    @AppStorage("telecom.compactSCTP") private var compactSCTP = true
    @State private var expandedModules: Set<String>

    init(model: TelecomModel, tab: TabItem, window: WindowModel, expanded: Set<String> = []) {
        self.model = model; self.tab = tab; self.window = window
        _expandedModules = State(initialValue: expanded)
    }
    @State private var toast: String?
    @State private var showCounters = true
    @State private var editingPorts = false
    @State private var assocDetail: SCTPAssoc?

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: "Telecom", subtitle: subtitle) {
                Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(HoverButtonStyle()).help("Refresh").accessibilityLabel("Refresh")
                Menu {
                    Toggle("Show Listeners", isOn: $model.showListeners)
                    Button("Custom Ports…") { editingPorts = true }
                    Divider()
                    Button("Expand All Groups") { setAll(true) }
                    Button("Collapse All Groups") { setAll(false) }
                    Toggle("Compact SCTP List (like netstat)", isOn: $compactSCTP)
                    Button("Reset Folding") { openOverride = [:]; flippedPeers = []; saveOverrides() }
                    Divider()
                    Button("Watch SCTP Associations in Terminal") { send("watch -n 2 cat /proc/net/sctp/assocs") }
                    Button("Copy “ss” for SCTP") { copy("ss -Sanpi") }
                    Button("Copy “ss” for Diameter (3868)") { copy("ss -tanpi '( sport = :3868 or dport = :3868 )'") }
                    Button("Copy “ss” for SMPP (2775)") { copy("ss -tanpi '( sport = :2775 or dport = :2775 )'") }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("More").accessibilityLabel("More")
            }
            content
            if let toast {
                Text(toast).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                    .padding(6).frame(maxWidth: .infinity).background(DS.chrome).transition(.opacity)
            }
        }
        .onAppear { model.panelVisible = true; model.start() }
        .onDisappear { model.panelVisible = false }
        .sheet(isPresented: $editingPorts) { CustomPortsSheet(text: $model.customPorts) { Task { await model.refresh() } } }
        .sheet(item: $assocDetail) { a in AssocDetail(a: a).frame(width: 520) }
    }

    private var subtitle: String {
        switch model.availability {
        case .available:
            var parts: [String] = []
            if !model.assocs.isEmpty { parts.append("SCTP \(model.sctpUp)/\(model.assocs.count) up") }
            if model.linkCount > 0 { parts.append("\(model.linksUp)/\(model.linkCount) links") }
            return parts.isEmpty ? tab.session.subtitle : parts.joined(separator: " · ")
        case .checking, .unknown: return "checking…"
        case .unreachable: return tab.session.subtitle
        }
    }

    @ViewBuilder private var content: some View {
        switch model.availability {
        case .unknown, .checking:
            VStack(spacing: 8) { ProgressView().controlSize(.small); Text("Reading SCTP and links…").font(.system(size: 11)).foregroundStyle(.secondary) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unreachable:
            EmptyPanel(icon: "bolt.horizontal.circle", text: "Waiting for the SSH connection…")
        case .available:
            VStack(spacing: 0) {
                summary
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                    TextField("Filter by peer, port, protocol, process", text: $model.filter).textFieldStyle(.plain).font(.system(size: 12))
                }
                .padding(.horizontal, 8).frame(height: 26)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 10).padding(.bottom, 6)
                let groups = model.groups
                if groups.isEmpty && (model.products.isEmpty || !model.filter.isEmpty) {
                    EmptyPanel(icon: "antenna.radiowaves.left.and.right",
                               text: model.isEmpty
                                ? (model.sctpLoaded ? "SCTP is loaded but there are no associations or telecom links right now."
                                   : "No SCTP associations or telecom links found. If your gateway uses its own ports, add them under ⋯ ▸ Custom Ports.")
                                : "Nothing matches the filter.")
                    scheduledJobs
                } else {
                    let signalling = groups.filter { !$0.isData }.compactMap { g -> TelecomModel.LinkGroup? in
                        guard compactSCTP else { return g }
                        var g = g; g.assocs = []
                        return g.links.isEmpty ? nil : g      // SCTP-only groups are shown in the compact list
                    }, data = groups.filter(\.isData)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            if !model.products.isEmpty && model.filter.isEmpty {
                                ProductsSection(products: model.products, links: model.links, assocs: model.assocs,
                                                open: $flippedProducts, expanded: $expandedModules, act: moduleAction)
                            }
                            if compactSCTP && !sctpLines.isEmpty { sctpSection }
                            if !signalling.isEmpty && (!data.isEmpty || !model.products.isEmpty) { sectionCaption("Signalling & gateways", signalling) }
                            ForEach(signalling) { g in groupSection(g) }
                            if !data.isEmpty { sectionCaption("Databases & services", data) }
                            ForEach(data) { g in groupSection(g) }
                            if !model.counters.isEmpty { countersSection }
                            scheduledJobs
                        }
                    }
                }
                if model.ssMissing {
                    Text("`ss` isn't installed here, so TCP links and process names are not shown.")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).padding(6)
                }
            }
        }
    }

    // MARK: Compact SCTP list

    /// One line per association; a connection whose both ends are on this server is shown once (↔).
    private var sctpLines: [SCTPLine.Item] {
        let q = model.filter.lowercased()
        let assocs = model.assocs.filter { a in
            q.isEmpty || a.peer.lowercased().contains(q) || "\(a.localPort) \(a.remotePort) \(a.proto) \(a.owner ?? "")".lowercased().contains(q)
        }
        let selfAddrs = Set(model.assocs.flatMap(\.localAddrs)).union(["127.0.0.1", "::1", "localhost"])
        var seen = Set<String>(), out: [SCTPLine.Item] = []
        for a in assocs.sorted(by: { ($0.isProblem ? 0 : 1, $0.localPort, $0.peer) < ($1.isProblem ? 0 : 1, $1.localPort, $1.peer) }) {
            let local = !Set(a.remoteAddrs).isDisjoint(with: selfAddrs) || selfAddrs.contains(a.peer)
            if local {
                let key = "\(min(a.localPort, a.remotePort))-\(max(a.localPort, a.remotePort))"
                let mirrored = assocs.contains { $0.id != a.id && $0.localPort == a.remotePort && $0.remotePort == a.localPort }
                if mirrored { guard seen.insert(key).inserted else { continue } }
                out.append(.init(a: a, loopback: true, mirrored: mirrored))
            } else {
                out.append(.init(a: a, loopback: false, mirrored: false))
            }
        }
        return out
    }

    private var sctpSection: some View {
        let lines = sctpLines
        let up = lines.filter(\.a.isUp).count
        return Section {
            if openOverride["@sctp"] ?? true {
                ForEach(lines) { l in
                    SCTPLine(item: l).contentShape(Rectangle())
                        .onTapGesture(count: 2) { assocDetail = l.a }
                        .contextMenu { assocMenu(l.a) }
                }
                ForEach(model.sctpListenersWithoutPeers, id: \.self) { port in
                    HStack(spacing: 8) {
                        Circle().strokeBorder(Color.secondary, lineWidth: 1).frame(width: 7, height: 7)
                        Text(verbatim: ":\(port)").font(.system(size: 11.5, design: .monospaced))
                        Text("listening, no peers").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                        Spacer()
                    }
                    .padding(.horizontal, 10).padding(.leading, 14).padding(.vertical, 3)
                }
            }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: (openOverride["@sctp"] ?? true) ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary).frame(width: 10)
                Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 11)).foregroundStyle(.cyan)
                Text("SCTP associations").font(.system(size: 11.5, weight: .semibold))
                if lines.contains(where: \.a.isProblem) { Circle().fill(.red).frame(width: 6, height: 6) }
                else if lines.contains(where: \.a.isWarning) { Circle().fill(.orange).frame(width: 6, height: 6) }
                Spacer()
                Text("\(up)/\(lines.count) established").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).frame(height: 26)
            .background(DS.panel)
            .contentShape(Rectangle())
            .onTapGesture {
                openOverride["@sctp"] = (openOverride["@sctp"] ?? true) ? false : nil
                saveOverrides()
            }
        }
    }

    /// Cron jobs and systemd timers on this server (read once, reload on demand).
    @ViewBuilder private var scheduledJobs: some View {
        if let c = tab.cloud, model.filter.isEmpty {
            ScheduledJobsSection(model: c, send: send, copy: copy)
                .padding(.horizontal, 10).padding(.vertical, 8)
        }
    }

    private var summary: some View {
        HStack(spacing: 6) {
            chip("SCTP", "\(model.sctpUp)/\(model.assocs.count)", model.assocs.contains(where: \.isProblem) ? .red : model.assocs.isEmpty ? .secondary : .green)
            chip("Links", "\(model.linksUp)/\(model.linkCount)", model.links.contains(where: \.isProblem) ? .red : model.linkCount == 0 ? .secondary : .green)
            if model.warningCount > 0 { chip("Warn", "\(model.warningCount)", .orange) }
            Spacer()
            if let d = model.lastUpdate {
                Text(d, style: .time).font(.system(size: 10).monospacedDigit()).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
                    .help("Updated every 8 s while this panel is open, every 30 s in the background")
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 6)
    }

    private func chip(_ k: String, _ v: String, _ c: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(c).frame(width: 6, height: 6)
            Text(k).foregroundStyle(.secondary)
            Text(v).fontWeight(.semibold).monospacedDigit()
        }
        .lineLimit(1).fixedSize()
        .font(.system(size: 10.5))
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .accessibilityElement(children: .combine)
    }

    // MARK: Folding

    private static let overridesKey = "telecom.groupOpen"
    private static func loadOverrides() -> [String: Bool] {
        UserDefaults.standard.dictionary(forKey: overridesKey) as? [String: Bool] ?? [:]
    }
    private func saveOverrides() {
        UserDefaults.standard.set(openOverride.count > 200 ? [:] : openOverride, forKey: Self.overridesKey)
    }

    private func isOpen(_ g: TelecomModel.LinkGroup) -> Bool {
        if let o = openOverride[g.id] { return o }
        return !model.filter.isEmpty || g.openByDefault
    }

    private func toggle(_ g: TelecomModel.LinkGroup) {
        let open = !isOpen(g)
        // Back to the default? Drop the override so the group follows the rules again.
        openOverride[g.id] = open == g.openByDefault ? nil : open
        saveOverrides()
    }

    private func setAll(_ open: Bool) {
        for g in model.groups { openOverride[g.id] = open == g.openByDefault ? nil : open }
        saveOverrides()
    }

    private func isPeerOpen(_ b: TelecomModel.PeerBucket) -> Bool { b.problem != flippedPeers.contains(b.id) }

    // MARK: Group content

    @ViewBuilder private func groupSection(_ g: TelecomModel.LinkGroup) -> some View {
        Section {
            if isOpen(g) {
                ForEach(g.assocs) { a in
                    AssocRow(a: a).contentShape(Rectangle())
                        .onTapGesture(count: 2) { assocDetail = a }
                        .contextMenu { assocMenu(a) }
                }
                if g.usesBuckets {
                    ForEach(g.peerBuckets) { b in
                        PeerBucketRow(b: b, open: isPeerOpen(b))
                            .onTapGesture { if flippedPeers.contains(b.id) { flippedPeers.remove(b.id) } else { flippedPeers.insert(b.id) } }
                            .contextMenu {
                                Button("Copy Peer Address") { copy(b.peer) }
                                if let ip = TelecomModel.safeAddr(b.peer) {
                                    Button("Show in Terminal (ss)") { send("ss -tanpi dst \(ip)") }
                                }
                            }
                        if isPeerOpen(b) {
                            ForEach(b.links) { l in
                                LinkRow(l: l, indent: 16).contentShape(Rectangle()).contextMenu { linkMenu(l) }
                            }
                        }
                    }
                    ForEach(g.listeners) { l in
                        LinkRow(l: l).contentShape(Rectangle()).contextMenu { linkMenu(l) }
                    }
                } else {
                    ForEach(g.links) { l in
                        LinkRow(l: l).contentShape(Rectangle()).contextMenu { linkMenu(l) }
                    }
                }
                if g.assocs.isEmpty && g.links.isEmpty {
                    Text("Listening, no peers connected").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                        .padding(.leading, 34).padding(.vertical, 4)
                }
            }
        } header: { groupHeader(g) }
    }

    private func sectionCaption(_ title: String, _ groups: [TelecomModel.LinkGroup]) -> some View {
        let up = groups.reduce(0) { $0 + $1.up }, total = groups.reduce(0) { $0 + $1.total }
        return HStack {
            Text(title.uppercased()).font(.system(size: 9.5, weight: .semibold)).tracking(0.6)
            Spacer()
            if total > 0 { Text("\(up)/\(total)").font(.system(size: 9.5).monospacedDigit()) }
        }
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 3)
        .accessibilityAddTraits(.isHeader)
    }

    private func groupHeader(_ g: TelecomModel.LinkGroup) -> some View {
        let open = isOpen(g)
        let tint: Color = g.problem ? .red : g.warning ? .orange : g.isData ? .indigo : .teal
        return HStack(spacing: 6) {
            Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold))
                .foregroundStyle(.tertiary).frame(width: 10)
            Image(systemName: g.isData ? "cylinder.split.1x2" : "antenna.radiowaves.left.and.right").font(.system(size: 10.5))
                .foregroundStyle(tint).frame(width: 14)
            Text(g.title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1).layoutPriority(1)
            Text(g.subtitle).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1)
            if g.listening {
                Text("listening").font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 4).padding(.vertical, 1).background(Color.primary.opacity(0.07), in: Capsule())
                    .fixedSize()
            }
            Spacer(minLength: 4)
            if !open && g.peerCount > 1 {
                Text("\(g.peerCount) peers").font(.system(size: 9.5)).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
            }
            if g.total > 0 {
                Text(verbatim: "\(g.up)/\(g.total)").font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(g.problem ? Color.red : g.warning ? .orange : g.up == g.total ? .green.opacity(0.9) : .secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background((g.problem ? Color.red : g.warning ? Color.orange : g.up == g.total ? Color.green : Color.primary).opacity(0.1), in: Capsule())
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10).frame(height: 28)
        .background(DS.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(0.05)).frame(height: 0.5) }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { toggle(g) } }
        .help(open ? "Click to collapse" : "Click to expand")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(open ? "Collapse" : "Expand")
    }

    private var countersSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: showCounters ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary).frame(width: 10)
                Text("SCTP counters").font(.system(size: 11.5, weight: .semibold))
                Text("since boot").font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 10).frame(height: 26).contentShape(Rectangle())
            .onTapGesture { showCounters.toggle() }
            .help("Totals since the server booted. Orange +n is the rise since the previous refresh.")
            if showCounters {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                    ForEach(TelecomModel.watchedCounters, id: \.0) { item in
                        let key = item.0, label = item.1
                        if let v = model.counters[key] {
                            GridRow {
                                Text(label).foregroundStyle(.secondary)
                                Text("\(v)").monospacedDigit().gridColumnAlignment(.trailing)
                                if let d = model.counterDeltas[key], key != "SctpCurrEstab" {
                                    Text("+\(d)").monospacedDigit().foregroundStyle(.orange)
                                } else { Text("") }
                            }
                        }
                    }
                }
                .font(.system(size: 10.5))
                .padding(.leading, 30).padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder private func assocMenu(_ a: SCTPAssoc) -> some View {
        Button("Watch in Terminal") { send(model.watchCommand(a)) }
        Button("Details…") { assocDetail = a }
        Divider()
        Button("Copy Peer Address") { copy(a.peer) }
        Button("Copy All Peer Addresses") { copy(a.remoteAddrs.joined(separator: " ")) }
        Button("Copy Watch Command") { copy(model.watchCommand(a)) }
        Button("Copy Capture Command (tcpdump)") { copy(model.captureCommand(port: a.remotePort, sctp: true, peer: a.peer)) }
    }

    @ViewBuilder private func linkMenu(_ l: TelecomLink) -> some View {
        Button("Show in Terminal (ss)") { send(model.ssCommand(l)) }
        Divider()
        Button("Copy Peer Address") { copy(l.peerPort.map { "\(l.peer):\($0)" } ?? l.peer) }
        Button("Copy “ss” Command") { copy(model.ssCommand(l)) }
        Button("Copy Capture Command (tcpdump)") { copy(model.captureCommand(port: l.inbound || l.isListener ? l.localPort : (l.peerPort ?? l.localPort), sctp: false, peer: l.isListener ? nil : l.peer)) }
    }

    /// Module card / menu actions. Everything typed into the terminal is read-only.
    private func moduleAction(_ a: ModuleAction) {
        func safeName(_ n: String) -> String? { n.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$"#, options: .regularExpression) != nil ? n : nil }
        let docker = tab.docker?.docker ?? "docker"
        switch a {
        case .logs(let c):
            if let k = c.containers.first, let d = tab.docker, let dc = d.containers.first(where: { $0.name == k.name }) {
                send(d.logsCommand(dc))
            } else if let u = c.units.keys.sorted().first {
                send("journalctl -u \(u) -n 200 -f --no-pager")
            }
        case .connections(let c):
            send("ss -tanpi '( " + c.ports.map { "sport = :\($0)" }.joined(separator: " or ") + " )'")
        case .status(let c):
            if let n = c.containers.first.flatMap({ safeName($0.name) }) {
                send("\(docker) ps -a --filter name=^/\(n)$ && \(docker) stats --no-stream \(n)")
            } else if let u = c.units.keys.sorted().first {
                send("systemctl status \(u) --no-pager")
            } else if !c.pids.isEmpty {
                send("ps -o pid,etime,pcpu,rss,args -p " + c.pids.map(String.init).joined(separator: ","))
            }
        case .health(let cmd):
            send(cmd)
        case .ask(let p, let c):
            let cp = Copilot.shared
            cp.bind(tab)
            cp.addTelecom()
            cp.input = "Check the \(p.name) \(c.name) on this server: is it healthy, and is anything wrong with its connections? Start with read-only checks."
            cp.requestOpen()
        case .copy(let s):
            copy(s)
        }
    }

    /// Types a read-only command into this tab's terminal.
    private func send(_ cmd: String) {
        window.select(tab.id)
        switch tab.typeCommandAtPrompt(cmd) {
        case .sent: flash("Sent to terminal: \(cmd)")
        case .notConnected: flash("Not sent: this tab is not logged in yet.")
        case .busy:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cmd, forType: .string)
            flash("Not sent: the terminal is busy or has text typed. The command was copied instead.")
        }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        flash("Copied: \(s)")
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { withAnimation { if toast == s { toast = nil } } }
    }
}

/// One association as netstat shows it: local → peer, state.
struct SCTPLine: View {
    struct Item: Identifiable {
        let a: SCTPAssoc
        /// The peer address is this server itself.
        let loopback: Bool
        /// The other end is listed too, so this line stands for both (↔).
        let mirrored: Bool
        var id: String { a.id }
    }
    let item: Item
    @State private var hover = false

    var body: some View {
        let a = item.a
        let color: Color = a.isProblem ? .red : a.isWarning ? .orange : .green
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(verbatim: ":\(a.localPort) \(item.mirrored ? "↔" : "→") " + (item.loopback ? ":\(a.remotePort)" : "\(a.peer):\(a.remotePort)"))
                .font(.system(size: 11.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                .layoutPriority(2)
            if item.loopback { Text("local").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).fixedSize()
                .padding(.horizontal, 4).padding(.vertical, 1).background(Color.primary.opacity(0.08), in: Capsule()) }
            if a.remoteAddrs.count > 1 && a.pathsDown > 0 {
                Text("\(a.remoteAddrs.count - a.pathsDown)/\(a.remoteAddrs.count)p").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.orange).fixedSize()
            }
            if a.rtxDelta > 0 { Text("rtx+\(a.rtxDelta)").font(.system(size: 9.5, weight: .semibold).monospacedDigit()).foregroundStyle(.orange).fixedSize() }
            Spacer(minLength: 2)
            Text(a.isUp ? "ESTAB" : a.stateName).font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(a.isUp ? Color.green : .red).fixedSize().layoutPriority(3)
        }
        .padding(.horizontal, 10).padding(.leading, 14).padding(.vertical, 3)
        .background(hover ? DS.hover : .clear)
        .onHover { hover = $0 }
        .help(tooltip)
        .accessibilityElement(children: .combine)
    }

    private var tooltip: String {
        let a = item.a
        var t = "\(a.localAddrs.joined(separator: ", ")):\(a.localPort) → \(a.remoteAddrs.joined(separator: ", ")):\(a.remotePort)\n\(a.stateName)"
        if item.mirrored { t += " · both ends on this server" }
        if a.proto != "SCTP" { t += " · \(a.proto)" }
        if let o = a.owner { t += "\n\(o)" } else if let p = a.process { t += "\n\(p)" }
        var m: [String] = []
        if let r = a.rtx { m.append("retransmits \(r)\(a.rtxDelta > 0 ? " (+\(a.rtxDelta))" : "")") }
        if let i = a.inStreams, let o = a.outStreams { m.append("streams in/out \(i)/\(o)") }
        if let hb = a.hbInterval { m.append("heartbeat every \(hb >= 1000 ? "\(hb / 1000) s" : "\(hb) ms")") }
        if !m.isEmpty { t += "\n" + m.joined(separator: " · ") }
        return t + "\nDouble-click for details"
    }
}

struct AssocRow: View {
    let a: SCTPAssoc
    @State private var hover = false

    var color: Color { a.isProblem ? .red : a.isWarning ? .orange : .green }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(color).frame(width: 7, height: 7).padding(.top, 5)
                .shadow(color: a.isUp ? color.opacity(0.6) : .clear, radius: 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(verbatim: "\(a.peer):\(a.remotePort)").font(.system(size: 12, weight: .medium, design: .monospaced)).lineLimit(1)
                    if a.remoteAddrs.count > 1 {
                        Text(a.pathsDown > 0 ? "\(a.remoteAddrs.count - a.pathsDown)/\(a.remoteAddrs.count) paths" : "\(a.remoteAddrs.count) paths")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(a.pathsDown > 0 ? Color.orange : .secondary)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background((a.pathsDown > 0 ? Color.orange : Color.primary).opacity(0.1), in: Capsule())
                    }
                    if !a.isUp {
                        Text(a.stateName).font(.system(size: 9, weight: .semibold)).foregroundStyle(.red)
                            .padding(.horizontal, 4).padding(.vertical, 1).background(Color.red.opacity(0.12), in: Capsule())
                    }
                }
                if let o = a.owner {
                    Text(o).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.purple.opacity(0.9)).lineLimit(1)
                } else if let p = a.process {
                    Text(p).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 8) {
                    if let r = a.rtx { Label(a.rtxDelta > 0 ? "rtx \(r) +\(a.rtxDelta)" : "rtx \(r)", systemImage: "arrow.triangle.2.circlepath") }
                    if let i = a.inStreams, let o = a.outStreams { Label("\(i)/\(o)", systemImage: "arrow.left.arrow.right") }
                    if let hb = a.hbInterval { Label("hb \(hb >= 1000 ? "\(hb / 1000)s" : "\(hb)ms")", systemImage: "heart") }
                    if let tq = a.txQueue, tq > 0 { Label("txq \(tq)", systemImage: "tray.full") }
                }
                .font(.system(size: 10).monospacedDigit()).foregroundStyle(a.rtxDelta > 0 ? Color.orange : Color.secondary.opacity(0.8)).lineLimit(1)
                .labelStyle(TightLabel())
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.leading, 14).padding(.vertical, 5)
        .background(hover ? DS.hover : .clear)
        .onHover { hover = $0 }
        .help(tooltip)
        .accessibilityElement(children: .combine)
    }

    private var tooltip: String {
        var l = ["\(a.proto) association \(a.stateName)", "Local :\(a.localPort)  \(a.localAddrs.joined(separator: " "))",
                 "Peer :\(a.remotePort)  \(a.remoteAddrs.map { $0 == a.primary ? "\($0) (primary)" : $0 }.joined(separator: " "))"]
        for p in a.paths where !p.isUp { l.append("Path \(p.address): \(p.stateName)") }
        l.append("Double-click for details")
        return l.joined(separator: "\n")
    }
}

struct LinkRow: View {
    let l: TelecomLink
    var indent: CGFloat = 0
    @State private var hover = false

    var color: Color { l.isProblem ? .red : l.isWarning ? .orange : l.isListener ? .secondary : l.state == "ESTAB" ? .green : .secondary }

    /// One line per link: direction, peer, our port for inbound links, state, queues, process.
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
            if l.isListener {
                Image(systemName: "ear").font(.system(size: 9)).foregroundStyle(.tertiary).frame(width: 10)
                Text(verbatim: "\(l.local):\(l.localPort)").font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Image(systemName: l.inbound ? "arrow.down.left" : "arrow.up.right").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary).frame(width: 10)
                Text(verbatim: l.inbound ? l.peer : "\(l.peer):\(l.peerPort.map(String.init) ?? "*")")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    .layoutPriority(2)
                if l.inbound {
                    Text(verbatim: "→:\(l.localPort)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
                }
                if l.state != "ESTAB" {
                    Text(l.state).font(.system(size: 8.5, weight: .semibold)).foregroundStyle(l.isProblem ? .red : .secondary)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background((l.isProblem ? Color.red : Color.primary).opacity(0.1), in: Capsule()).fixedSize()
                }
            }
            Spacer(minLength: 4)
            if l.sendQ > 0 || l.recvQ > 0 {
                Text(verbatim: "q\(l.recvQ)/\(l.sendQ)").font(.system(size: 9.5).monospacedDigit())
                    .foregroundStyle(l.isWarning ? Color.orange : .secondary).lineLimit(1).fixedSize()
            }
            if let o = l.owner {
                OwnerTag(owner: o)
            } else if let p = l.process {
                Text(p).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
            }
        }
        .padding(.leading, 24 + indent).padding(.trailing, 10).frame(minHeight: 22)
        .background(hover ? DS.hover : .clear)
        .onHover { hover = $0 }
        .help("\(l.proto) over \(l.transport.uppercased()) · \(l.state) · \(l.isListener ? "listening" : l.inbound ? "inbound" : "outbound")\nLocal \(l.local):\(l.localPort)\nPeer \(l.peer):\(l.peerPort.map(String.init) ?? "*")\nRecv-Q \(l.recvQ)  Send-Q \(l.sendQ)\(l.owner.map { "\n\($0)" } ?? "")\(l.process.map { "\nProcess \($0)" } ?? "")")
        .accessibilityElement(children: .combine)
    }
}

/// One row for all links between this server and one peer (e.g. a 30-connection DB pool).
struct PeerBucketRow: View {
    let b: TelecomModel.PeerBucket
    let open: Bool
    @State private var hover = false

    var color: Color { b.problem ? .red : b.warning ? .orange : b.up == b.links.count ? .green : .secondary }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .bold))
                .foregroundStyle(.tertiary).frame(width: 8)
            Circle().fill(color).frame(width: 6, height: 6)
            Text(verbatim: b.peer).font(.system(size: 11.5, weight: .medium, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                .layoutPriority(2)
            Text(verbatim: "×\(b.links.count)").font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 4)
            HStack(spacing: 5) {
                if b.inbound > 0 { Text(verbatim: "↙\(b.inbound)\(b.localPorts.isEmpty ? "" : " " + b.localPorts)") }
                if b.outbound > 0 { Text(verbatim: "↗\(b.outbound)") }
            }
            .font(.system(size: 9.5, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
            if let p = b.process {
                Text(p).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.leading, 14).padding(.trailing, 10).frame(minHeight: 22)
        .background(hover ? DS.hover : .clear)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .help("\(b.links.count) links with \(b.peer): \(b.up) established, \(b.inbound) inbound, \(b.outbound) outbound. Click to \(open ? "hide" : "show") them.")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

struct AssocDetail: View {
    let a: SCTPAssoc
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                SessionBadge(symbol: "antenna.radiowaves.left.and.right", color: a.isProblem ? "red" : a.isWarning ? "orange" : "green", size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(a.proto) · \(a.peer):\(a.remotePort)").font(.system(size: 15, weight: .semibold))
                    Text(a.stateName).font(.system(size: 11, design: .monospaced)).foregroundStyle(a.isUp ? Color.secondary : .red)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Local", ":\(a.localPort)  " + a.localAddrs.joined(separator: "  "))
                row("Peer", ":\(a.remotePort)")
                if !a.paths.isEmpty {
                    ForEach(a.paths, id: \.address) { p in
                        row(p.isPrimary ? "Path (primary)" : "Path", "\(p.address)  \(p.stateName)\(p.rto.map { "  rto \($0)ms" } ?? "")\(p.retrans.map { "  rtx \($0)" } ?? "")")
                    }
                } else {
                    row("Peer addrs", a.remoteAddrs.map { $0 == a.primary ? "\($0)*" : $0 }.joined(separator: "  "))
                }
                if let i = a.inStreams, let o = a.outStreams { row("Streams", "in \(i) / out \(o)") }
                if let r = a.rtx { row("Retransmits", "\(r)\(a.rtxDelta > 0 ? "  (+\(a.rtxDelta) since last look)" : "")") }
                if let hb = a.hbInterval { row("Heartbeat", "\(hb) ms") }
                if let t = a.txQueue, let r = a.rxQueue { row("Queues", "tx \(t)  rx \(r)") }
                if let p = a.process { row("Process", p) }
                if let id = a.assocID { row("Assoc ID", id) }
                row("Inode", a.inode)
            }
            .font(.system(size: 11.5))
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20)
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(v).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled).lineLimit(3)
        }
    }
}

struct CustomPortsSheet: View {
    @Binding var text: String
    var onSave: () -> Void
    @State private var draft = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Custom Telecom Ports").font(.headline)
            Text("One per line as port=Label, for gateways on non-standard ports. For example 7001=SMSC API or 2776=SMPP Bulk. Built in: Diameter 3868, M3UA 2905, SUA 14001, SMPP 2775, SIP 5060, GTP 2123/2152, RADIUS, Oracle, MySQL and more.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $draft).font(.system(size: 12, design: .monospaced)).frame(height: 140)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(DS.hairline))
            let parsed = TelecomProtocols.custom(draft)
            Text(parsed.isEmpty ? "No ports yet." : parsed.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: " · "))
                .font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(2)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { text = draft; onSave(); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 440)
        .onAppear { draft = text }
    }
}

// MARK: - Self-test (`TermDeck --telecom-selftest`)

enum TelecomSelfTest {
    @MainActor static func run() -> Int32 {
        var ok = true
        func check(_ name: String, _ c: Bool) { print((c ? "PASS " : "FAIL ") + name); ok = ok && c }
        let table = TelecomProtocols.ports(custom: "7001=SMSC API\n99999=bad\nabc=x\n2776 = SMPP Bulk")
        let r = TelecomModel.parse(sample, table: table)
        checks(r, table, check)
        print(ok ? "ALL PASS" : "SOME FAILED")
        return ok ? 0 : 1
    }

    /// A filled-in model for screen renders (never polls).
    @MainActor static func previewModel() -> TelecomModel {
        let m = TelecomModel(session: Session(name: "SMSC", kind: .ssh, host: "h", port: 22, username: "u"))
        m.shouldPoll = { false }
        let r = TelecomModel.parse(sample, table: TelecomProtocols.ports(custom: "7001=SMSC API"))
        m.assocs = r.assocs; m.endpoints = r.endpoints; m.links = r.links; m.counters = r.counters
        m.counterDeltas = ["SctpAborteds": 2, "SctpT3RtxExpireds": 4]
        if let i = m.assocs.firstIndex(where: { $0.localPort == 2905 && $0.remotePort == 2905 }) { m.assocs[i].rtxDelta = 3 }
        // A connection pool, as on real database-backed gateways.
        let pool = (0..<24).map { i -> TelecomLink in
            var l = TelecomLink(transport: "tcp", state: "ESTAB", recvQ: 0, sendQ: 0, local: "192.0.2.10", localPort: 5432,
                                peer: i < 18 ? "192.0.2.31" : "192.0.2.32", peerPort: 41000 + i, process: nil, proto: "PostgreSQL")
            l.inbound = true
            return l
        }
        m.links += pool
        m.products = ProductDetect.run(TelecomSelfTest.smscEvidence, containers: TelecomSelfTest.smscContainers, catalog: .example)
        var labelled = TelecomModel.Parsed(); labelled.links = m.links; labelled.assocs = m.assocs
        TelecomModel.label(&labelled, products: m.products, catalog: .example)
        m.links = labelled.links; m.assocs = labelled.assocs
        m.sctpLoaded = true; m.availability = .available; m.lastUpdate = Date()
        return m
    }

    static let sample = """
        @@assocs
         ASSOC     SOCK   STY SST ST HBKT ASSOC-ID TX_QUEUE RX_QUEUE UID INODE LPORT RPORT LADDRS <-> RADDRS HBINT INS OUTS MAXRT T1X T2X RTXC wmema wmemq sndbuf rcvbuf
        ffff8881 ffff8882 2   1   3  4051    11        0        0     500 71234  2905  2905  192.0.2.10 192.0.2.11 <-> *198.51.100.20 198.51.100.21 \t   30000    17    17   10    0    0       42        1   0   212992   212992
        ffff8883 ffff8884 2   1   3  4052    12        0        0     500 71240  3868  33912  192.0.2.10 <-> *203.0.113.5 \t   30000     2     2   10    0    0        3        1   0   212992   212992
        ffff8885 ffff8886 2   1   1  4053    13        0        0     500 71250  2905  2906  192.0.2.10 <-> *198.51.100.30 \t   30000    17    17   10    5    0        0        1   0   212992   212992
        @@remaddr
        ADDR ASSOC_ID HB_ACT RTO MAX_PATH_RTX REM_ADDR_RTX START STATE
        198.51.100.20 11 1 1000 5 0 0 2
        198.51.100.21 11 1 3000 5 7 0 0
        203.0.113.5 12 1 1000 5 0 0 2
        @@eps
         ENDPT     SOCK   STY SST HBKT LPORT   UID INODE LADDRS
        ffff9001 ffff9002 2   10  29   2905    500 71200 192.0.2.10 192.0.2.11
        ffff9003 ffff9004 2   10  30   14001   500 71300 192.0.2.10
        @@snmp
        SctpCurrEstab                   \t2
        SctpAborteds                    \t5
        SctpT3RtxExpireds               \t19
        @@ssS
        users:(("m3uad",pid=1200
        ino:71234
        users:(("diameter-gw",pid=1300
        ino:71240
        @@tcp
        State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process
        ESTAB  0      0      192.0.2.10:2775   203.0.113.40:51022 users:(("smsc",pid=2100,fd=12))
        LISTEN 0      128    0.0.0.0:2775      0.0.0.0:*          users:(("smsc",pid=2100,fd=3))
        SYN-SENT 0    1      192.0.2.10:40100  203.0.113.41:2775  users:(("smsc",pid=2100,fd=14))
        ESTAB  0      0      [::ffff:192.0.2.10]:3868 [::ffff:203.0.113.7]:41000 users:(("diameter-gw",pid=1300,fd=9))
        LISTEN 0      128    *:3868            *:*                users:(("diameter-gw",pid=1300,fd=4))
        ESTAB  0      90000  192.0.2.10:9123   203.0.113.50:7001  users:(("ussdgw",pid=2200,fd=5))
        ESTAB  0      0      192.0.2.10:45000  203.0.113.60:9555  users:(("smppbox",pid=2300,fd=8))
        ESTAB  0      0      192.0.2.10:22     203.0.113.70:50000 users:(("sshd",pid=1,fd=3))
        @@udp
        UNCONN 0 0 0.0.0.0:2123 0.0.0.0:* users:(("gtpc",pid=3000,fd=4))
        @@end
        """

    @MainActor private static func checks(_ r: TelecomModel.Parsed, _ table: [Int: String], _ check: (String, Bool) -> Void) {
        check("custom ports: valid kept, invalid dropped", table[7001] == "SMSC API" && table[2776] == "SMPP Bulk" && table[99999] == nil)
        check("3 SCTP associations parsed", r.assocs.count == 3)
        let m3ua = r.assocs.first { $0.localPort == 2905 && $0.remotePort == 2905 }
        check("M3UA labelled, multi-homed, primary marked", m3ua?.proto == "M3UA" && m3ua?.remoteAddrs.count == 2 && m3ua?.primary == "198.51.100.20")
        check("local addresses parsed", m3ua?.localAddrs == ["192.0.2.10", "192.0.2.11"])
        check("columns after RADDRS (streams, RTXC)", m3ua?.inStreams == 17 && m3ua?.rtx == 42 && m3ua?.hbInterval == 30000)
        check("path state joined: 1 of 2 paths down", m3ua?.pathsDown == 1 && m3ua?.isWarning == true && m3ua?.isUp == true)
        check("process from ss inode", m3ua?.process == "m3uad (1200)")
        let dia = r.assocs.first { $0.localPort == 3868 }
        check("Diameter over SCTP", dia?.proto == "Diameter" && dia?.process == "diameter-gw (1300)" && dia?.isProblem == false)
        check("COOKIE-WAIT association flagged down", r.assocs.first { $0.remotePort == 2906 }.map { !$0.isUp && $0.isProblem && $0.stateName == "COOKIE-WAIT" } == true)
        check("endpoints parsed", r.endpoints.map(\.port).sorted() == [2905, 14001])
        check("SCTP counters", r.counters["SctpAborteds"] == 5 && r.counters["SctpT3RtxExpireds"] == 19)
        let smpp = r.links.filter { $0.proto == "SMPP" }
        check("SMPP: established, listener and connecting link", smpp.count == 4)
        check("SMPP SYN-SENT is a problem", smpp.first { $0.state == "SYN-SENT" }?.isProblem == true)
        check("SMPP on unknown port found by process name", r.links.contains { $0.peerPort == 9555 && $0.proto == "SMPP" })
        let d = r.links.first { $0.proto == "Diameter" }
        check("IPv4-mapped IPv6 address unwrapped", d?.local == "192.0.2.10" && d?.peer == "203.0.113.7" && d?.inbound == true)
        let custom = r.links.first { $0.peerPort == 7001 }
        check("custom port label + send-queue warning", custom?.proto == "SMSC API" && custom?.isWarning == true && custom?.inbound == false)
        check("ssh is not a telecom link", !r.links.contains { $0.localPort == 22 })
        check("UDP GTP-C listener", r.links.contains { $0.transport == "udp" && $0.proto == "GTP-C" && $0.isListener })

        // Old-kernel layout (no ASSOC-ID / queues) still parses by header.
        let old = TelecomModel.parseAssocs([
            " ASSOC     SOCK   STY SST ST HBKT UID INODE LPORT RPORT LADDRS <-> RADDRS",
            "f1 f2 2 1 3 100 0 555 2905 2905 10.1.1.1 <-> 10.2.2.2 10.2.2.3",
        ])
        check("old-kernel header layout", old.first.map { $0.isUp && $0.remoteAddrs.count == 2 && $0.inode == "555" && $0.assocID == nil } == true)

        // Hostile output must not leak into commands.
        let m = TelecomModel(session: Session(name: "t", kind: .ssh, host: "h", port: 22, username: "u"))
        var evil = m3ua!
        evil.primary = "1.1.1.1;rm -rf /"
        check("unsafe peer never reaches a command", !m.watchCommand(evil).contains("rm"))
        check("kernel IPv6 compacted", TelecomModel.compact("0000:0000:0000:0000:0000:0000:0000:0001") == "::1")
        check("process names are cleaned", TelecomProtocols.clean("a\u{1b}[31mb\u{202e}c", max: 40) == "a[31mbc")
        let script = TelecomModel.script(ports: [3868, 2775, 70000, -1], catalog: .example)
        check("script only carries numeric ports", script.contains(":(2775|3868)") && !script.contains("70000") && !script.contains(":-1"))
        check("script never uses sudo", !script.contains("sudo"))
        check("script sends only tokens from process args", script.contains("ps -eo pid=,args=") && script.contains("match(s,"))
        productChecks(check)

        // Folding: a 30-connection DB pool folds and buckets by peer; small signalling groups stay open.
        func link(_ peer: String, _ state: String = "ESTAB") -> TelecomLink {
            var l = TelecomLink(transport: "tcp", state: state, recvQ: 0, sendQ: 0, local: "10.0.0.1", localPort: 5432,
                                peer: peer, peerPort: 40000 + Int.random(in: 0..<20000), process: "postgres (\(Int.random(in: 100..<999)))", proto: "PostgreSQL")
            l.inbound = true
            return l
        }
        var pg = TelecomModel.LinkGroup(id: "tcp|PostgreSQL", title: "PostgreSQL", subtitle: "TCP")
        pg.links = (0..<20).map { _ in link("10.0.0.5") } + (0..<10).map { _ in link("10.0.0.6") }
        check("database group folds by default", pg.isData && !pg.openByDefault)
        check("pool of 30 links shows as 2 peer rows", pg.usesBuckets && pg.peerBuckets.map(\.links.count) == [20, 10])
        check("peer row merges process names and local port", pg.peerBuckets.first.map { $0.process == "postgres" && $0.localPorts == ":5432" && $0.inbound == 20 } == true)
        pg.links.append(link("10.0.0.7", "SYN-RECV"))
        check("a problem keeps the group open and its peer first", pg.openByDefault && pg.peerBuckets.first?.peer == "10.0.0.7")
        var sig = TelecomModel.LinkGroup(id: "tcp|Diameter", title: "Diameter", subtitle: "TCP")
        sig.links = [link("10.1.1.1"), link("10.1.1.2"), link("10.1.1.3")]
        check("small signalling group stays open, no buckets", sig.openByDefault && !sig.isData && !sig.usesBuckets)
        sig.links += (0..<9).map { _ in link("10.1.1.4") }
        check("big signalling group folds too", !sig.openByDefault)

        // The real script runs cleanly on this Mac (no /proc), ending with @@end.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-s"]
        let inp = Pipe(), out = Pipe()
        p.standardInput = inp; p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try? p.run()
        inp.fileHandleForWriting.writeQuietly(Data(script.utf8)); try? inp.fileHandleForWriting.close()
        // Read before waiting: a full pipe would otherwise block the script forever.
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        check("real script runs and ends cleanly", text.contains("@@end"))
    }
}


// MARK: - Product detection tests

extension TelecomSelfTest {
    /// An SMSC host (example catalogue): modules as Docker containers, an old core folder, Redis and Kafka.
    static let smscEvidence = ProductEvidence.parse(
        dirs: ["smsc", "smsc/smsc-core-7.5.0-287", "smsc/smsc-core-7.5.0-287/wildfly-10.1.0.Final",
               "retry-worker", "redis-cluster", "kafka", "certs", "results/pcap"],
        procs: ["4100 /opt/acme/retry-worker/retry-worker-3.1.0-28.jar",
                "4200 app.jar", "4300 /opt/acme/scripts/hydra-report.jar"],
        units: ["acme-smsc-admin.service loaded failed failed SMSC admin"],
        listen: ["LISTEN 0 128 0.0.0.0:2775 0.0.0.0:*", "LISTEN 0 128 0.0.0.0:6379 0.0.0.0:*", "LISTEN 0 50 *:9101 *:*"])

    static let smscContainers: [ProductContainer] = [
        ProductContainer(name: "smpp-server", image: "acme/enterprise-smpp-server:3.1.0-39", running: true, problem: false,
                         status: "Up 2 weeks (healthy)", cpu: "4.20%", mem: "612MiB / 4GiB", memPerc: "14.94%"),
        ProductContainer(name: "smpp-client", image: "acme/enterprise-smpp-client:3.1.0-37", running: true, problem: false),
        ProductContainer(name: "ss7", image: "acme/enterprise-ss7-gateway:3.1.0-42", running: false, problem: true),
        ProductContainer(name: "redis-node-0", image: "docker.io/bitnami/redis-cluster:7.2", running: true, problem: false),
        ProductContainer(name: "nginx", image: "nginx:1.25", running: true, problem: false),
    ]

    @MainActor static func productChecks(_ check: (String, Bool) -> Void) {
        let cat = ProductCatalog.example
        let found = ProductDetect.run(smscEvidence, containers: smscContainers, catalog: cat)
        let smsc = found.first { $0.id == "smsc" }
        func comp(_ n: String) -> DetectedComponent? { smsc?.components.first { $0.name == n } }
        check("SMSC release from running modules, not the old folder", smsc?.version == "3.1.0")
        check("release: one build kept, builds folded, mixed marked", ProductCatalog.release(["3.3.0-62"]) == "3.3.0-62"
              && ProductCatalog.release(["3.3.0-45", "3.3.0-62", "3.3.0-76"]) == "3.3.0"
              && ProductCatalog.release(["3.3.0-45", "3.3.0-62", "3.1.0-9"]) == "3.3.0+")
        check("SMPP server running (container)", comp("SMPP server")?.state == .running && comp("SMPP server")?.ports == [2775])
        check("SS7 module down (exited container)", comp("SS7 module")?.state == .failed)
        check("Retries running from its jar, pid kept", comp("Retries")?.state == .running && comp("Retries")?.pids == [4100])
        check("management unit failed", comp("Management backend")?.state == .failed)
        check("routing found by its documented port", comp("Routing")?.state == .running && comp("Routing")?.via == ["port 9101"])
        check("old core folder is installed, not running", comp("SMSC core")?.state == .stopped)
        check("modules with no trace are hidden", comp("Orchestrator") == nil && comp("HTTP client") == nil)
        let infra = found.first { $0.id == "infra" }
        check("data stores listed next to the SMSC", infra?.components.map(\.name).sorted() == ["Kafka", "Redis"])
        check("hydra-report jar is not a data store, nginx is nothing", !(infra?.components.contains { $0.name.hasPrefix("Cassandra") } ?? true))
        check("no DRA on an SMSC host (no 'dra' inside 'hydra')", !found.contains { $0.id == "dra" })
        if infra?.components.map(\.name).sorted() != ["Kafka", "Redis"] { print("  infra:", infra?.components.map { "\($0.name) \($0.via)" } ?? []) }

        // DRA on systemd, plus a port-only label for links.
        let dra = ProductDetect.run(ProductEvidence.parse(dirs: ["dra", "dra/dra-core-2.1.0-9", "dra-admin"], procs: [],
                                                          units: ["acme-dra.service loaded active running Acme DRA"],
                                                          listen: ["LISTEN 0 128 *:3868 *:*", "LISTEN 0 128 *:9200 *:*"]), containers: [], catalog: cat)
        check("DRA core + backend running, version read", dra.first?.name == "DRA" && dra.first?.version == "2.1.0-9"
              && dra.first?.components.filter { $0.state == .running }.count == 2)
        var r = TelecomModel.Parsed()
        var l = TelecomLink(transport: "tcp", state: "ESTAB", recvQ: 0, sendQ: 0, local: "10.0.0.1", localPort: 3868,
                            peer: "10.0.0.9", peerPort: 40001, process: nil, proto: "Diameter")
        l.inbound = true
        r.links = [l]
        TelecomModel.label(&r, products: dra, catalog: cat)
        check("inbound Diameter link named after the DRA", r.links.first?.owner == "DRA · DRA core")

        // Restarted module → failure, and nothing at all → no products.
        let gone = ProductDetect.run(ProductEvidence.parse(dirs: ["dra"], procs: [], units: ["acme-dra.service loaded inactive dead x"], listen: []),
                                     containers: [], wasRunning: ["dra|DRA core"], catalog: cat)
        check("module that was running and stopped is down", gone.first?.components.first?.state == .failed)
        let vanished = ProductDetect.run(ProductEvidence.parse(dirs: ["smsc"], procs: [], units: [], listen: []), containers: [],
                                         wasRunning: ["smsc|Routing"], catalog: cat)
        check("container → product: SMSC module yes, kafka/redis no",
              cat.product(image: "acme/enterprise-router:3.3.0-51", name: "router")?.id == "smsc"
              && cat.product(image: "acme/kafka:4.0.0", name: "kafka") == nil
              && cat.product(image: "bitnami/redis-cluster:7.2", name: "redis-cluster-redis-node-0-1") == nil
              && cat.product(image: "acme/scylla:5.2.0", name: "scylla-node") == nil)
        check("module whose container vanished shows down", vanished.first?.components.contains { $0.name == "Routing" && $0.state == .failed } == true)
        check("unrelated server has no products", ProductDetect.run(ProductEvidence.parse(dirs: [], procs: ["10 app.jar"], units: [],
                                                                                         listen: ["LISTEN 0 1 *:5432 *:*"]), containers: [], catalog: cat).isEmpty)
        check("process tokens: only install-root paths and jars", ProductEvidence.parse(dirs: [], procs: ["7 /opt/acme/x a.jar"], units: [], listen: []).procs[7] == ["/opt/acme/x", "a.jar"])

        // Catalogue as data: no file → no products and no product probes; the example round-trips as JSON.
        let none = ProductCatalog()
        check("empty catalogue finds nothing", ProductDetect.run(smscEvidence, containers: smscContainers, catalog: none).isEmpty)
        check("empty catalogue adds no product probes", !TelecomModel.script(ports: [2775], catalog: none).contains("@@pdirs"))
        let decoded = try? JSONDecoder().decode(ProductCatalog.self, from: Data(ProductCatalog.exampleJSON.utf8))
        check("example catalogue round-trips as JSON", decoded == cat)
        let minimal = try? JSONDecoder().decode(ProductCatalog.self, from: Data(#"{"products":[{"id":"x","components":[{"name":"X","prefix":["x-app"]}]}]}"#.utf8))
        check("minimal products.json decodes with defaults", minimal?.products.first?.name == "x" && minimal?.title == "Products" && minimal?.installRoots == [])
        let bad = ProductCatalog(installRoots: ["/opt/ok", "relative", "/opt/x; rm -rf /", "/opt/$(id)"], products: cat.products)
        check("unsafe install roots never reach the script", bad.safeRoots == ["/opt/ok"]
              && !TelecomModel.script(ports: [], catalog: bad).contains("rm -rf") && !TelecomModel.script(ports: [], catalog: bad).contains("$(id)"))

        // The process filter extracts only root paths and jars, on a real awk.
        let awk = Process()
        awk.executableURL = URL(fileURLWithPath: "/usr/bin/awk")
        awk.arguments = [TelecomModel.procAwk(roots: cat.safeRoots)]
        let ai = Pipe(), ao = Pipe()
        awk.standardInput = ai; awk.standardOutput = ao; awk.standardError = FileHandle.nullDevice
        try? awk.run()
        ai.fileHandleForWriting.writeQuietly(Data("4100 java -Dpw=secret -jar /opt/acme/retry-worker/retry-worker-3.1.0-28.jar\n4200 /usr/bin/python3 x.py\n4300 java -cp app.jar Main\n".utf8))
        try? ai.fileHandleForWriting.close()
        awk.waitUntilExit()
        let awkOut = String(decoding: ao.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        check("process filter keeps root paths and jars, drops secrets", awkOut.contains("4100 /opt/acme/retry-worker/retry-worker-3.1.0-28.jar")
              && awkOut.contains("4300 app.jar") && !awkOut.contains("secret") && !awkOut.contains("4200"))
    }
}
