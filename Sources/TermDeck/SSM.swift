import Foundation

/// AWS Systems Manager sessions through the local `aws` CLI and session-manager-plugin.
///
/// Terminal tabs use AWS-StartInteractiveCommand (a login shell), which works for IAM users
/// that may only start sessions with that document — SSH over SSM (AWS-StartSSHSession) is
/// often denied. Tunnels use the port-forwarding documents.
enum SSMCommand {
    static let candidates = ["/usr/local/bin/aws", "/opt/homebrew/bin/aws", "/usr/bin/aws"]

    static var aws: String? { candidates.first { FileManager.default.isExecutableFile(atPath: $0) } }

    /// The plugin lives next to the CLI and is not on a GUI app's PATH.
    static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("TERMDECK_") { env.removeValue(forKey: k) }
        env["PATH"] = "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (env["PATH"] ?? "")
        env["AWS_PAGER"] = ""
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        return env
    }

    static func baseArgs(_ s: Session) -> [String] {
        var a = ["ssm", "start-session", "--target", s.host]
        if !s.ssm.region.isEmpty { a += ["--region", s.ssm.region] }
        if !s.ssm.profile.isEmpty { a += ["--profile", s.ssm.profile] }
        return a
    }

    static func json(_ params: [String: [String]]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    static func terminalArgs(_ s: Session) -> [String] {
        var cmd = s.ssm.shellCommand.trimmingCharacters(in: .whitespaces)
        if !s.startupCommand.isEmpty { cmd = cmd.isEmpty ? s.startupCommand : "\(cmd) -c \(SSHCommand.shellQuote(s.startupCommand + "; exec " + cmd))" }
        guard !cmd.isEmpty else { return baseArgs(s) }
        return baseArgs(s) + ["--document-name", "AWS-StartInteractiveCommand", "--parameters", json(["command": [cmd]])]
    }

    /// Local port forward through the instance (to itself, or to a host it can reach).
    static func tunnelArgs(_ s: Session, _ t: Tunnel) -> [String]? {
        guard t.kind == .local else { return nil }
        let local = ["localhost", "127.0.0.1", "::1", ""].contains(t.destHost.lowercased())
        if local {
            return baseArgs(s) + ["--document-name", "AWS-StartPortForwardingSession",
                                  "--parameters", json(["portNumber": [String(t.destPort)], "localPortNumber": [String(t.listenPort)]])]
        }
        return baseArgs(s) + ["--document-name", "AWS-StartPortForwardingSessionToRemoteHost",
                              "--parameters", json(["host": [t.destHost], "portNumber": [String(t.destPort)], "localPortNumber": [String(t.listenPort)]])]
    }

    /// Builds a session from a pasted `aws ssm start-session --target i-… --region … --profile …` line.
    static func quickSession(_ text: String) -> Session? {
        let a = SSHCommand.splitArgs(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let i = a.firstIndex(of: "ssm"), a.count > i + 1, a[i + 1] == "start-session" else { return nil }
        func value(_ flag: String) -> String? {
            if let j = a.firstIndex(of: flag), j + 1 < a.count { return a[j + 1] }
            return a.first { $0.hasPrefix(flag + "=") }.map { String($0.dropFirst(flag.count + 1)) }
        }
        guard let target = value("--target"), !target.isEmpty else { return nil }
        var s = Session(name: target, kind: .ssm, host: target, port: 0)
        s.ssm.region = value("--region") ?? ""
        s.ssm.profile = value("--profile") ?? ""
        if let p = value("--profile") { s.name = p }
        let doc = value("--document-name") ?? ""
        if doc == "AWS-StartInteractiveCommand", let params = value("--parameters") {
            if params.hasPrefix("command=") { s.ssm.shellCommand = String(params.dropFirst(8)) }
            else if let d = params.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: [String]],
                    let c = o["command"]?.first { s.ssm.shellCommand = c }
        } else if doc.isEmpty {
            s.ssm.shellCommand = ""
        }
        return s
    }
}

/// One read-only command on an SSM target, without a terminal.
///
/// Each call is its own SSM session (logged in CloudTrail), so callers poll gently.
/// Only AWS-StartInteractiveCommand is assumed to be allowed: the script travels
/// base64-encoded, its output comes back gzipped and base64-encoded on one line between
/// markers, so the PTY's CRs, banners and "Cannot perform start session: EOF" never matter.
enum SSMExec {
    struct Failure: Error { let message: String }

    static func remoteCommand(_ script: String) -> String {
        let b64 = Data(script.utf8).base64EncodedString()
        return "o=$(echo \(b64) | base64 -d | bash -l 2>&1 | gzip -c | base64 | tr -d '\\n'); echo \"@@B64:$o:@@\"; sleep 1"
    }

    static func run(_ s: Session, script: String, timeout: TimeInterval = 45) async -> Result<String, Failure> {
        guard let aws = SSMCommand.aws else { return .failure(Failure(message: "The AWS CLI isn't installed on this Mac.")) }
        let args = SSMCommand.baseArgs(s) + ["--document-name", "AWS-StartInteractiveCommand",
                                             "--parameters", SSMCommand.json(["command": [remoteCommand(script)]])]
        guard let raw = await LocalRun.run(aws, args, env: SSMCommand.environment(), timeout: timeout) else {
            return .failure(Failure(message: "The SSM session timed out."))
        }
        if let payload = decode(raw) { return .success(payload) }
        let reason = raw.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Starting session") && !$0.contains("Cannot perform start session: EOF") }
            .suffix(2).joined(separator: "\n")
        return .failure(Failure(message: reason.isEmpty ? "No answer from the SSM session." : String(reason.prefix(400))))
    }

    static func decode(_ raw: String) -> String? {
        guard let a = raw.range(of: "@@B64:"), let b = raw.range(of: ":@@", range: a.upperBound..<raw.endIndex) else { return nil }
        let b64 = raw[a.upperBound..<b.lowerBound].filter { !$0.isWhitespace }
        guard let gz = Data(base64Encoded: String(b64)) else { return nil }
        if gz.isEmpty { return "" }
        return LocalRun.gunzip(gz).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Small helpers for running local commands off the main thread.
enum LocalRun {
    /// Runs a program and returns stdout+stderr, or nil on timeout / launch failure.
    static func run(_ exe: String, _ args: [String], env: [String: String]? = nil, stdin: Data? = nil,
                    timeout: TimeInterval = 30) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            if let env { p.environment = env }
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            let inp = Pipe()
            p.standardInput = stdin == nil ? FileHandle.nullDevice : inp
            let data = LockedData()
            let group = DispatchGroup()
            group.enter()
            out.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; group.leave() } else { data.append(d) }
            }
            p.terminationHandler = { proc in
                group.notify(queue: .global()) {
                    cont.resume(returning: proc.terminationReason == .uncaughtSignal ? nil : String(decoding: data.value, as: UTF8.self))
                }
            }
            do {
                try p.run()
                if let stdin { inp.fileHandleForWriting.writeQuietly(stdin); try? inp.fileHandleForWriting.close() }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
            } catch {
                out.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: nil)
            }
        }
    }

    static func gunzip(_ data: Data) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        p.arguments = ["-dc"]
        let inp = Pipe(), out = Pipe()
        p.standardInput = inp; p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        DispatchQueue.global().async { inp.fileHandleForWriting.writeQuietly(data); try? inp.fileHandleForWriting.close() }
        let result = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? result : nil
    }
}
