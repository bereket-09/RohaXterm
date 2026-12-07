import Foundation

// MARK: - Accounts (Google Antigravity CLI wrappers)

/// One Antigravity CLI login. Each wrapper (`~/.local/bin/antigrav1`, `antigrav2`, …) points the CLI at its own
/// profile directory, so the OAuth tokens of the accounts never mix. TermDeck never reads those profiles.
struct AntigravityAccount: Identifiable, Hashable, Sendable {
    let path: String
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }

    /// "Antigravity · account 1" for `antigrav1`, "Antigravity · work" for `antigravwork`, custom paths by file name.
    var label: String {
        let n = name
        if n.hasPrefix("antigrav") {
            let rest = String(n.dropFirst("antigrav".count))
            if rest.isEmpty { return "Antigravity · default" }
            if rest.allSatisfy(\.isNumber) { return "Antigravity · account \(rest)" }
            return "Antigravity · \(rest)"
        }
        return "Antigravity · \(n)"
    }

    static var defaultDirectory: String { NSHomeDirectory() + "/.local/bin" }

    /// Every executable `antigrav*` in `dir` (the plain `antigravity` launcher is not an account wrapper), sorted naturally.
    static func discover(in dir: String = defaultDirectory) -> [AntigravityAccount] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        return names
            .filter { $0.hasPrefix("antigrav") && $0 != "antigravity" }
            .map { dir + "/" + $0 }
            .filter { isExecutableFile($0) }
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
            .map { AntigravityAccount(path: $0) }
    }

    static func isExecutableFile(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    /// Discovered wrappers plus the user's custom executable (when it exists and is not already listed).
    static func all(custom: String) -> [AntigravityAccount] {
        var out = discover()
        let c = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (c as NSString).expandingTildeInPath
        if !c.isEmpty, isExecutableFile(expanded), !out.contains(where: { $0.path == expanded }) {
            out.append(AntigravityAccount(path: expanded))
        }
        return out
    }
}

// MARK: - Prompt flattening

enum AntigravityPrompt {
    /// Print mode takes ONE prompt: system prompt, recent turns labelled "User:" / "Assistant:", then the final
    /// (already framed) user message. Oldest turns are dropped first when the text would get too large for argv.
    static let maxBytes = 400_000
    static let maxHistoryTurns = 12
    static let preamble = "Answer directly as plain text. Do not use tools, do not read or modify files, and do not run commands; the user will run any command you suggest."

    static func imagePreamble(_ files: [String]) -> String {
        "Exception: the user attached \(files.count == 1 ? "an image" : "\(files.count) images") for you to look at, saved in the current folder as "
            + files.joined(separator: ", ") + ". Open and view \(files.count == 1 ? "that file" : "those files") (and only those) before answering."
    }

    static func flatten(_ r: AIRequest, imageFiles: [String] = []) throws -> String {
        var turns = AIHTTP.normalize(turns: r.turns)
        guard let last = turns.last, last.role == .user else { throw AIError.decode("empty conversation") }
        turns.removeLast()
        var history = Array(turns.suffix(maxHistoryTurns))
        func render(_ h: [AIChatTurn]) -> String {
            var s = preamble + (imageFiles.isEmpty ? "" : " " + imagePreamble(imageFiles)) + "\n\n" + r.system.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
            if !h.isEmpty {
                s += "\n--- Conversation so far ---\n"
                s += h.map { ($0.role == .user ? "User: " : "Assistant: ") + $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .joined(separator: "\n\n")
                s += "\n"
            }
            s += "\n--- Current message ---\nUser: " + last.text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
            return s
        }
        var text = render(history)
        while text.utf8.count > maxBytes, !history.isEmpty { history.removeFirst(); text = render(history) }
        if text.utf8.count > maxBytes {
            throw AIError.remote("The request is too large for the Antigravity CLI (\(text.utf8.count / 1000) KB, limit \(maxBytes / 1000) KB). Attach less context.")
        }
        return text
    }
}

// MARK: - NDJSON stream decoding

/// Decodes `--output-format stream-json` lines. Deltas are streamed; the final `result` event ends the turn
/// (and supplies the text when no deltas were seen).
struct AntigravityDecoder {
    private(set) var sawDelta = false
    private(set) var finished = false
    private(set) var loginProblem = false

    static func looksLikeLoginProblem(_ s: String) -> Bool {
        let l = s.lowercased()
        return ["not logged in", "not signed in", "not authenticated", "unauthenticated", "please log in", "please login",
                "please sign in", "login required", "sign in required", "run `agy`", "authentication required", "no credentials"]
            .contains { l.contains($0) }
    }

