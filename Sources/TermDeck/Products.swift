import Foundation
import SwiftUI

/// Products and their modules that TermDeck should recognise on a server: install folders,
/// systemd units, Docker images and Java process arguments. The catalogue is data: it is read
/// from `~/Library/Application Support/TermDeck/products.json` (see docs/products.md and
/// `TermDeck --example-products`). Without that file the Products section stays hidden.
struct ProductCatalog: Codable, Equatable {
    struct Component: Codable, Equatable {
        var name: String
        /// Matches a path segment, jar, image or container name that starts with the token
        /// (after normalising "_" to "-" and dropping `stripImagePrefixes`).
        var prefix: [String] = []
        /// Matches a segment exactly (for short names like "dra").
        var exact: [String] = []
        /// systemd service names (without ".service").
        var units: [String] = []
        /// Ports this module listens on. Only used once the product itself has been found
        /// some other way.
        var ports: [Int] = []
        /// One line on what the module does, for the detail card.
        var role: String?
        /// A read-only shell command that checks the module's health.
        var health: String?

        init(name: String, prefix: [String] = [], exact: [String] = [], units: [String] = [], ports: [Int] = [],
             role: String? = nil, health: String? = nil) {
            self.name = name; self.prefix = prefix; self.exact = exact; self.units = units; self.ports = ports
            self.role = role; self.health = health
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            prefix = try c.decodeIfPresent([String].self, forKey: .prefix) ?? []
            exact = try c.decodeIfPresent([String].self, forKey: .exact) ?? []
            units = try c.decodeIfPresent([String].self, forKey: .units) ?? []
            ports = try c.decodeIfPresent([Int].self, forKey: .ports) ?? []
            role = try c.decodeIfPresent(String.self, forKey: .role)
            health = try c.decodeIfPresent(String.self, forKey: .health)
        }
    }

    struct Product: Codable, Equatable {
        var id: String
        var name: String
        var symbol: String = "shippingbox"
        var components: [Component]
        /// Supporting services (databases, queues): shown only next to a real product.
        var isInfra = false
        /// Folder names that mean "this product is installed here" on their own.
        var markers: [String] = []
        /// Operator notes handed to the AI Copilot with the detected state. No hosts or credentials.
        var notes: String?

        init(id: String, name: String, symbol: String = "shippingbox", components: [Component], isInfra: Bool = false,
             markers: [String] = [], notes: String? = nil) {
            self.id = id; self.name = name; self.symbol = symbol; self.components = components
            self.isInfra = isInfra; self.markers = markers; self.notes = notes
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
            symbol = try c.decodeIfPresent(String.self, forKey: .symbol) ?? "shippingbox"
            components = try c.decodeIfPresent([Component].self, forKey: .components) ?? []
            isInfra = try c.decodeIfPresent(Bool.self, forKey: .isInfra) ?? false
            markers = try c.decodeIfPresent([String].self, forKey: .markers) ?? []
            notes = try c.decodeIfPresent(String.self, forKey: .notes)
        }
    }

    /// Section heading in the Telecom panel.
    var title = "Products"
    /// Folders the products are installed under, e.g. "/opt/acme".
    var installRoots: [String] = []
    /// Image-name prefixes to ignore when matching ("enterprise-" in "acme/enterprise-smpp-server").
    var stripImagePrefixes: [String] = []
    var products: [Product] = []

    init(title: String = "Products", installRoots: [String] = [], stripImagePrefixes: [String] = [], products: [Product] = []) {
        self.title = title; self.installRoots = installRoots; self.stripImagePrefixes = stripImagePrefixes; self.products = products
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Products"
        installRoots = try c.decodeIfPresent([String].self, forKey: .installRoots) ?? []
        stripImagePrefixes = try c.decodeIfPresent([String].self, forKey: .stripImagePrefixes) ?? []
        products = try c.decodeIfPresent([Product].self, forKey: .products) ?? []
    }

