import Foundation
import SwiftUI

// MARK: - Model

struct ServerStats: Equatable {
    var hostname = ""
    var ip = ""
    var os = ""
    var uptime: TimeInterval?
    var load: (Double, Double, Double)?
    var cpuPercent: Double?
    var cores: Int?
    var memTotal: Double?      // bytes
    var memUsed: Double?
    var swapTotal: Double?
    var swapUsed: Double?
    var diskTotal: Double?
    var diskUsed: Double?
    var diskPercent: Double?
    var rxPerSec: Double?
    var txPerSec: Double?
    var users: Int?
    var latencyMs: Double?

    static func == (a: ServerStats, b: ServerStats) -> Bool {
        a.hostname == b.hostname && a.ip == b.ip && a.os == b.os && a.uptime == b.uptime
            && a.load?.0 == b.load?.0 && a.cpuPercent == b.cpuPercent && a.memUsed == b.memUsed
            && a.diskPercent == b.diskPercent && a.rxPerSec == b.rxPerSec && a.txPerSec == b.txPerSec
            && a.users == b.users && a.latencyMs == b.latencyMs
    }
}

@MainActor
final class ServerStatsModel: ObservableObject {
    @Published var stats: ServerStats? {
        didSet { if let st = stats { HostFacts.shared.update(session.id, st) } }
    }
    @Published var available = false

    private let session: Session
    private var task: Task<Void, Never>?
    private var prevCPU: (total: Double, idle: Double)?
    private var prevNet: (rx: Double, tx: Double, at: Date)?

    init(session: Session) { self.session = session }

    deinit { task?.cancel() }

    func start() {
        guard task == nil else { return }
        let session = self.session
        task = Task { [weak self] in
            while !Task.isCancelled {
                let began = Date()
                let result = await Self.probe(session)
                if Task.isCancelled { break }
                guard let self else { return }
                if let (raw, latency) = result {
                    self.apply(raw, latency: latency, at: began)
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        prevCPU = nil
        prevNet = nil
    }

    // MARK: Probe

    private nonisolated static let script = """
    echo "@@host"; hostname 2>/dev/null
    echo "@@os"; (. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") || uname -sr 2>/dev/null
    echo "@@uptime"; cat /proc/uptime 2>/dev/null
    echo "@@load"; cat /proc/loadavg 2>/dev/null
    echo "@@stat"; head -n 1 /proc/stat 2>/dev/null
    echo "@@nproc"; nproc 2>/dev/null
    echo "@@mem"; grep -E '^(MemTotal|MemAvailable|SwapTotal|SwapFree):' /proc/meminfo 2>/dev/null
    echo "@@df"; df -Pk / 2>/dev/null | tail -n 1
    echo "@@net"; cat /proc/net/dev 2>/dev/null
    echo "@@who"; who 2>/dev/null | wc -l
    echo "@@ip"; (hostname -I 2>/dev/null | awk '{print $1}') || true
    echo "@@end"
    """

    private nonisolated static func probe(_ session: Session) async -> (String, Double)? {
        await withCheckedContinuation { (cont: CheckedContinuation<(String, Double)?, Never>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: SSHCommand.ssh)
            p.arguments = SSHCommand.muxExecArgs(session)
            p.environment = SSHCommand.muxEnvironment()
            let out = Pipe(), inp = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.standardInput = inp
            let data = LockedData()
            let group = DispatchGroup()
            group.enter()
            out.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; group.leave() } else { data.append(d) }
            }
            let started = Date()
            p.terminationHandler = { proc in
                group.notify(queue: .global()) {
                    let ms = Date().timeIntervalSince(started) * 1000
                    let text = String(decoding: data.value, as: UTF8.self)
                    if proc.terminationStatus == 0, text.contains("@@end") {
                        cont.resume(returning: (text, ms))
                    } else {
                        cont.resume(returning: nil)
                    }
                }
            }
            do {
                try p.run()
                inp.fileHandleForWriting.writeQuietly(Data((script + "\n").utf8))
                try? inp.fileHandleForWriting.close()
                DispatchQueue.global().asyncAfter(deadline: .now() + 10) { if p.isRunning { p.terminate() } }
            } catch {
                out.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: nil)
            }
        }
    }

    // MARK: Parse

