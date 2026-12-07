import Foundation

/// Local commands around a session: `before` runs on this Mac before connecting (a non-zero
/// exit cancels the connection, e.g. "VPN not up"), `after` runs when the tab disconnects
/// or closes. They get TERMDECK_SESSION, TERMDECK_HOST, TERMDECK_USER, TERMDECK_PORT and
/// TERMDECK_KIND in the environment.
struct SessionHooks: Codable, Hashable {
    var before = ""
    var after = ""
    /// Seconds the before-hook may take.
    var timeout = 60

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        before = try c.decodeIfPresent(String.self, forKey: .before) ?? ""
        after = try c.decodeIfPresent(String.self, forKey: .after) ?? ""
        timeout = try c.decodeIfPresent(Int.self, forKey: .timeout) ?? 60
    }

    var isEmpty: Bool { before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

enum HookRunner {
    struct Result { let status: Int32?; let output: String }

    static func environment(for s: Session, event: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("TERMDECK_") { env.removeValue(forKey: k) }
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        env["TERMDECK_SESSION"] = s.name
        env["TERMDECK_HOST"] = s.host
        env["TERMDECK_USER"] = s.username
        env["TERMDECK_PORT"] = String(s.port)
        env["TERMDECK_KIND"] = s.kind.rawValue
        env["TERMDECK_EVENT"] = event
        return env
    }

    /// Runs `command` with the user's login shell; nil status means it timed out or could not start.
    static func run(_ command: String, session: Session, event: String, timeout: TimeInterval) async -> Result {
        await withCheckedContinuation { (cont: CheckedContinuation<Result, Never>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", command]
            p.environment = environment(for: session, event: event)
            p.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            p.standardInput = FileHandle.nullDevice
            let data = LockedData()
            let group = DispatchGroup()
            group.enter()
            out.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; group.leave() } else { data.append(d) }
            }
            p.terminationHandler = { proc in
                group.notify(queue: .global()) {
                    let timedOut = proc.terminationReason == .uncaughtSignal
                    cont.resume(returning: Result(status: timedOut ? nil : proc.terminationStatus,
                                                  output: String(decoding: data.value.suffix(8000), as: UTF8.self)))
                }
            }
            do {
                try p.run()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
            } catch {
                out.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: Result(status: nil, output: "Could not start the hook: \(error.localizedDescription)"))
            }
        }
    }

    /// Fire-and-forget after-hook; its result goes to the activity log.
    static func runAfter(_ s: Session) {
        let cmd = s.hooks.after.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        Task.detached(priority: .utility) {
            let r = await run(cmd, session: s, event: "after", timeout: 120)
            await MainActor.run {
                Activity.log(.connection, "hook-after", "After-disconnect hook for \(s.name) " + (r.status == 0 ? "finished" : "failed"),
                             session: s, detail: String(r.output.suffix(400)), status: r.status == 0 ? .info : .failed)
            }
        }
    }
}