    var isEmpty: Bool { products.isEmpty }

    // MARK: Loading

    static var fileURL: URL { SessionStore.supportDir.appendingPathComponent("products.json") }

    /// The user's catalogue, read once at launch (restart TermDeck after editing the file).
    static let current: ProductCatalog = load(fileURL) ?? ProductCatalog()

    static func load(_ url: URL) -> ProductCatalog? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        do { return try JSONDecoder().decode(ProductCatalog.self, from: d) }
        catch { NSLog("RohaXterm: products.json not loaded: \(error)"); return nil }
    }

    func product(id: String) -> Product? { products.first { $0.id == id } }

    /// "productID|Component name" → the component.
    func component(_ id: String) -> Component? {
        guard let bar = id.firstIndex(of: "|") else { return nil }
        return product(id: String(id[..<bar]))?.components.first { $0.name == id[id.index(after: bar)...] }
    }

    /// Every unit name above, for the server-side `systemctl` call.
    var unitPatterns: [String] {
        Array(Set(products.flatMap { $0.components.flatMap(\.units) })).filter(Self.isSafeToken).sorted()
    }

    /// Install roots that are safe to put in a shell script (absolute, plain characters).
    var safeRoots: [String] {
        installRoots.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
            .filter { $0.hasPrefix("/") && $0.count > 1 && $0.allSatisfy { $0.isLetter || $0.isNumber || "/._-".contains($0) } }
    }

    static func isSafeToken(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isLetter || $0.isNumber || "._@-".contains($0) }
    }

    // MARK: Matching

    func normalise(_ s: String) -> String {
        var t = s.lowercased().replacingOccurrences(of: "_", with: "-")
        for p in stripImagePrefixes.map({ $0.lowercased() }) where !p.isEmpty && t.hasPrefix(p) { t.removeFirst(p.count) }
        return t
    }

    /// Splits a path, image ("repo/name:tag") or jar into comparable segments.
    func segments(_ s: String) -> [String] {
        s.split(whereSeparator: { $0 == "/" || $0 == ":" || $0 == " " || $0 == "=" }).map { normalise(String($0)) }
    }

    func matches(_ seg: String, _ c: Component) -> Bool {
        if c.exact.contains(where: { $0.lowercased() == seg }) { return true }
        return c.prefix.map { $0.lowercased() }.contains { t in
            seg == t || seg.hasPrefix(t + "-") || seg.hasPrefix(t + ".") || seg.hasPrefix(t + "_")
        }
    }

    /// One version for a product whose modules carry their own build numbers:
    /// ["3.3.0-45", "3.3.0-62"] → "3.3.0"; a single build stays as it is; mixed releases → the most common.
    static func release(_ vs: [String]) -> String? {
        guard !vs.isEmpty else { return nil }
        let uniq = Array(Set(vs))
        if uniq.count == 1 { return uniq[0] }
        func base(_ v: String) -> String { v.split(separator: "-").first.map(String.init) ?? v }
        let bases = Set(uniq.map(base))
        if bases.count == 1 { return bases.first }
        let counts = Dictionary(grouping: vs.map(base), by: { $0 }).mapValues(\.count)
        return counts.max { a, b in a.value != b.value ? a.value < b.value : a.key > b.key }.map { "\($0.key)+" }
    }

    /// The product a container belongs to (data stores excluded), from its image or name.
    func product(image: String, name: String) -> Product? {
        let segs = segments(image) + [normalise(name)]
        return products.first { p in
            !p.isInfra && p.components.contains { c in segs.contains { matches($0, c) } }
        }
    }

    /// "core-7.5.0-287" → "7.5.0-287"; "acme/smpp-server:3.1.0-39" → "3.1.0-39".
    static func version(in s: String) -> String? {
        if let colon = s.lastIndex(of: ":"), s.contains("/") {
            let tag = String(s[s.index(after: colon)...])
            if tag.first?.isNumber == true || tag.hasPrefix("dev-") { return tag }
        }
        if let r = s.range(of: #"-([0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?)"#, options: .regularExpression) {
            return String(s[r].dropFirst())
        }
        return nil
    }
}

