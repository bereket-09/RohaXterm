import AppKit
import Darwin
import LocalAuthentication

/// Answers OpenSSH password, passphrase and host-key prompts for connections
/// that TermDeck itself started.
///
/// Why a broker: the Keychain trusts the TermDeck binary, so a helper that read
/// the Keychain itself would hand saved passwords to any local process that ran
/// it with the right environment. Instead the helper (`AskPassClient`) holds no
/// secrets and asks this broker over a private Unix socket. The broker answers
/// only when all of these hold:
///
/// 1. The peer process is the TermDeck executable (checked with proc_pidpath).
/// 2. The peer descends from this running app (TermDeck → [script] → ssh → helper),
///    so an unrelated process cannot use the broker even if it learns a token.
/// 3. The token was issued by this app for one connection and hasn't expired.
/// 4. The vault account asked for is one that connection is allowed to use
///    (its own login, its jump host, its key), and each is answered from the
///    vault at most once, so a rejected password falls back to a dialog.
///
/// Optionally, saved passwords also require Touch ID / your Mac password,
/// with a grace period (Settings → Vault).
final class AskPassBroker: @unchecked Sendable {
    static let shared = AskPassBroker()

    struct Grant {
        let allowed: Set<String>      // vault accounts this connection may read
        let defaultAccount: String    // used for a bare "Password:" prompt
        var sessionID: UUID? = nil
        var sessionName = ""
        var symbol = "terminal"
        var color = ""
        var answeredFromVault: Set<String> = []
        /// Password manager reference (op:// or bw:) for the session's own login, tried after the Keychain.
        var secretRef = ""
        var refAccounts: Set<String> = []
        let created = Date()
    }

    let socketPath: String
    private let lock = NSLock()
    private var grants: [String: Grant] = [:]
    private var listenFD: Int32 = -1
    private let ttl: TimeInterval = 15 * 60
    /// Self-test only: never show dialogs, treat them as cancelled.
    var headless = false

    /// Serializes UI prompts so dialogs never stack.
    private let promptQueue = DispatchQueue(label: "termdeck.askpass.prompts")

    private init() {
        // $TMPDIR is per-user and 0700 on macOS. Socket paths must stay < 104 bytes.
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("tdk")
        mkdir(dir, 0o700)
        chmod(dir, 0o700)
        socketPath = (dir as NSString).appendingPathComponent("b\(getpid()).sock")
    }

    // MARK: Tokens

