import Foundation

/// Passwords kept in a password manager, used in addition to the Keychain vault.
///
/// A session can name one secret reference:
///   op://Vault/Item/password      1Password CLI (`op read`)
///   bw:<item name or id>          Bitwarden CLI (`bw get password`)
/// The Keychain is always tried first; the password manager is the next source,
/// before TermDeck asks you. Nothing read here is written to disk or the Keychain.
enum ExternalSecrets {
    enum Provider: String { case onePassword = "1Password", bitwarden = "Bitwarden" }

    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Keychain account holding a Bitwarden session key (from `bw unlock --raw`), if the user saved one.
    static let bitwardenSessionAccount = "@bitwarden-session"

    static func provider(of ref: String) -> Provider? {
        let r = ref.trimmingCharacters(in: .whitespaces)
        if r.hasPrefix("op://") { return .onePassword }
        if r.lowercased().hasPrefix("bw:") { return .bitwarden }
        return nil
    }

    /// The command that reads `ref`, or nil when the reference isn't one we understand.
    /// Arguments are passed straight to the CLI (no shell), so a reference can't run anything else.
    static func command(for ref: String) -> (tool: String, args: [String])? {
        let r = ref.trimmingCharacters(in: .whitespaces)
        switch provider(of: r) {
        case .onePassword:
            guard r.count > 5, !r.contains("\n") else { return nil }
            return ("op", ["read", "--no-newline", r])
        case .bitwarden:
            let item = String(r.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            guard !item.isEmpty, !item.contains("\n") else { return nil }
            return ("bw", ["get", "password", item, "--nointeraction"])
        case nil:
            return nil
        }
    }

    static func toolPath(_ name: String) -> String? {
        let dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin",
                    (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")]
        return dirs.map { ($0 as NSString).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Reads the secret. Blocking: call off the main thread.
    static func fetch(_ ref: String, timeout: TimeInterval = 60) -> Result<String, Failure> {
        guard let (tool, args) = command(for: ref) else {
            return .failure(Failure(message: "Not a password manager reference. Use op://vault/item/field or bw:item."))
        }
        guard let path = toolPath(tool) else {
            let name = tool == "op" ? "1Password CLI (brew install 1password-cli)" : "Bitwarden CLI (brew install bitwarden-cli)"
            return .failure(Failure(message: "The \(name) isn't installed."))
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        if tool == "bw", env["BW_SESSION"] == nil, let key = Vault.password(for: bitwardenSessionAccount) {
            env["BW_SESSION"] = key
        }
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return .failure(Failure(message: error.localizedDescription)) }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        guard p.terminationStatus == 0 else {
            var msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if tool == "bw", msg.lowercased().contains("locked") || msg.lowercased().contains("session") {
                msg = "Bitwarden is locked. Run `bw unlock --raw` and save the key in Settings → Vault."
            }
            return .failure(Failure(message: msg.isEmpty ? "\(tool) exited with \(p.terminationStatus)" : String(msg.prefix(300))))
        }
        var value = String(decoding: data, as: UTF8.self)
        if value.hasSuffix("\n") { value.removeLast() }
        guard !value.isEmpty else { return .failure(Failure(message: "The password manager returned an empty value.")) }
        return .success(value)
    }

    /// Keychain first, then the session's password manager reference. Blocking.
    static func password(for s: Session) -> String? {
        if let v = Vault.password(for: s.vaultAccount) { return v }
        guard !s.secretRef.isEmpty, case .success(let v) = fetch(s.secretRef) else { return nil }
        return v
    }
}