// MARK: - What the server reported

struct ProductEvidence: Equatable {
    /// Folder paths under the install roots (relative, up to 4 levels).
    var dirs: [String] = []
    /// Product processes: pid → path/jar tokens pulled from the command line on the server.
    var procs: [Int: [String]] = [:]
    /// systemd: unit → ActiveState (active, failed, inactive, activating…).
    var units: [String: String] = [:]
    /// TCP ports something listens on (no process info needed).
    var listening: Set<Int> = []

    var isEmpty: Bool { dirs.isEmpty && procs.isEmpty && units.isEmpty }

    static func parse(dirs: [String], procs: [String], units: [String], listen: [String]) -> ProductEvidence {
        var e = ProductEvidence()
        e.dirs = dirs.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(600).map { String($0.prefix(200)) }
        for l in procs {
            let f = l.split(separator: " ").map(String.init)
            guard let pid = f.first.flatMap(Int.init), f.count > 1 else { continue }
            e.procs[pid] = f.dropFirst().prefix(8).map { String($0.prefix(200)) }
        }
        for l in units {
            // "dra.service loaded active running Description…"
            let f = l.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard f.count >= 3, f[0].hasSuffix(".service") else { continue }
            e.units[String(f[0].dropLast(8))] = f[2]
        }
        for l in listen {
            // ss -Htln: "LISTEN 0 128 0.0.0.0:2776 0.0.0.0:*"
            let f = l.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 4, let p = f[3].split(separator: ":").last.flatMap({ Int($0) }) else { continue }
            e.listening.insert(p)
        }
        return e
    }
}

/// Minimal view of a container, so detection stays testable without Docker types.
struct ProductContainer: Equatable {
    var name: String
    var image: String
    var running: Bool
    var problem: Bool
    var status = ""          // "Up 2 weeks (healthy)"
    var ports = ""           // "0.0.0.0:81->80/tcp"
    var cpu: String?
    var mem: String?
    var memPerc: String?
}

struct DetectedComponent: Identifiable, Equatable {
    enum State: Equatable { case running, stopped, failed }
    var id: String
    var name: String
    var state: State
    /// Ports from the catalogue that are listening now.
    var ports: [Int]
    /// "systemd dra", "container smpp-server", "pid 1234", "folder"
    var via: [String]
    var pids: [Int]
    /// The containers and systemd units behind this module, for the detail card.
    var containers: [ProductContainer] = []
    var units: [String: String] = [:]
}

struct DetectedProduct: Identifiable, Equatable {
    var id: String
    var name: String
    var symbol: String
    var version: String?
    var components: [DetectedComponent]
    var isInfra: Bool

    var up: Int { components.filter { $0.state == .running }.count }
    var problems: Int { components.filter { $0.state == .failed }.count }
}