    /// Issues a token for one connection. `accounts` are the vault entries it may use.
    func issue(for s: Session) -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        var allowed: Set<String> = [s.vaultAccount]
        if !s.jumpHost.isEmpty { allowed.insert(s.jumpVaultAccount) }
        for k in [s.keyPath, s.jumpKeyPath] where !k.isEmpty {
            allowed.insert("key:" + SSHCommand.expand(k))
            allowed.insert("key:" + k)
        }
        allowed.formUnion(Self.resolvedAccounts(s))
        lock.lock()
        let now = Date()
        grants = grants.filter { now.timeIntervalSince($0.value.created) < ttl }
        // Extra ssh options that send the connection somewhere else (HostName, ProxyJump …): a bare
        // "Password:" prompt there must not get this session's saved password.
        // With a jump host, a bare prompt could come from either machine, so it never gets a
        // saved password: the user is asked instead.
        let redirected = SSHCommand.redirectsHost(s) || !s.jumpHost.isEmpty
        var g = Grant(allowed: allowed, defaultAccount: redirected ? "@redirected" : s.vaultAccount, sessionID: s.id,
                      sessionName: s.name.isEmpty ? s.subtitle : s.name, symbol: s.symbol, color: s.color)
        if ExternalSecrets.provider(of: s.secretRef) != nil {
            g.secretRef = s.secretRef
            g.refAccounts = Set([s.vaultAccount]).union(Self.resolvedAccounts(s))
        }
        grants[token] = g
        lock.unlock()
        return token
    }

    /// Accounts after ~/.ssh/config resolution (`ssh -G`), so a session whose
    /// host is an alias still matches the "user@hostname's password" prompt.
    static func resolvedAccounts(_ s: Session) -> Set<String> {
        guard !s.host.isEmpty else { return [] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: SSHCommand.ssh)
        p.arguments = ["-G"] + (s.username.isEmpty ? [] : ["-l", s.username]) + ["-p", String(s.port), s.host]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        p.waitUntilExit()
        var user = "", host = ""
        for line in String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n") {
            if line.hasPrefix("user ") { user = String(line.dropFirst(5)) }
            if line.hasPrefix("hostname ") { host = String(line.dropFirst(9)) }
        }
        return user.isEmpty || host.isEmpty ? [] : ["\(user)@\(host)"]
    }

    func revoke(_ token: String) {
        lock.lock(); grants.removeValue(forKey: token); lock.unlock()
    }

    private func grant(_ token: String) -> Grant? {
        lock.lock(); defer { lock.unlock() }
        guard let g = grants[token], Date().timeIntervalSince(g.created) < ttl else {
            grants.removeValue(forKey: token)
            return nil
        }
        return g
    }

    /// Returns true the first time an account is answered from the vault for this token.
    private func markVaultUse(_ token: String, _ account: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var g = grants[token], !g.answeredFromVault.contains(account) else { return false }
        g.answeredFromVault.insert(account)
        grants[token] = g
        return true
    }

    // MARK: Server

    func start() {
        guard listenFD < 0 else { return }
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard ok == 0, listen(fd, 16) == 0 else { close(fd); return }
        chmod(socketPath, 0o600)
        listenFD = fd

        Thread.detachNewThread { [weak self] in
            while let self, self.listenFD >= 0 {
                let c = accept(fd, nil, nil)
                if c < 0 { if errno == EINTR { continue } else { break } }
                Thread.detachNewThread { self.handle(c) }
            }
        }
    }

    func stop() {
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        unlink(socketPath)
    }

    private func handle(_ fd: Int32) {
        defer { close(fd) }
        guard let pid = peerPID(fd), isTrustedPeer(pid) else {
            reply(fd, ["action": "deny"])
            return
        }
        guard let line = readLine(fd),
              let req = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String],
              let token = req["token"], let prompt = req["prompt"],
              let g = grant(token) else {
            reply(fd, ["action": "deny"])
            return
        }
        let answer = decide(prompt: prompt, token: token, grant: g)
        reply(fd, answer.map { ["action": "answer", "value": $0] } ?? ["action": "cancel"])
    }

    // MARK: Decisions

    private func decide(prompt raw: String, token: String, grant g: Grant) -> String? {
        let prompt = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = prompt.lowercased()

        var ctx = AuthPromptContext(sessionID: g.sessionID, sessionName: g.sessionName, symbol: g.symbol, color: g.color,
                                    account: nil, prompt: prompt)
        if lower.contains("(yes/no") || lower.contains("continue connecting") {
            if headless { return nil }
            ctx.kind = .hostKey
            let ok: Bool = ask { reply in AuthPrompt.askHostKey(ctx, completion: reply) }
            return ok ? "yes" : "no"
        }

        let parsed = AskPassPrompt.account(for: prompt)
        let account: String? = {
            if let a = parsed, g.allowed.contains(a) { return a }
            if parsed == nil, lower.contains("password"), !g.defaultAccount.hasPrefix("@") { return g.defaultAccount }
            return nil
        }()
        let isOTP = ["verification code", "one-time", "otp", "token", "authenticator"].contains { lower.contains($0) }

        if !isOTP, let account, markVaultUse(token, account), let stored = Vault.password(for: account) {
            if VaultGate.shared.unlock(reason: "use the saved password for \(account)") { return stored }
        }
        // Next source: the session's password manager (1Password / Bitwarden), once per connection.
        if !isOTP, let account, g.refAccounts.contains(account), markVaultUse(token, "ref:" + account),
           case .success(let v) = ExternalSecrets.fetch(g.secretRef) {
            return v
        }

        let retry = account.map { a in
            lock.lock(); defer { lock.unlock() }
            return grants[token]?.answeredFromVault.contains(a) ?? false
        } ?? false
        // Only offer saving when the account is one this connection owns.
        let saveAccount = (!isOTP) ? (account ?? parsed.flatMap { g.allowed.contains($0) ? $0 : nil }) : nil
        if headless { return nil }
        ctx.account = saveAccount ?? parsed ?? (isOTP || g.defaultAccount.hasPrefix("@") ? nil : g.defaultAccount)
        ctx.kind = isOTP ? .otp : (parsed?.hasPrefix("key:") == true ? .passphrase : .password)
        ctx.retry = retry && account.flatMap(Vault.password(for:)) != nil
        ctx.allowSave = saveAccount != nil
        let answer: (String, Bool)? = ask { reply in AuthPrompt.askSecret(ctx, completion: reply) }
        guard let (value, save) = answer else { return nil }
        if save, let a = saveAccount { Vault.setPassword(value, for: a) }
        return value
    }

    /// Shows a prompt on the main thread without blocking it, and waits on this
    /// (background) thread for the answer. Prompts are shown one at a time.
    private func ask<T>(_ present: @escaping @MainActor (@escaping (T) -> Void) -> Void) -> T {
        promptQueue.sync {
            let sem = DispatchSemaphore(value: 0)
            let box = ResultBox<T>()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    present { value in
                        guard !box.done else { return }
                        box.done = true; box.value = value; sem.signal()
                    }
                }
            }
            sem.wait()
            return box.value!
        }
    }

    private final class ResultBox<T>: @unchecked Sendable { var value: T?; var done = false }

    // MARK: Peer checks

    private func peerPID(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        // LOCAL_PEERPID = 0x002, level SOL_LOCAL = 0
        guard getsockopt(fd, 0, 0x002, &pid, &len) == 0, pid > 0 else { return nil }
        return pid
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : nil
    }

    static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    /// The peer must be our own executable and a descendant of this process.
    func isTrustedPeer(_ pid: pid_t) -> Bool {
        guard let mine = Bundle.main.executablePath.map({ ($0 as NSString).resolvingSymlinksInPath }),
              let theirs = Self.executablePath(pid).map({ ($0 as NSString).resolvingSymlinksInPath }),
              mine == theirs else { return false }
        let me = getpid()
        var cur = pid
        for _ in 0..<6 {
            guard let p = Self.parentPID(cur), p > 1 else { return false }
            if p == me { return true }
            cur = p
        }
        return false
    }

    // MARK: IO

    private func readLine(_ fd: Int32) -> String? {
        var data = Data()
        var byte: UInt8 = 0
        while data.count < 64 * 1024 {
            let n = read(fd, &byte, 1)
            if n <= 0 { break }
            if byte == 0x0A { break }
            data.append(byte)
        }
        return data.isEmpty ? nil : String(data: data, encoding: .utf8)
    }

    private func reply(_ fd: Int32, _ obj: [String: String]) {
        guard var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        d.append(0x0A)
        d.withUnsafeBytes { _ = write(fd, $0.baseAddress, d.count) }
    }
}

