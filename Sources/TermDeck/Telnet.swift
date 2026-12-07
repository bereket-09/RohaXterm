import AppKit
import SwiftUI
import Foundation

/// A small built-in Telnet client (`TermDeck --telnet host port`), so Telnet sessions work
/// without installing telnet, which macOS no longer ships. It runs inside the tab's terminal
/// like ssh does, and handles option negotiation (echo, suppress go-ahead, window size,
/// terminal type). Telnet sends everything in clear text, so the tab says so on connect.
enum TelnetClient {
    private static let IAC: UInt8 = 255, DONT: UInt8 = 254, DO: UInt8 = 253, WONT: UInt8 = 252, WILL: UInt8 = 251
    private static let SB: UInt8 = 250, SE: UInt8 = 240
    private static let ECHO: UInt8 = 1, SGA: UInt8 = 3, TTYPE: UInt8 = 24, NAWS: UInt8 = 31

    /// Parses server bytes: returns text to show and replies to send. Keeps state across reads.
    struct Parser {
        enum State { case data, iac, option(UInt8), sb, sbIAC }
        var state: State = .data
        var sbBuffer: [UInt8] = []
        var nawsOn = false

        mutating func feed(_ bytes: [UInt8], size: () -> (UInt16, UInt16)) -> (text: [UInt8], reply: [UInt8]) {
            var text: [UInt8] = [], reply: [UInt8] = []
            for b in bytes {
                switch state {
                case .data:
                    if b == IAC { state = .iac } else { text.append(b) }
                case .iac:
                    switch b {
                    case IAC: text.append(IAC); state = .data
                    case DO, DONT, WILL, WONT: state = .option(b)
                    case SB: sbBuffer = []; state = .sb
                    default: state = .data   // NOP, GA, AYT …
                    }
                case .option(let verb):
                    state = .data
                    switch verb {
                    case WILL: reply += [IAC, (b == ECHO || b == SGA) ? DO : DONT, b]
                    case DO:
                        if b == SGA || b == TTYPE { reply += [IAC, WILL, b] }
                        else if b == NAWS {
                            nawsOn = true
                            reply += [IAC, WILL, NAWS] + TelnetClient.naws(size())
                        } else { reply += [IAC, WONT, b] }
                    default: break   // WONT / DONT: nothing to answer
                    }
                case .sb:
                    if b == IAC { state = .sbIAC } else if sbBuffer.count < 512 { sbBuffer.append(b) }
                case .sbIAC:
                    if b == SE {
                        state = .data
                        if sbBuffer.first == TTYPE, sbBuffer.count >= 2, sbBuffer[1] == 1 {
                            reply += [IAC, SB, TTYPE, 0] + Array("XTERM-256COLOR".utf8) + [IAC, SE]
                        }
                    } else {
                        if b == IAC { sbBuffer.append(IAC) }
                        state = .sb
                    }
                }
            }
            return (text, reply)
        }
    }

    static func naws(_ s: (cols: UInt16, rows: UInt16)) -> [UInt8] {
        var out: [UInt8] = [IAC, SB, NAWS]
        for v in [s.cols, s.rows] {
            for byte in [UInt8(v >> 8), UInt8(v & 0xff)] { out.append(byte); if byte == IAC { out.append(IAC) } }
        }
        return out + [IAC, SE]
    }

    /// Keyboard bytes → wire bytes: IAC doubled, Enter sent as CR NUL.
    static func encodeInput(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        for b in bytes {
            if b == IAC { out += [IAC, IAC] }
            else if b == 13 { out += [13, 0] }
            else { out.append(b) }
        }
        return out
    }

    private static func windowSize() -> (UInt16, UInt16) {
        var w = winsize()
        guard ioctl(STDIN_FILENO, TIOCGWINSZ, &w) == 0, w.ws_col > 0 else { return (80, 24) }
        return (w.ws_col, w.ws_row)
    }