    mutating func consume(line: String) throws -> [AIStreamEvent] {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("{"), let o = AIHTTP.object(t), let ev = o["event"] as? String else { return [] }
        switch ev {
        case "step_update":
            guard let su = o["step_update"] as? [String: Any], su["step_type"] as? String == "agent_response",
                  let d = su["text_delta"] as? String, !d.isEmpty else { return [] }
            sawDelta = true
            return [.text(d)]
        case "result":
            finished = true
            let r = o["result"] as? [String: Any] ?? [:]
            let status = (r["status"] as? String) ?? "UNKNOWN"
            let response = (r["response"] as? String) ?? ""
            guard status == "SUCCESS" else {
                let detail = (r["error"] as? String) ?? (r["message"] as? String) ?? response
                if Self.looksLikeLoginProblem(detail) { loginProblem = true }
                throw AIError.remote("Antigravity CLI returned \(status)" + (detail.isEmpty ? "." : ": \(detail.prefix(400))"))
            }
            var out: [AIStreamEvent] = []
            if !sawDelta, !response.isEmpty { out.append(.text(response)) }
            out.append(.stop(.endTurn))
            return out
        case "error":
            let msg = (o["message"] as? String) ?? ((o["error"] as? [String: Any])?["message"] as? String) ?? (o["error"] as? String) ?? t
            if Self.looksLikeLoginProblem(msg) { loginProblem = true }
            throw AIError.remote("Antigravity CLI error: \(msg.prefix(400))")
        default:
            return []   // init, other step types (thinking, tool calls)
        }
    }

    /// Whole-output convenience for tests.
    static func decode(_ ndjson: String) throws -> [AIStreamEvent] {
        var d = AntigravityDecoder()
        return try ndjson.components(separatedBy: "\n").flatMap { try d.consume(line: $0) }
    }

    /// Parses `<wrapper> models` output: "id<TAB>Display Name" lines after a "Fetching available models..." line.
    static func parseModels(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            guard line.contains("\t") else { return nil }
            let id = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return id.isEmpty || id.contains(" ") ? nil : id
        }
    }

    static func pickDefault(_ models: [String]) -> String? {
        models.contains(AIProviderKind.antigravity.defaultModel) ? AIProviderKind.antigravity.defaultModel : models.first
    }
}

// MARK: - Provider

struct AntigravityProvider: AIProvider {
    let executable: String
    var kind: AIProviderKind { .antigravity }
    var requiresKey: Bool { false }
    /// The prompt is sent to Google, so this is never a local endpoint.
    var isLocalEndpoint: Bool { false }
    var account: AntigravityAccount { AntigravityAccount(path: executable) }

    static let printTimeout = 300
    /// Our own watchdog, slightly longer than the CLI's `--print-timeout`.
    static let watchdogSeconds: Double = 330

    // The URL-shaped parts of AIProvider do not apply to a subprocess; AIHTTP routes this provider to `stream`/`listModels`.
    func buildRequest(_ r: AIRequest) throws -> URLRequest { throw AIError.remote("The Antigravity CLI provider does not use HTTP.") }
    func makeDecoder() -> AIStreamDecoder { NullDecoder() }
    func modelsRequest() throws -> URLRequest { throw AIError.remote("The Antigravity CLI provider does not use HTTP.") }
    func parseModels(_ data: Data) throws -> [String] { AntigravityDecoder.parseModels(String(decoding: data, as: UTF8.self)) }
    private struct NullDecoder: AIStreamDecoder {
        mutating func consume(event: String?, data: String) throws -> [AIStreamEvent] { [] }
    }

    static func arguments(prompt: String, model: String) -> [String] {
        var a = ["-p", prompt, "--output-format", "stream-json", "--sandbox", "--mode", "plan", "--print-timeout", "\(printTimeout)s"]
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !m.isEmpty { a += ["--model", m] }
        return a
    }

    static func notLoggedInMessage(_ a: AntigravityAccount) -> String {
        "\(a.label) is not signed in. Run `\(a.name)` once in Terminal to sign in, then try again."
    }

    // MARK: Process plumbing

    private final class Run: @unchecked Sendable {
        private let lock = NSLock()
        let process = Process()
        private var err = Data()
        private(set) var timedOut = false
        private(set) var cancelled = false
        func appendErr(_ d: Data) { lock.lock(); err.append(d); if err.count > 64_000 { err = err.suffix(32_000) }; lock.unlock() }
        func stderrText() -> String { lock.lock(); defer { lock.unlock() }; return String(decoding: err, as: UTF8.self) }
        func markTimedOut() { lock.lock(); timedOut = true; lock.unlock(); stop() }
        func markCancelled() { lock.lock(); cancelled = true; lock.unlock(); stop() }
        func stop() { if process.isRunning { process.terminate() } }
    }

    private static func tail(_ s: String, lines n: Int = 6) -> String {
        s.split(whereSeparator: \.isNewline).suffix(n).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makeTempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("termdeck-agy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func configure(_ run: Run, args: [String], cwd: URL, stdout: Pipe, stderr: Pipe) {
        run.process.executableURL = URL(fileURLWithPath: executable)
        run.process.arguments = args
        run.process.currentDirectoryURL = cwd
        run.process.standardInput = FileHandle.nullDevice      // stdin closed
        run.process.standardOutput = stdout
        run.process.standardError = stderr
        // environment is inherited: the wrapper sets HOME itself
        stderr.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { run.appendErr(d) }
        }
    }