enum ProductDetect {
    static func run(_ e: ProductEvidence, containers: [ProductContainer], wasRunning: Set<String> = [],
                    catalog cat: ProductCatalog = .current) -> [DetectedProduct] {
        var out: [DetectedProduct] = []
        for p in cat.products {
            var comps: [DetectedComponent] = []
            var liveVers: [String] = [], instVers: [String] = []
            for c in p.components {
                let id = "\(p.id)|\(c.name)"
                var via: [String] = [], pids: [Int] = []
                var installed = false, running = false, failed = false
                for d in e.dirs where cat.segments(d).contains(where: { cat.matches($0, c) }) {
                    installed = true
                    if !p.isInfra, let v = ProductCatalog.version(in: d) { instVers.append(v) }
                }
                if installed { via.append("folder") }
                for (pid, toks) in e.procs.sorted(by: { $0.key < $1.key })
                where toks.contains(where: { cat.segments($0).contains { cat.matches($0, c) } }) {
                    running = true; pids.append(pid)
                    if !p.isInfra, let v = toks.lazy.compactMap(ProductCatalog.version(in:)).first { liveVers.append(v) }
                }
                if !pids.isEmpty { via.append(pids.count == 1 ? "pid \(pids[0])" : "\(pids.count) processes") }
                var unitStates: [String: String] = [:], matched: [ProductContainer] = []
                for u in c.units {
                    guard let s = e.units[u] else { continue }
                    unitStates[u] = s
                    via.append("systemd \(u)")
                    installed = true
                    if s == "active" || s == "activating" || s == "reloading" { running = true }
                    if s == "failed" { failed = true }
                }
                for k in containers where cat.segments(k.image).contains(where: { cat.matches($0, c) })
                    || cat.matches(cat.normalise(k.name), c) {
                    installed = true
                    matched.append(k)
                    via.append("container \(k.name)")
                    if k.running { running = true }
                    if k.problem { failed = true }
                    if !p.isInfra, let v = ProductCatalog.version(in: k.image) { if k.running { liveVers.append(v) } else { instVers.append(v) } }
                }
                let ports = c.ports.filter { e.listening.contains($0) }
                comps.append(DetectedComponent(id: id, name: c.name,
                                               state: failed && !running ? .failed : running ? .running : .stopped,
                                               ports: ports, via: via, pids: pids, containers: matched, units: unitStates))
                if !installed && !running { comps[comps.count - 1].via = [] }
            }
            // A product is present only on real evidence (folder, unit, container, process).
            let present = comps.filter { !$0.via.isEmpty }
            let marked = !p.markers.isEmpty && e.dirs.contains { d in
                cat.segments(d).first.map { p.markers.contains($0) } ?? false
            }
            guard !present.isEmpty || marked || comps.contains(where: { wasRunning.contains($0.id) }) else { continue }
            // Listening on a documented port counts as running once the product is known.
            var shown = present.map { c -> DetectedComponent in
                var c = c
                if c.state == .stopped && !c.ports.isEmpty { c.state = .running; c.via.append("port \(c.ports[0])") }
                // Was running earlier this session and isn't now: that's a failure, not "installed".
                if c.state == .stopped && wasRunning.contains(c.id) { c.state = .failed }
                return c
            }
            // Port-only modules of a known product (e.g. SMPP server in a container we can't see),
            // and modules that ran earlier this session but have vanished entirely.
            for c in comps where c.via.isEmpty {
                var c = c
                if !c.ports.isEmpty && !p.isInfra { c.state = .running; c.via = ["port \(c.ports[0])"]; shown.append(c) }
                else if wasRunning.contains(c.id) { c.state = .failed; c.via = ["gone since last check"]; shown.append(c) }
            }
            out.append(DetectedProduct(id: p.id, name: p.name, symbol: p.symbol, version: ProductCatalog.release(liveVers.isEmpty ? instVers : liveVers),
                                       components: shown, isInfra: p.isInfra))
        }
        // Data stores only matter next to a product.
        if !out.contains(where: { !$0.isInfra }) { return [] }
        return out
    }

    /// Who owns a local port, for labelling links: "SMSC · SMPP server".
    static func owners(_ products: [DetectedProduct], catalog cat: ProductCatalog = .current) -> [Int: String] {
        var m: [Int: String] = [:]
        for p in products {
            for c in p.components {
                let comp = cat.product(id: p.id)?.components.first { $0.name == c.name }
                for port in comp?.ports ?? [] where m[port] == nil { m[port] = "\(p.name) · \(c.name)" }
            }
        }
        return m
    }

    /// pid → "SMSC · SMPP server", for links whose process we can see.
    static func pidOwners(_ products: [DetectedProduct]) -> [Int: String] {
        var m: [Int: String] = [:]
        for p in products { for c in p.components { for pid in c.pids { m[pid] = "\(p.name) · \(c.name)" } } }
        return m
    }
}

