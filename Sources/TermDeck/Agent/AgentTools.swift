import Foundation

/// The MCP tools TermDeck offers to AI agents. Shared by the stdio bridge
/// (tools/list) and the app (which executes them).
enum AgentTools {
    static let serverInstructions = """
    TermDeck is the user's SSH session manager. Use these tools instead of running ssh yourself: \
    TermDeck already knows every saved server, logs in with the passwords and keys stored in its vault \
    (you never see them) and reuses its connections, so there are no password prompts. \
    Start with list_sessions to find the server, then run_command with its id. \
    Commands run in a non-interactive shell (no TTY): avoid editors, pagers and anything that waits for input; \
    use flags such as --no-pager, -y only when the user asked for the change. \
    Depending on the user's settings, commands that change things wait for the user's approval in TermDeck; \
    if a call is denied, do not retry it — ask the user. \
    No tab needs to be open for run_command or read_file. Use the terminal tools (list_tabs, read_terminal, \
    screenshot_terminal, send_to_terminal) only when the user wants you to look at or work in a visible terminal.
    """

    static func schema(_ props: [String: [String: Any]], required: [String]) -> [String: Any] {
        ["type": "object", "properties": props, "required": required, "additionalProperties": false]
    }

    static let sessionProp: [String: Any] = [
        "type": "string",
        "description": "Session id from list_sessions (preferred), or its exact name, or user@host.",
    ]

    static var definitions: [[String: Any]] {
        [
            [
                "name": "list_sessions",
                "title": "List saved SSH sessions",
                "description": "Lists the user's saved servers in RohaXterm with id, name, folder (customer / environment), user@host and whether a tab is open. Filter with query (matches name, host, folder, tags).",
                "inputSchema": schema([
                    "query": ["type": "string", "description": "Optional text to filter by name, host, folder or tag."],
                ], required: []),
                "annotations": ["readOnlyHint": true, "openWorldHint": false],
            ],
            [
                "name": "run_command",
                "title": "Run a command on a server",
                "description": "Runs a shell command (POSIX sh, non-interactive, no TTY) on a saved session over RohaXterm's own SSH connection and returns exit code, stdout and stderr. No tab is opened. Read-only commands may run immediately; others can wait for the user's approval in RohaXterm.",
                "inputSchema": schema([
                    "session": sessionProp,
                    "command": ["type": "string", "description": "The shell command or short script to run."],
                    "timeout_seconds": ["type": "integer", "description": "Default 60, max 900.", "minimum": 1, "maximum": 900],
                ], required: ["session", "command"]),
                "annotations": ["destructiveHint": true, "openWorldHint": true],
            ],
            [
                "name": "read_file",
                "title": "Read a remote file",
                "description": "Reads a text file on a saved session (default: the last 64 KB). Read-only.",
                "inputSchema": schema([
                    "session": sessionProp,
                    "path": ["type": "string", "description": "Absolute or home-relative path."],
                    "max_bytes": ["type": "integer", "description": "Default 65536, max 1048576.", "minimum": 1, "maximum": 1_048_576],
                    "from_start": ["type": "boolean", "description": "Read from the beginning instead of the end."],
                ], required: ["session", "path"]),
                "annotations": ["readOnlyHint": true, "openWorldHint": true],
            ],
            [
                "name": "list_tabs",
                "title": "List open terminal tabs",
                "description": "Lists the terminal tabs open in RohaXterm windows (id, session, status, which one is in front).",
                "inputSchema": schema([:], required: []),
                "annotations": ["readOnlyHint": true, "openWorldHint": false],
            ],
            [
                "name": "open_tab",
                "title": "Open a session in a visible tab",
                "description": "Opens an interactive terminal tab for a session in RohaXterm so the user (and read_terminal / screenshot_terminal) can see it. Only use when the user wants a visible terminal.",
                "inputSchema": schema(["session": sessionProp], required: ["session"]),
                "annotations": ["readOnlyHint": false, "openWorldHint": false],
            ],
            [
                "name": "read_terminal",
                "title": "Read a terminal tab's text",
                "description": "Returns the last lines of text in an open terminal tab.",
                "inputSchema": schema([
                    "tab": ["type": "string", "description": "Tab id from list_tabs, or a session id/name with an open tab."],
                    "lines": ["type": "integer", "description": "Default 200, max 5000.", "minimum": 1, "maximum": 5000],
                ], required: ["tab"]),
                "annotations": ["readOnlyHint": true, "openWorldHint": false],
            ],
            [
                "name": "screenshot_terminal",
                "title": "Screenshot a terminal tab",
                "description": "Returns a PNG image of an open terminal tab (use read_terminal when text is enough). With highlights, returns an annotated screenshot instead: the terminal text with numbered boxes, arrows and labels on the lines you name — good for showing the user evidence.",
                "inputSchema": schema([
                    "tab": ["type": "string", "description": "Tab id from list_tabs, or a session id/name with an open tab."],
                    "title": ["type": "string", "description": "Optional title for an annotated screenshot."],
                    "highlights": [
                        "type": "array", "maxItems": 9,
                        "description": "Optional. Each item marks text on the screen: text must be copied exactly from one line (3–80 chars).",
                        "items": ["type": "object", "required": ["text"], "additionalProperties": false, "properties": [
                            "text": ["type": "string"],
                            "label": ["type": "string", "description": "Short explanation shown next to the box."],
                            "color": ["type": "string", "enum": ["red", "orange", "yellow", "green", "blue", "purple"]],
                        ]],
                    ],
                ], required: ["tab"]),
                "annotations": ["readOnlyHint": true, "openWorldHint": false],
            ],
            [
                "name": "send_to_terminal",
                "title": "Type into a terminal tab",
                "description": "Types text into an open, connected terminal tab, optionally pressing Return. Use for interactive programs; prefer run_command otherwise. Usually needs the user's approval.",
                "inputSchema": schema([
                    "tab": ["type": "string", "description": "Tab id from list_tabs, or a session id/name with an open tab."],
                    "text": ["type": "string", "description": "Text to type."],
                    "press_enter": ["type": "boolean", "description": "Press Return after typing (default true)."],
                ], required: ["tab", "text"]),
                "annotations": ["destructiveHint": true, "openWorldHint": true],
            ],
        ]
    }

    static var names: Set<String> { Set(definitions.compactMap { $0["name"] as? String }) }
}

/// Socket location shared by the app and the bridge. Stable (not per-pid) so
/// a bridge started before the app finds it after launch.
enum AgentSocket {
    static var path: String {
        if let p = ProcessInfo.processInfo.environment["TERMDECK_AGENT_SOCKET"], !p.isEmpty { return p }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TermDeck", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("agent.sock").path
    }
}