    // MARK: Streaming

    func stream(_ r: AIRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                let run = Run()
                var tempDir: URL?
                defer { if let t = tempDir { try? FileManager.default.removeItem(at: t) } }
                do {
                    guard AntigravityAccount.isExecutableFile(executable) else {
                        throw AIError.remote("Antigravity CLI not found at \(executable). Choose an account or a custom executable in Settings → AI.")
                    }
                    let cwd = try Self.makeTempDir()
                    tempDir = cwd
                    // The CLI takes text only: images go into its private temp folder for it to open.
                    var imageFiles: [String] = []
                    for (i, img) in AIHTTP.normalize(turns: r.turns).flatMap(\.images).enumerated() {
                        let name = "attachment-\(i + 1)." + (img.mediaType == "image/png" ? "png" : "jpg")
                        try img.data.write(to: cwd.appendingPathComponent(name))
                        imageFiles.append(name)
                    }
                    let prompt = try AntigravityPrompt.flatten(r, imageFiles: imageFiles)
                    let out = Pipe(), err = Pipe()
                    configure(run, args: Self.arguments(prompt: prompt, model: r.model), cwd: cwd, stdout: out, stderr: err)
                    try run.process.run()
                    let watchdog = Task {
                        try await Task.sleep(nanoseconds: UInt64(Self.watchdogSeconds * 1_000_000_000))
                        run.markTimedOut()
                    }
                    defer { watchdog.cancel(); err.fileHandleForReading.readabilityHandler = nil }

                    var decoder = AntigravityDecoder()
                    var firstError: Error?
                    var stdoutTail = ""
                    do {
                        for try await line in out.fileHandleForReading.bytes.lines {
                            if Task.isCancelled { run.markCancelled(); break }
                            stdoutTail = String((stdoutTail + "\n" + line).suffix(2000))
                            do { for ev in try decoder.consume(line: line) { cont.yield(ev) } }
                            catch { firstError = error; run.stop(); break }
                        }
                    } catch { if firstError == nil { firstError = error } }

                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        DispatchQueue.global().async { run.process.waitUntilExit(); c.resume() }
                    }
                    if run.cancelled || Task.isCancelled { cont.finish(); return }
                    let errText = run.stderrText()
                    if run.timedOut {
                        throw AIError.remote("The Antigravity CLI did not answer within \(Int(Self.watchdogSeconds)) seconds and was stopped.")
                    }
                    if decoder.loginProblem || AntigravityDecoder.looksLikeLoginProblem(errText) {
                        throw AIError.remote(Self.notLoggedInMessage(account))
                    }
                    if let e = firstError { throw e }
                    let code = run.process.terminationStatus
                    if !decoder.finished {
                        let detail = Self.tail(errText.isEmpty ? stdoutTail : errText)
                        throw AIError.remote("The Antigravity CLI exited" + (code != 0 ? " with status \(code)" : " without an answer") + (detail.isEmpty ? "." : ":\n\(detail)"))
                    }
                    if code != 0 {
                        let detail = Self.tail(errText)
                        throw AIError.remote("The Antigravity CLI exited with status \(code)" + (detail.isEmpty ? "." : ":\n\(detail)"))
                    }
                    cont.finish()
                } catch is CancellationError {
                    run.markCancelled(); cont.finish()
                } catch {
                    run.stop(); cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Models

    func listModels() async throws -> [String] {
        guard AntigravityAccount.isExecutableFile(executable) else {
            throw AIError.remote("Antigravity CLI not found at \(executable).")
        }
        let run = Run()
        let cwd = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: cwd) }
        let out = Pipe(), err = Pipe()
        configure(run, args: ["models"], cwd: cwd, stdout: out, stderr: err)
        let outBox = DataBox()
        out.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; if !d.isEmpty { outBox.append(d) } }
        try run.process.run()
        let watchdog = Task { try await Task.sleep(nanoseconds: 60 * 1_000_000_000); run.markTimedOut() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async { run.process.waitUntilExit(); c.resume() }
            }
        } onCancel: { run.markCancelled() }
        watchdog.cancel()
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
        let rest = out.fileHandleForReading.availableData
        if !rest.isEmpty { outBox.append(rest) }
        let text = outBox.string + "\n" + run.stderrText()
        if run.timedOut { throw AIError.remote("`\(account.name) models` did not finish within 60 seconds.") }
        let models = AntigravityDecoder.parseModels(outBox.string)
        if models.isEmpty {
            if AntigravityDecoder.looksLikeLoginProblem(text) { throw AIError.remote(Self.notLoggedInMessage(account)) }
            let detail = Self.tail(text)
            throw AIError.remote("`\(account.name) models` returned no models" + (detail.isEmpty ? "." : ":\n\(detail)"))
        }
        return models
    }

    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
        var string: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
    }
}
