import AppKit

// The same binary is OpenSSH's password helper (SSH_ASKPASS).
if ProcessInfo.processInfo.environment["TERMDECK_ASKPASS"] == "1" {
    AskPass.run(prompt: CommandLine.arguments.dropFirst().joined(separator: " "))
}

// A helper process (ssh, sftp, docker script …) that exits early must not take the app with it.
SafeWrites.install()
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--pipe-selftest" { exit(SafeWrites.selfTest()) }

// Headless helpers, handy for scripting and tests:
//   TermDeck --import-moba /path/MobaXterm.ini
//   TermDeck --list
let args = CommandLine.arguments
// MCP server for AI tools (Claude Code, VS Code, Claude Desktop …): stdio in, stdio out.
if args.count >= 2, args[1] == "--mcp" { Activity.enabled = false; MCPBridge.run() }
// Headless modes (self-tests, import, list, probes) never write to the activity history.
if args.count >= 2, args[1].hasPrefix("--") { Activity.enabled = false }
if args.count >= 3, args[1] == "--import-moba" {
    MainActor.assumeIsolated {
        print(Importer.importMoba(URL(fileURLWithPath: args[2]), showResult: false))
        SessionStore.shared.flush()
    }
    exit(0)
}
if args.count >= 2, args[1] == "--list" {
    MainActor.assumeIsolated {
        for s in SessionStore.shared.library.sessions.sorted(by: { ($0.folder + [$0.name]).lexicographicallyPrecedes($1.folder + [$1.name]) }) {
            print("\(s.kind.label)\t\(s.folder.joined(separator: " / "))\t\(s.name)\t\(s.subtitle)")
        }
    }
    exit(0)
}

if args.count >= 3, args[1] == "--rdp-probe" { MainActor.assumeIsolated { RDPProbe.run(args[2], user: args.count > 3 ? args[3] : "probe", password: args.count > 4 ? args[4] : "x") } }
if args.count >= 2, args[1] == "--askpass-selftest" { exit(AskPassSelfTest.run()) }
if args.count >= 3, args[1] == "--render-prompts" { exit(MainActor.assumeIsolated { PromptPreview.run(args[2]) }) }
if args.count >= 2, args[1] == "--customers-selftest" { exit(MainActor.assumeIsolated { CustomersSelfTest.run() }) }
if args.count >= 2, args[1] == "--ai-selftest" { exit(MainActor.assumeIsolated { AISelfTest.run() }) }
if args.count >= 2, args[1] == "--activity-selftest" { exit(MainActor.assumeIsolated { ActivitySelfTest.run() }) }
if args.count >= 2, args[1] == "--example-products" { print(ProductCatalog.exampleJSON); exit(0) }  // a starting products.json
if args.count >= 2, args[1] == "--telecom-script" {  // prints the read-only collection script, for support
    print(TelecomModel.script(ports: Array(TelecomProtocols.ports(custom: UserDefaults.standard.string(forKey: "telecom.customPorts") ?? "").keys)))
    exit(0)
}
if args.count >= 3, args[1] == "--telecom-parse" {  // parses saved script output, for support
    let text = (try? String(contentsOfFile: args[2], encoding: .utf8)) ?? ""
    let r = TelecomModel.parse(text, table: TelecomProtocols.ports(custom: ""))
    for a in r.assocs { print("SCTP \(a.proto) :\(a.localPort) -> \(a.peer):\(a.remotePort) \(a.stateName) paths=\(a.remoteAddrs.count) down=\(a.pathsDown) proc=\(a.process ?? "-")") }
    for e in r.endpoints { print("SCTP listen :\(e.port) \(e.addrs.joined(separator: ",")) proc=\(e.process ?? "-")") }
    for l in r.links { print("\(l.transport.uppercased()) \(l.proto) \(l.state) \(l.local):\(l.localPort) <-> \(l.peer):\(l.peerPort.map(String.init) ?? "*") \(l.inbound ? "in" : "out") proc=\(l.process ?? "-")") }
    print("counters=\(r.counters.count) sctpLoaded=\(r.sctpLoaded) ssMissing=\(r.ssMissing)")
    exit(0)
}
if args.count >= 2, args[1] == "--telecom-selftest" { exit(MainActor.assumeIsolated { TelecomSelfTest.run() }) }
if args.count >= 2, args[1] == "--cloud-selftest" {
    Task { @MainActor in exit(await CloudSelfTest.run()) }
    RunLoop.main.run()
}
if args.count >= 2, args[1] == "--docker-selftest" { exit(MainActor.assumeIsolated { DockerSelfTest.run() }) }
if args.count >= 2, args[1] == "--agent-selftest" { exit(MainActor.assumeIsolated { AgentSelfTest.run() }) }
if args.count >= 3, args[1] == "--telnet" { TelnetClient.run(host: args[2], port: args.count > 3 ? Int(args[3]) ?? 23 : 23) }
if args.count >= 2, args[1] == "--features-selftest" { exit(MainActor.assumeIsolated { FeaturesSelfTest.run() }) }
if args.count >= 2, args[1] == "--highlight-selftest" { exit(MainActor.assumeIsolated { HighlighterSelfTest.run() }) }

TermDeckApp.main()