    private static func writeAll(_ fd: Int32, _ bytes: [UInt8]) {
        var off = 0
        while off < bytes.count {
            let n = bytes[off...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n <= 0 { if errno == EINTR { continue }; return }
            off += n
        }
    }

    private static func connect(_ host: String, _ port: Int) -> Int32? {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(res) }
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let ai = p {
            let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
            if fd >= 0 {
                if Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 { return fd }
                close(fd)
            }
            p = ai.pointee.ai_next
        }
        return nil
    }

    nonisolated(unsafe) private static var savedTermios = termios()
    nonisolated(unsafe) private static var winchFlag: sig_atomic_t = 0

    static func run(host: String, port: Int) -> Never {
        let say: (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) }
        say("Trying \(host) port \(port) (Telnet, not encrypted)…\r\n")
        guard let sock = connect(host, port) else {
            say("\u{1b}[31mCouldn't connect to \(host):\(port): \(String(cString: strerror(errno)))\u{1b}[0m\r\n")
            exit(1)
        }
        say("Connected. Press Ctrl-] then q to quit.\r\n")

        // Raw keyboard, restored on exit.
        tcgetattr(STDIN_FILENO, &savedTermios)
        var raw = savedTermios
        cfmakeraw(&raw)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        atexit { tcsetattr(STDIN_FILENO, TCSANOW, &TelnetClient.savedTermios) }
        signal(SIGWINCH) { _ in TelnetClient.winchFlag = 1 }

        var parser = Parser()
        var escape = false
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            if winchFlag != 0 {
                winchFlag = 0
                if parser.nawsOn { writeAll(sock, naws(windowSize())) }
            }
            var fds = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0), pollfd(fd: sock, events: Int16(POLLIN), revents: 0)]
            let r = poll(&fds, 2, 500)
            if r < 0 { if errno == EINTR { continue }; break }
            if fds[1].revents != 0 {
                let n = read(sock, &buf, buf.count)
                if n <= 0 { break }
                let (text, reply) = parser.feed(Array(buf[0..<n]), size: windowSize)
                if !text.isEmpty { writeAll(STDOUT_FILENO, text) }
                if !reply.isEmpty { writeAll(sock, reply) }
            }
            if fds[0].revents != 0 {
                let n = read(STDIN_FILENO, &buf, buf.count)
                if n <= 0 { break }
                var input = Array(buf[0..<n])
                // Ctrl-] then q quits, like telnet.
                if escape { escape = false; if input.first == UInt8(ascii: "q") { break } }
                if let i = input.firstIndex(of: 0x1d) { escape = true; input = Array(input[..<i]) }
                if !input.isEmpty { writeAll(sock, encodeInput(input)) }
            }
        }
        close(sock)
        writeAll(STDOUT_FILENO, Array("\r\nConnection closed.\r\n".utf8))
        exit(0)
    }
}

/// VNC sessions open in macOS Screen Sharing (vnc://). Passwords stay with Screen Sharing.
enum VNCLauncher {
    static func url(for s: Session) -> URL? {
        var c = URLComponents()
        c.scheme = "vnc"
        c.host = s.host
        if s.port != 5900, s.port > 0 { c.port = s.port }
        if !s.username.isEmpty { c.user = s.username }
        return c.url
    }

    @MainActor static func open(_ s: Session) -> Bool {
        guard !s.host.isEmpty, let u = url(for: s) else { return false }
        return NSWorkspace.shared.open(u)
    }
}

struct VNCTabView: View {
    @ObservedObject var tab: TabItem

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "rectangle.on.rectangle").font(.system(size: 54)).foregroundStyle(.secondary)
            Text(tab.session.name.ifEmpty(tab.session.host)).font(.title2.weight(.semibold))
            Text(verbatim: VNCLauncher.url(for: tab.session)?.absoluteString ?? tab.session.host)
                .font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
            Text("Opened in Screen Sharing. Screen Sharing keeps its own saved password.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            Button("Open Again") { _ = VNCLauncher.open(tab.session) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