// MARK: - View

/// "SMSC" tag on a link row; the module name is in the tooltip.
struct OwnerTag: View {
    let owner: String
    var body: some View {
        Text(owner.components(separatedBy: " · ").first ?? owner)
            .font(.system(size: 8.5, weight: .bold)).foregroundStyle(.purple)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(Color.purple.opacity(0.14), in: Capsule())
            .lineLimit(1).fixedSize()
            .help(owner)
    }
}

/// What a module row or card can do. All read-only; commands go to the terminal or clipboard.
enum ModuleAction {
    case logs(DetectedComponent)
    case connections(DetectedComponent)
    case status(DetectedComponent)
    case health(String)
    case ask(DetectedProduct, DetectedComponent)
    case copy(String)
}

struct ProductsSection: View {
    let products: [DetectedProduct]
    let links: [TelecomLink]
    let assocs: [SCTPAssoc]
    @Binding var open: Set<String>
    @Binding var expanded: Set<String>
    let act: (ModuleAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(ProductCatalog.current.title.uppercased()).font(.system(size: 9.5, weight: .semibold)).tracking(0.6)
                Spacer()
                Text("click a module for details").font(.system(size: 9)).foregroundStyle(.quaternary)
            }
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 3)
            ForEach(products) { p in
                // Products start open, data stores folded; a click flips that.
                let isOpen = open.contains(p.id) != (!p.isInfra || p.problems > 0)
                header(p, isOpen)
                if isOpen {
                    ForEach(p.components) { c in
                        let mine = links.filter { $0.owner == "\(p.name) · \(c.name)" }
                        let sctp = assocs.filter { $0.owner == "\(p.name) · \(c.name)" }
                        let isExp = expanded.contains(c.id)
                        ComponentRow(c: c, linkCount: mine.filter { !$0.isListener }.count + sctp.count, expanded: isExp)
                            .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { if isExp { expanded.remove(c.id) } else { expanded.insert(c.id) } } }
                            .contextMenu { menu(p, c) }
                        if isExp {
                            ComponentDetail(product: p, c: c, links: mine, assocs: sctp, act: act)
                                .transition(.opacity)
                        }
                    }
                }
            }
        }
        .padding(.bottom, 4)
    }

    private func header(_ p: DetectedProduct, _ isOpen: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isOpen ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold))
                .foregroundStyle(.tertiary).frame(width: 10)
            Image(systemName: p.symbol).font(.system(size: 10.5)).frame(width: 14)
                .foregroundStyle(p.problems > 0 ? Color.red : p.isInfra ? .indigo : .purple)
            Text(p.name).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
            if let v = p.version {
                Text(verbatim: v).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if let up = p.uptime {
                Text(up).font(.system(size: 9.5)).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
            }
            Text(verbatim: "\(p.up)/\(p.components.count)").font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(p.problems > 0 ? Color.red : p.up == p.components.count ? .green.opacity(0.9) : .secondary)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background((p.problems > 0 ? Color.red : p.up == p.components.count ? Color.green : Color.primary).opacity(0.1), in: Capsule())
                .fixedSize()
        }
        .padding(.horizontal, 10).frame(height: 26)
        .contentShape(Rectangle())
        .onTapGesture { if open.contains(p.id) { open.remove(p.id) } else { open.insert(p.id) } }
        .help("\(p.name)\(p.version.map { " \($0)" } ?? ""): \(p.up) of \(p.components.count) modules running\(p.problems > 0 ? ", \(p.problems) stopped or failed" : "")\(p.uptime.map { "\nUp \($0)" } ?? "")")
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
    }

    @ViewBuilder private func menu(_ p: DetectedProduct, _ c: DetectedComponent) -> some View {
        Button(expanded.contains(c.id) ? "Hide Details" : "Show Details") {
            if expanded.contains(c.id) { expanded.remove(c.id) } else { expanded.insert(c.id) }
        }
        Divider()
        if !c.containers.isEmpty || !c.units.isEmpty { Button("Follow Logs in Terminal") { act(.logs(c)) } }
        if !c.containers.isEmpty || !c.units.isEmpty || !c.pids.isEmpty { Button("Status in Terminal") { act(.status(c)) } }
        if !c.ports.isEmpty { Button("Connections in Terminal (ss)") { act(.connections(c)) } }
        if let h = ProductCatalog.current.component(c.id)?.health { Button("Run Health Check") { act(.health(h)) } }
        Divider()
        Button("Ask AI About \(c.name)…") { act(.ask(p, c)) }
        Button("Copy Summary") { act(.copy(ComponentDetail.summary(p, c))) }
    }
}

