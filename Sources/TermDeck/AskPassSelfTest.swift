import Foundation

/// `TermDeck --askpass-selftest`: checks the askpass broker end to end without
/// a server. Stores a throwaway Keychain item, asks for it through a real
/// helper process (as ssh would), checks that a forged token is refused, then
/// deletes the item.
enum AskPassSelfTest {
    static func run() -> Int32 {
        let broker = AskPassBroker.shared
        broker.headless = true
        broker.start()
        defer { broker.stop() }
        let account = "selftest@termdeck.invalid"
        let secret = "td-selftest-\(UUID().uuidString.prefix(8))"
        guard Vault.setPassword(secret, for: account) else { print("FAIL could not write test item"); return 1 }
        defer { Vault.delete(account) }

        var s = Session(name: "selftest", kind: .ssh, host: "termdeck.invalid", port: 22, username: "selftest")
        s.id = UUID()
        let goodToken = broker.issue(for: s)

        func helper(token: String, prompt: String) -> (Int32, String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
            p.arguments = [prompt]
            var env = ProcessInfo.processInfo.environment
            env["TERMDECK_ASKPASS"] = "1"
            env["TERMDECK_ASKPASS_SOCKET"] = broker.socketPath
            env["TERMDECK_ASKPASS_TOKEN"] = token
            p.environment = env
            let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
            try? p.run(); p.waitUntilExit()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (p.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        var ok = true
        let (c1, o1) = helper(token: goodToken, prompt: "\(account)'s password: ")
        print(c1 == 0 && o1 == secret ? "PASS child with valid token gets the saved password" : "FAIL valid token (exit \(c1))"); ok = ok && c1 == 0 && o1 == secret

        let (c2, o2) = helper(token: String(repeating: "0", count: 64), prompt: "\(account)'s password: ")
        print(c2 != 0 && o2.isEmpty ? "PASS forged token refused" : "FAIL forged token answered"); ok = ok && c2 != 0 && o2.isEmpty

        let other = broker.issue(for: Session(name: "x", kind: .ssh, host: "other.invalid", port: 22, username: "x"))
        let (c3, o3) = helper(token: other, prompt: "\(account)'s password: ")
        print(c3 != 0 && o3 != secret ? "PASS token for another session cannot read this login" : "FAIL cross-session read"); ok = ok && o3 != secret

        // A malicious server can choose its prompt text: asking for a different login must not be answered.
        let (c4, o4) = helper(token: goodToken, prompt: "root@other-prod.invalid's password: ")
        print(c4 != 0 && o4.isEmpty ? "PASS server-chosen prompt for another login refused" : "FAIL phishing prompt answered"); ok = ok && o4.isEmpty

        // Second ask for the same login on one connection = saved password was rejected → no silent re-send.
        let (c5, o5) = helper(token: goodToken, prompt: "\(account)'s password: ")
        print(c5 != 0 && o5.isEmpty ? "PASS rejected password not re-sent automatically" : "FAIL password loop"); ok = ok && o5.isEmpty

        // Jump hosts: each machine gets only its own saved password.
        let jumpAccount = "hop@jump.termdeck.invalid"
        let jumpSecret = "td-jump-\(UUID().uuidString.prefix(8))"
        guard Vault.setPassword(jumpSecret, for: jumpAccount) else { print("FAIL could not write jump item"); return 1 }
        defer { Vault.delete(jumpAccount) }
        var js = s
        js.id = UUID(); js.jumpHost = "jump.termdeck.invalid"; js.jumpUser = "hop"
        let (c6, o6) = helper(token: broker.issue(for: js), prompt: "(hop@jump.termdeck.invalid) Password: ")
        print(c6 == 0 && o6 == jumpSecret ? "PASS jump host's keyboard-interactive prompt gets the jump password" : "FAIL jump prompt (exit \(c6))")
        ok = ok && o6 == jumpSecret
        let (c7, o7) = helper(token: broker.issue(for: js), prompt: "(hop@jump.termdeck.invalid) \(account)'s password: ")
        print(o7 != secret ? "PASS jump host faking the target's prompt does not get the target password" : "FAIL jump host got the target password")
        ok = ok && o7 != secret; _ = c7
        let (c8, o8) = helper(token: broker.issue(for: js), prompt: "Password: ")
        print(c8 != 0 && o8.isEmpty ? "PASS bare prompt on a jump-host session is not answered from the vault" : "FAIL bare prompt answered via jump host")
        ok = ok && o8.isEmpty

        // `--askpass-selftest serve`: keep the broker up for 20 s and print a REAL
        // token, so an outside (non-descendant) process can try to use it.
        if CommandLine.arguments.contains("serve") {
            print("SOCKET \(broker.socketPath)")
            print("TOKEN \(broker.issue(for: s))")
            print("ACCOUNT \(account)")
            fflush(stdout)
            Thread.sleep(forTimeInterval: 20)
        }

        print(ok ? "ALL PASS" : "SOME FAILED")
        return ok ? 0 : 1
    }
}