    private func apply(_ raw: String, latency: Double, at: Date) {
        var sections: [String: [String]] = [:]
        var cur: String?
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("@@") { cur = String(line.dropFirst(2)); sections[cur!] = []; continue }
            if let c = cur { sections[c, default: []].append(String(line)) }
        }
        func first(_ k: String) -> String { (sections[k]?.first ?? "").trimmingCharacters(in: .whitespaces) }
        func nums(_ s: String) -> [Double] { s.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Double($0) } }

        var s = ServerStats()
        s.hostname = first("host")
        s.os = first("os")
        s.ip = first("ip")
        s.uptime = nums(first("uptime")).first
        let l = nums(first("load"))
        if l.count >= 3 { s.load = (l[0], l[1], l[2]) }
        s.cores = Int(first("nproc"))
        s.users = Int(first("who"))
        s.latencyMs = latency

        // CPU
        let cpu = first("stat").split(separator: " ").dropFirst().compactMap { Double($0) }
        if cpu.count >= 5 {
            let total = cpu.prefix(8).reduce(0, +)
            let idle = cpu[3] + cpu[4]
            if let p = prevCPU, total > p.total {
                s.cpuPercent = max(0, min(100, (1 - (idle - p.idle) / (total - p.total)) * 100))
            }
            prevCPU = (total, idle)
        }

        // Memory (kB)
        var mem: [String: Double] = [:]
        for line in sections["mem"] ?? [] {
            let parts = line.split(separator: ":")
            if parts.count == 2, let v = Double(parts[1].split(separator: " ").first ?? "") { mem[String(parts[0])] = v * 1024 }
        }
        if let t = mem["MemTotal"], let a = mem["MemAvailable"] { s.memTotal = t; s.memUsed = t - a }
        if let t = mem["SwapTotal"], let f = mem["SwapFree"], t > 0 { s.swapTotal = t; s.swapUsed = t - f }

        // Disk
        let df = first("df").split(separator: " ").map(String.init)
        if df.count >= 5, let t = Double(df[1]), let u = Double(df[2]) {
            s.diskTotal = t * 1024; s.diskUsed = u * 1024
            s.diskPercent = Double(df[4].replacingOccurrences(of: "%", with: "")) ?? (t > 0 ? u / t * 100 : nil)
        }

        // Network
        var rx = 0.0, tx = 0.0, seen = false
        for line in sections["net"] ?? [] {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let iface = line[..<colon].trimmingCharacters(in: .whitespaces)
            if iface == "lo" { continue }
            let f = line[line.index(after: colon)...].split(separator: " ").compactMap { Double($0) }
            if f.count >= 9 { rx += f[0]; tx += f[8]; seen = true }
        }
        if seen {
            if let p = prevNet {
                let dt = at.timeIntervalSince(p.at)
                if dt > 0.2, rx >= p.rx, tx >= p.tx {
                    s.rxPerSec = (rx - p.rx) / dt
                    s.txPerSec = (tx - p.tx) / dt
                }
            }
            prevNet = (rx, tx, at)
        }

        if !available { available = true }
        stats = s
    }
}

// MARK: - View

struct ServerInfoBar: View {
    @ObservedObject var model: ServerStatsModel

    var body: some View {
        HStack(spacing: 0) {
            if let s = model.stats {
                ViewThatFits(in: .horizontal) {
                    items(s, level: 3)
                    items(s, level: 2)
                    items(s, level: 1)
                    items(s, level: 0)
                }
                .padding(.horizontal, 10)
            } else {
                Image(systemName: "waveform.path.ecg").font(.system(size: 10)).foregroundStyle(.tertiary)
                Text("Waiting for connection…")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
                    .padding(.leading, 6)
                    .padding(.horizontal, 10)
            }
            Spacer(minLength: 0)
        }
        .frame(height: DS.statusHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.chrome)
        .overlay(alignment: .top) { Rectangle().fill(DS.hairline).frame(height: 1) }
        .clipped()
    }

    /// level 0 = essentials only … 3 = everything.
    @ViewBuilder
    private func items(_ s: ServerStats, level: Int) -> some View {
        let parts = Self.build(s, level: level)
        HStack(spacing: 0) {
            ForEach(Array(parts.enumerated()), id: \.offset) { i, p in
                if i > 0 { Rectangle().fill(DS.hairline).frame(width: 1, height: 12).padding(.horizontal, 9) }
                p
            }
        }
        .fixedSize()
    }

    private static func build(_ s: ServerStats, level: Int) -> [AnyView] {
        var v: [AnyView] = []
        if !s.hostname.isEmpty {
            v.append(cell("server.rack", s.hostname + (level >= 2 && !s.ip.isEmpty ? "  \(s.ip)" : "")))
        }
        if level >= 3, !s.os.isEmpty { v.append(cell("shippingbox", s.os)) }
        if let c = s.cpuPercent { v.append(meter("cpu", String(format: "%.0f%%", c), c / 100)) }
        if let t = s.memTotal, let u = s.memUsed, t > 0 {
            v.append(meter("memorychip", "\(bytes(u))/\(bytes(t))", u / t))
        }
        if let p = s.diskPercent {
            let txt = (level >= 2 ? "/ " : "") + String(format: "%.0f%%", p)
            v.append(meter("internaldrive", txt, p / 100))
        }
        if level >= 1, let rx = s.rxPerSec, let tx = s.txPerSec {
            v.append(cell("arrow.up.arrow.down", "↓\(bytes(rx))/s ↑\(bytes(tx))/s"))
        }
        if level >= 2, let l = s.load { v.append(cell("gauge.with.dots.needle.33percent", String(format: "%.2f %.2f %.2f", l.0, l.1, l.2))) }
        if level >= 1, let u = s.uptime { v.append(cell("clock", uptimeText(u))) }
        if level >= 3, let n = s.users { v.append(cell("person.2", "\(n)")) }
        if level >= 1, let ms = s.latencyMs { v.append(cell("bolt.horizontal", String(format: "%.0f ms", ms))) }
        return v
    }

    private static func cell(_ symbol: String, _ text: String) -> AnyView {
        AnyView(HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(text).font(.system(size: 11, design: .monospaced)).monospacedDigit()
                .foregroundStyle(.primary.opacity(0.85)).lineLimit(1)
        })
    }

    private static func meter(_ symbol: String, _ text: String, _ f: Double) -> AnyView {
        AnyView(HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(.secondary)
            MeterBar(fraction: f, width: 34)
            Text(text).font(.system(size: 11, design: .monospaced)).monospacedDigit()
                .foregroundStyle(.primary.opacity(0.85)).lineLimit(1)
        })
    }

    private static func bytes(_ b: Double) -> String {
        let units = ["B", "K", "M", "G", "T"]
        var v = b, i = 0
        while v >= 1024, i < units.count - 1 { v /= 1024; i += 1 }
        return i <= 1 ? String(format: "%.0f%@", v, units[i]) : String(format: "%.1f%@", v, units[i])
    }

    private static func uptimeText(_ t: TimeInterval) -> String {
        let m = Int(t) / 60, h = m / 60, d = h / 24
        if d > 0 { return "\(d)d \(h % 24)h" }
        if h > 0 { return "\(h)h \(m % 60)m" }
        return "\(m)m"
    }
}