/// Parses OpenSSH prompts into vault account names.
enum AskPassPrompt {
    static func account(for prompt: String) -> String? {
        // Keyboard-interactive: OpenSSH puts "(user@host) " in front of the text the SERVER sent,
        // e.g. "(bob@jump) Password:". The prefix is the only part ssh wrote itself, so it wins:
        // a jump host that prompts "(bob@jump) root@target's password:" is still asking for bob@jump.
        if let r = prompt.range(of: #"^\s*\(([^\s()'"]+@[^\s()'"]+)\)"#, options: .regularExpression) {
            let s = prompt[r].trimmingCharacters(in: .whitespaces)
            return String(s.dropFirst().dropLast())
        }
        // "user@host's password:" (written by ssh itself, at the start of the prompt)
        if let r = prompt.range(of: #"^\s*([^\s'"]+@[^\s'"]+)'s password"#, options: .regularExpression) {
            let s = prompt[r].trimmingCharacters(in: .whitespaces)
            return String(s[..<s.range(of: "'s password")!.lowerBound])
        }
        // "Enter passphrase for key '/path/key':"
        if let r = prompt.range(of: #"passphrase for key '([^']+)'"#, options: .regularExpression) {
            let s = String(prompt[r])
            if let a = s.firstIndex(of: "'"), let b = s.lastIndex(of: "'"), a < b {
                return "key:" + String(s[s.index(after: a)..<b])
            }
        }
        return nil
    }
}

/// Optional Touch ID / Mac password check before saved passwords are used.
final class VaultGate: @unchecked Sendable {
    static let shared = VaultGate()
    private let lock = NSLock()
    private var unlockedUntil = Date.distantPast

    var required: Bool { UserDefaults.standard.bool(forKey: "vaultRequireAuth") }
    var graceMinutes: Int {
        let v = UserDefaults.standard.integer(forKey: "vaultGraceMinutes")
        return v == 0 ? 5 : v
    }

    func lockNow() { lock.lock(); unlockedUntil = .distantPast; lock.unlock() }

    /// Blocks the calling (non-main) thread until the user authenticates.
    func unlock(reason: String) -> Bool {
        guard required else { return true }
        lock.lock()
        if Date() < unlockedUntil { lock.unlock(); return true }
        lock.unlock()
        let ctx = LAContext()
        var err: NSError?
        // Fail closed: if Touch ID / the Mac password can't be checked, the saved password is not
        // used and the user types it instead.
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { return false }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
            ok = success; sem.signal()
        }
        sem.wait()
        if ok {
            lock.lock(); unlockedUntil = Date().addingTimeInterval(TimeInterval(graceMinutes * 60)); lock.unlock()
        }
        return ok
    }
}
