import AppKit
import Darwin

/// `TermDeck --mcp`: a Model Context Protocol server on stdin/stdout.
///
/// AI tools launch this (e.g. `claude mcp add termdeck -- …/TermDeck --mcp`).
/// It holds no secrets and touches no servers itself: it forwards each tool
/// call to the running TermDeck app over the private agent socket and relays
/// the answer. If the app isn't running it is started in the background.
enum MCPBridge {
    static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private static let outLock = NSLock()
    nonisolated(unsafe) private static var clientName = "AI tool"
    private static let conn = AppConnection()

    static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        setvbuf(stdout, nil, _IOFBF, 1 << 16)
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            guard let msg = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] else {
                send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
                continue
            }
            handle(msg)
        }
        exit(0)
    }

    static func handle(_ msg: [String: Any]) {
        let id = msg["id"]
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? [String: Any] ?? [:]
        guard let id, !(id is NSNull) else { return }   // notifications need no answer
        switch method {
        case "initialize":
            if let info = params["clientInfo"] as? [String: Any], let n = info["name"] as? String { clientName = n }
            let asked = params["protocolVersion"] as? String ?? ""
            reply(id, [
                "protocolVersion": supportedVersions.contains(asked) ? asked : supportedVersions[1],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "termdeck", "title": "RohaXterm", "version": AppInfo.version],
                "instructions": AgentTools.serverInstructions,
            ])
        case "ping":
            reply(id, [:])
        case "tools/list":
            reply(id, ["tools": AgentTools.definitions])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            Thread.detachNewThread {
                let r = conn.call(tool: name, args: args, client: clientName)
                reply(id, r)
            }
        case "resources/list": reply(id, ["resources": []])
        case "prompts/list": reply(id, ["prompts": []])
        default:
            send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
    }

    private static func reply(_ id: Any, _ result: [String: Any]) {
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    static func send(_ obj: [String: Any]) {
        guard var d = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return }
        d.append(0x0A)
        outLock.lock(); defer { outLock.unlock() }
        FileHandle.standardOutput.write(d)
    }
}

/// One socket connection to the running app, with replies matched by id.
final class AppConnection: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var waiting: [String: (DispatchSemaphore, [String: Any]?)] = [:]
    private let writeLock = NSLock()

    func call(tool: String, args: [String: Any], client: String) -> [String: Any] {
        guard let fd = connect() else {
            return Self.toolError("RohaXterm is not running and could not be started. Open RohaXterm and try again.")
        }
        let id = UUID().uuidString
        let sem = DispatchSemaphore(value: 0)
        lock.lock(); waiting[id] = (sem, nil); lock.unlock()
        AgentService.write(fd, ["id": id, "tool": tool, "args": args, "client": client], lock: writeLock)
        // Approvals can take minutes; the app enforces its own timeout.
        _ = sem.wait(timeout: .now() + 1200)
        lock.lock(); let r = waiting.removeValue(forKey: id)?.1; lock.unlock()
        guard let r else { return Self.toolError("Lost the connection to RohaXterm (was it quit?). Try again.") }
        if let e = r["error"] as? String { return Self.toolError(e) }
        return ["content": r["content"] ?? [], "isError": r["isError"] as? Bool ?? false]
    }

    static func toolError(_ t: String) -> [String: Any] { ["content": [["type": "text", "text": t]], "isError": true] }

    private func connect() -> Int32? {
        lock.lock()
        if fd >= 0 { let f = fd; lock.unlock(); return f }
        lock.unlock()
        var f = Self.open(AgentSocket.path)
        if f == nil {
            Self.launchApp()
            let deadline = Date().addingTimeInterval(25)
            while f == nil, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.5)
                f = Self.open(AgentSocket.path)
            }
        }
        guard let f else { return nil }
        lock.lock(); fd = f; lock.unlock()
        Thread.detachNewThread { [weak self] in self?.readLoop(f) }
        return f
    }

    private func readLoop(_ f: Int32) {
        let reader = LineReader(fd: f)
        while let line = reader.next() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            lock.lock()
            if let id = obj["id"] as? String, let w = waiting[id] {
                waiting[id] = (w.0, obj); w.0.signal()
            } else if obj["error"] != nil {
                // Connection-level refusal: fail everything waiting.
                for (k, w) in waiting { waiting[k] = (w.0, obj); w.0.signal() }
            }
            lock.unlock()
        }
        lock.lock()
        close(f); if fd == f { fd = -1 }
        for (_, w) in waiting { w.0.signal() }
        lock.unlock()
    }

    static func open(_ path: String) -> Int32? {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(s); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, len) } }
        if ok != 0 { close(s); return nil }
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return s
    }

    /// Starts the TermDeck app this bridge belongs to, in the background.
    static func launchApp() {
        guard ProcessInfo.processInfo.environment["TERMDECK_AGENT_SOCKET"] == nil else { return }   // tests
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", bundle.path]
        try? p.run()
        p.waitUntilExit()
    }
}