extension DetectedProduct {
    /// "2 weeks" from the containers' "Up 2 weeks" status, when they agree.
    var uptime: String? {
        let ups = components.flatMap(\.containers).filter(\.running).compactMap { $0.uptime }
        guard !ups.isEmpty else { return nil }
        let counts = Dictionary(grouping: ups, by: { $0 }).mapValues(\.count)
        return counts.max { $0.value < $1.value }?.key
    }
}

extension ProductContainer {
    var uptime: String? {
        guard status.hasPrefix("Up ") else { return nil }
        return String(status.dropFirst(3).split(separator: "(").first ?? "").trimmingCharacters(in: .whitespaces)
    }
    var health: String? {
        for h in ["unhealthy", "healthy", "health: starting"] where status.contains(h) { return h }
        return nil
    }
    var tag: String? {
        guard let i = image.lastIndex(of: ":"), !image[i...].contains("/") else { return nil }
        return String(image[image.index(after: i)...])
    }
}

struct ComponentRow: View {
    let c: DetectedComponent
    var linkCount = 0
    var expanded = false
    @State private var hover = false

    var color: Color { c.state == .failed ? .red : c.state == .running ? .green : .secondary.opacity(0.6) }

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
                .shadow(color: c.state == .running ? color.opacity(0.6) : .clear, radius: 2)
            Text(c.name).font(.system(size: 11.5, weight: expanded ? .semibold : .regular))
                .foregroundStyle(c.state == .stopped ? .secondary : .primary).lineLimit(1)
            if c.state != .running {
                Text(c.state == .failed ? "down" : "not running").font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(c.state == .failed ? Color.red : .secondary)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background((c.state == .failed ? Color.red : Color.primary).opacity(0.1), in: Capsule()).fixedSize()
            }
            if let h = c.containers.first?.health, h != "healthy" {
                Text(h).font(.system(size: 8.5, weight: .semibold)).foregroundStyle(.orange)
                    .padding(.horizontal, 4).padding(.vertical, 1).background(Color.orange.opacity(0.12), in: Capsule()).fixedSize()
            } else if c.containers.first?.health == "healthy" {
                Image(systemName: "heart.fill").font(.system(size: 8)).foregroundStyle(.green.opacity(0.8)).help("Docker healthcheck: healthy")
            }
            Spacer(minLength: 4)
            if linkCount > 0 {
                Text(verbatim: "\(linkCount)").font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4).padding(.vertical, 1).background(Color.primary.opacity(0.07), in: Capsule())
                    .help("\(linkCount) live connections")
            }
            if !c.ports.isEmpty {
                Text(verbatim: c.ports.map { ":\($0)" }.joined(separator: " ")).font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary).lineLimit(1)
            }
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.quaternary)
                .rotationEffect(.degrees(expanded ? 90 : 0)).opacity(hover || expanded ? 1 : 0)
        }
        .padding(.leading, 30).padding(.trailing, 10).frame(minHeight: 22)
        .background(expanded ? Color.purple.opacity(0.07) : hover ? DS.hover : .clear)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .help(tooltip)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(expanded ? "Hide details" : "Show details")
    }

    private var tooltip: String {
        var l = ["\(c.name): \(c.state == .running ? "running" : c.state == .failed ? "down" : "installed, not running")"]
        if let k = c.containers.first {
            l.append("Container \(k.name) · \(k.status)")
            if let cpu = k.cpu { l.append("CPU \(cpu)\(k.memPerc.map { " · memory \($0)" } ?? "")") }
        }
        for (u, st) in c.units { l.append("systemd \(u): \(st)") }
        if !c.pids.isEmpty { l.append("pid " + c.pids.map(String.init).joined(separator: ", ")) }
        if linkCount > 0 { l.append("\(linkCount) live connections") }
        l.append("Click for details · right-click for actions")
        return l.joined(separator: "\n")
    }
}

