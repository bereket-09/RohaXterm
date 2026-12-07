import SwiftUI

/// One place the sidebar, Customers, tab strip and rail read live per-session state
/// from (connected, Docker and Telecom health), so they redraw whenever any of it
/// changes instead of reading it once.
@MainActor
final class LiveStatus: ObservableObject {
    static let shared = LiveStatus()

    struct Health: Equatable {
        var up: Int
        var total: Int
        var problems: Int
        var warnings: Int = 0
    }

    struct Entry: Equatable {
        var connected = false
        var docker: Health?
        var telecom: Health?
        /// Kubernetes pods (only while the Kubernetes panel has read them).
        var kube: Health?
        /// Known products on this server ("SMSC", "DRA"…) and how many modules are down.
        var products: [String] = []
        var productProblems = 0
    }

    @Published private(set) var sessions: [UUID: Entry] = [:]
    private var pending = false

    func entry(_ id: UUID) -> Entry? { sessions[id] }

    /// Coalesces bursts (several tabs refreshing at once) into one recompute.
    func refresh() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.pending = false
                self?.recompute()
            }
        }
    }

    private func recompute() {
        var out: [UUID: Entry] = [:]
        for tab in WindowRegistry.all.flatMap(\.tabs) {
            let id = tab.session.id
            var e = out[id] ?? Entry()
            let live = tab.status == .connected
            e.connected = e.connected || live
            if live, let d = tab.docker, d.availability == .available {
                e.docker = merge(e.docker, Health(up: d.runningCount, total: d.containers.count,
                                                  problems: d.containers.filter(\.isProblem).count))
            }
            if live, let t = tab.telecom, !t.products.isEmpty {
                let real = t.products.filter { !$0.isInfra }
                for p in real where !e.products.contains(p.name) { e.products.append(p.name) }
                e.productProblems = max(e.productProblems, t.products.reduce(0) { $0 + $1.problems })
            }
            if live, let t = tab.telecom, t.availability == .available, !(t.assocs.isEmpty && t.links.isEmpty && t.endpoints.isEmpty) {
                e.telecom = merge(e.telecom, Health(up: t.sctpUp + t.linksUp, total: t.assocs.count + t.linkCount,
                                                    problems: t.problemCount, warnings: t.warningCount))
            }
            if live, let c = tab.cloud, c.kube == .ok, !c.pods.isEmpty {
                let active = c.pods.filter { !$0.isCompleted }
                e.kube = merge(e.kube, Health(up: c.runningPods, total: active.count, problems: c.problemPods,
                                              warnings: active.filter(\.isWarning).count + c.failedCronJobs))
            }
            out[id] = e
        }
        if out != sessions { sessions = out }
    }

    /// Two tabs on the same server report the same thing; keep the larger view.
    private func merge(_ a: Health?, _ b: Health) -> Health {
        guard let a else { return b }
        return a.total >= b.total ? a : b
    }
}

/// Small Docker / Telecom health marks for session rows and tabs.
struct LiveBadges: View {
    let entry: LiveStatus.Entry?
    /// Tabs only show marks when something is wrong; lists show counts.
    var problemsOnly = false

    var body: some View {
        if let e = entry {
            HStack(spacing: 6) {
                if !e.products.isEmpty && (!problemsOnly || e.productProblems > 0) {
                    let label = e.products.count > 2 ? e.products.prefix(2).joined(separator: "·") + " +\(e.products.count - 2)" : e.products.joined(separator: "·")
                    Text(label).font(.system(size: 8.5, weight: .bold)).lineLimit(1).fixedSize()
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .foregroundStyle(e.productProblems > 0 ? Color.red : .purple)
                        .background((e.productProblems > 0 ? Color.red : Color.purple).opacity(0.14), in: Capsule())
                        .help("Products: \(e.products.joined(separator: ", "))\(e.productProblems > 0 ? " · \(e.productProblems) module(s) down" : "")")
                        .accessibilityLabel("Products \(e.products.joined(separator: ", "))\(e.productProblems > 0 ? ", \(e.productProblems) modules down" : "")")
                }
                if let d = e.docker, !problemsOnly || d.problems > 0 {
                    HStack(spacing: 2) {
                        TDSymbol(DockerWhale.symbolName, size: 9.5)
                        Text("\(d.up)").font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    }
                    .foregroundStyle(d.problems > 0 ? Color.red : .cyan)
                    .help("Docker: \(d.up) of \(d.total) running\(d.problems > 0 ? ", \(d.problems) with problems" : "")")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Docker: \(d.up) of \(d.total) running\(d.problems > 0 ? ", \(d.problems) with problems" : "")")
                }
                if let t = e.telecom, !problemsOnly || t.problems + t.warnings > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "antenna.radiowaves.left.and.right").font(.system(size: 8.5, weight: .semibold))
                        Text(t.problems > 0 ? "\(t.up)/\(t.total)" : "\(t.up)").font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    }
                    .foregroundStyle(t.problems > 0 ? Color.red : t.warnings > 0 ? .orange : .teal)
                    .help("Telecom: \(t.up) of \(t.total) associations and links up\(t.problems > 0 ? ", \(t.problems) down" : "")\(t.warnings > 0 ? ", \(t.warnings) degraded" : "")")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Telecom: \(t.up) of \(t.total) up\(t.problems > 0 ? ", \(t.problems) down" : "")")
                }
            }
        }
    }
}
