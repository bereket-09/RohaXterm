import Foundation
import Darwin

/// TermDeck's binary doubles as OpenSSH's SSH_ASKPASS helper.
///
/// The helper never reads the Keychain and shows no UI. It forwards the prompt
/// with its connection token to the running app's AskPassBroker over a private
/// Unix socket and prints whatever the broker answers. The broker decides,
/// after checking that this process really descends from the app (see
/// AskPassBroker for the full set of checks).
enum AskPass {
    static func run(prompt: String) -> Never {
        let env = ProcessInfo.processInfo.environment
        guard let socketPath = env["TERMDECK_ASKPASS_SOCKET"], let token = env["TERMDECK_ASKPASS_TOKEN"],
              !socketPath.isEmpty, !token.isEmpty else {
            fail("RohaXterm askpass: no broker for this connection")
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { fail("RohaXterm askpass: socket failed") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { fail("RohaXterm askpass: bad socket path") }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else { fail("RohaXterm askpass: RohaXterm is not running") }

        guard var req = try? JSONSerialization.data(withJSONObject: ["token": token, "prompt": prompt]) else { exit(1) }
        req.append(0x0A)
        req.withUnsafeBytes { _ = write(fd, $0.baseAddress, req.count) }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.last == 0x0A { break }
        }
        close(fd)

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { exit(1) }
        switch obj["action"] {
        case "answer":
            FileHandle.standardOutput.write(Data(((obj["value"] ?? "") + "\n").utf8))
            exit(0)
        case "deny":
            fail("RohaXterm askpass: request refused")
        default:
            exit(1)
        }
    }

    private static func fail(_ msg: String) -> Never {
        FileHandle.standardError.write(Data((msg + "\n").utf8))
        exit(1)
    }
}