/// The card under a module row: what it is, where it runs, how it's doing, who it talks to.
struct ComponentDetail: View {
    let product: DetectedProduct
    let c: DetectedComponent
    let links: [TelecomLink]
    let assocs: [SCTPAssoc]
    let act: (ModuleAction) -> Void

    static func summary(_ p: DetectedProduct, _ c: DetectedComponent) -> String {
        var l = ["\(p.name)\(p.version.map { " \($0)" } ?? "") · \(c.name): \(c.state == .running ? "running" : c.state == .failed ? "DOWN" : "not running")"]
        for k in c.containers { l.append("container \(k.name) (\(k.image)) \(k.status)\(k.cpu.map { " cpu \($0)" } ?? "")\(k.memPerc.map { " mem \($0)" } ?? "")") }
        for (u, st) in c.units { l.append("systemd \(u): \(st)") }
        if !c.ports.isEmpty { l.append("listening " + c.ports.map { ":\($0)" }.joined(separator: " ")) }
        return l.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let role = ProductCatalog.current.component(c.id)?.role {
                Text(role).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(c.containers.enumerated()), id: \.offset) { _, k in containerFacts(k) }
            if !c.units.isEmpty || !c.pids.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(c.units.sorted(by: { $0.key < $1.key }), id: \.key) { u, st in
                        fact("gearshape", "systemd", "\(u).service · \(st)", st == "failed" ? .red : st == "active" ? .green : .secondary)
                    }
                    if !c.pids.isEmpty { fact("cpu", "process", "pid " + c.pids.map(String.init).joined(separator: ", "), .secondary) }
                }
            }
            if !c.ports.isEmpty { fact("dot.radiowaves.left.and.right", "listening", c.ports.map { ":\($0)" }.joined(separator: "  "), .secondary) }
            if !links.isEmpty || !assocs.isEmpty { peers }
            actions
        }
        .padding(.leading, 30).padding(.trailing, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7).fill(Color.purple.opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.purple.opacity(0.15), lineWidth: 0.5))
                .padding(.leading, 22).padding(.trailing, 6)
        )
        .padding(.bottom, 4)
    }

    private func containerFacts(_ k: ProductContainer) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            fact("shippingbox", "container", k.name, k.problem ? .red : k.running ? .green : .secondary)
            fact("tag", "image", k.tag.map { "\(shortImage(k.image)) · \($0)" } ?? shortImage(k.image), .secondary)
            if !k.status.isEmpty { fact("clock", "status", k.status, k.health == "unhealthy" ? .orange : .secondary) }
            if k.cpu != nil || k.memPerc != nil {
                HStack(spacing: 10) {
                    if let cpu = k.cpu { meter("CPU", cpu) }
                    if let m = k.memPerc { meter("MEM", m, detail: k.mem) }
                }
                .padding(.leading, 20)
            }
            if !k.ports.isEmpty { fact("arrow.left.arrow.right", "published", k.ports, .secondary) }
        }
    }

    private var peers: some View {
        let buckets = Dictionary(grouping: links.filter { !$0.isListener }, by: \.peer)
            .map { ($0.key, $0.value) }.sorted { $0.1.count > $1.1.count }
        let shown = buckets.prefix(5)
        return VStack(alignment: .leading, spacing: 3) {
            Text("Live connections").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.tertiary)
            ForEach(assocs.prefix(5)) { a in
                HStack(spacing: 5) {
                    Circle().fill(a.isProblem ? Color.red : a.isWarning ? .orange : .green).frame(width: 5, height: 5)
                    Text(verbatim: "\(a.peer):\(a.remotePort)").font(.system(size: 10.5, design: .monospaced)).lineLimit(1)
                    Text("SCTP \(a.stateName)").font(.system(size: 9.5)).foregroundStyle(.tertiary)
                }
            }
            ForEach(Array(shown), id: \.0) { peer, ls in
                let up = ls.filter { $0.state == "ESTAB" }.count
                HStack(spacing: 5) {
                    Circle().fill(ls.contains(where: \.isProblem) ? Color.red : up == ls.count ? .green : .orange).frame(width: 5, height: 5)
                    Text(verbatim: peer).font(.system(size: 10.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: ls.count > 1 ? "×\(ls.count)" : "").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary)
                    Spacer(minLength: 2)
                    Text(ls.first?.inbound == true ? "in" : "out").font(.system(size: 9.5)).foregroundStyle(.tertiary)
                }
            }
            if buckets.count > 5 {
                Text("+\(buckets.count - 5) more peers").font(.system(size: 9.5)).foregroundStyle(.tertiary)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            if !c.containers.isEmpty || !c.units.isEmpty { button("Logs", "text.alignleft") { act(.logs(c)) } }
            if !c.ports.isEmpty { button("Connections", "point.3.connected.trianglepath.dotted") { act(.connections(c)) } }
            if let h = ProductCatalog.current.component(c.id)?.health { button("Health", "stethoscope") { act(.health(h)) } }
            button("Ask AI", "sparkles") { act(.ask(product, c)) }
        }
        .padding(.top, 2)
    }

    private func button(_ title: String, _ icon: String, _ f: @escaping () -> Void) -> some View {
        Button(action: f) {
            Label(title, systemImage: icon).font(.system(size: 10, weight: .medium)).labelStyle(TightLabel())
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Color.primary.opacity(0.07), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(title == "Ask AI" ? "Open the AI Copilot with this module's state attached" : "Runs a read-only command in this tab's terminal")
    }

    private func fact(_ icon: String, _ k: String, _ v: String, _ tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon).font(.system(size: 9)).foregroundStyle(tint == .secondary ? Color.secondary.opacity(0.7) : tint).frame(width: 14)
            Text(k).font(.system(size: 9.5)).foregroundStyle(.tertiary).frame(width: 58, alignment: .leading)
            Text(verbatim: v).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.primary.opacity(0.85))
                .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
        }
    }

    private func meter(_ label: String, _ value: String, detail: String? = nil) -> some View {
        let pct = min(100, max(0, Double(value.replacingOccurrences(of: "%", with: "")) ?? 0))
        let tint: Color = pct > 85 ? .red : pct > 60 ? .orange : .green
        return HStack(spacing: 4) {
            Text(label).font(.system(size: 8.5, weight: .semibold)).foregroundStyle(.tertiary)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08)).frame(width: 44, height: 4)
                Capsule().fill(tint).frame(width: max(2, 44 * pct / 100), height: 4)
            }
            Text(verbatim: value).font(.system(size: 9.5).monospacedDigit()).foregroundStyle(.secondary)
        }
        .help(detail.map { "\(label) \(value) · \($0)" } ?? "\(label) \(value)")
    }

    private func shortImage(_ i: String) -> String {
        let noTag = i.lastIndex(of: ":").map { i[..<$0].contains("/") || !i[$0...].contains("/") ? String(i[..<$0]) : i } ?? i
        return noTag.split(separator: "/").last.map(String.init) ?? noTag
    }
}
