import Foundation

/// Reads sessions and folders from a MobaXterm.ini file.
///
/// Bookmark sections look like:
///   [Bookmarks_3]
///   SubRep=NMB Bank  [VPN: Cisco]\PROD
///   ImgNum=41
///   My server= #109#0%10.0.0.5%22%root%%-1%-1%%gwhost%22%gwuser%0%0%0%Z:\path\key.pem%...
///
/// Stored passwords are encrypted with MobaXterm's master password and are not
/// imported; TermDeck asks once per login and keeps it in the Keychain.
enum MobaImporter {
    struct Result {
        var sessions: [Session] = []
        var folders: [[String]] = []
        var unsupported = 0
    }

    static func parse(url: URL) throws -> Result {
        let data = try Data(contentsOf: url)
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .windowsCP1252)
            ?? String(decoding: data, as: UTF8.self)
        return parse(text: text)
    }

    static func parse(text: String) -> Result {
        var result = Result()
        var inBookmarks = false
        var folder: [String] = []

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.hasPrefix("[") {
                inBookmarks = line.hasPrefix("[Bookmarks")
                folder = []
                continue
            }
            guard inBookmarks, let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            let value = String(line[line.index(after: eq)...])

            if key == "SubRep" {
                folder = value.split(separator: "\\").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if !folder.isEmpty { result.folders.append(folder) }
                continue
            }
            if key == "ImgNum" { continue }

            let v = value.trimmingCharacters(in: .whitespaces)
            guard v.hasPrefix("#") else { continue }
            if let s = session(name: key.trimmingCharacters(in: .whitespaces), spec: v, folder: folder) {
                result.sessions.append(s)
            } else {
                result.unsupported += 1
            }
        }
        return result
    }

    private static func session(name: String, spec: String, folder: [String]) -> Session? {
        // spec: "#<type>#<n>%field%field..." followed by "#MobaFont..." etc.
        let main = spec.components(separatedBy: "#MobaFont").first ?? spec
        let f = main.components(separatedBy: "%")
        guard let head = f.first else { return nil }
        let typeCode = head.split(separator: "#").first.map(String.init) ?? ""
        func field(_ i: Int) -> String { i < f.count ? f[i].trimmingCharacters(in: .whitespaces) : "" }

        let kind: SessionKind
        switch typeCode {
        case "109": kind = .ssh
        case "91": kind = .rdp
        case "140": kind = .sftp
        default: return nil
        }

        var s = Session(name: name, kind: kind, folder: folder)
        s.host = field(1)
        s.port = Int(field(2)) ?? kind.defaultPort
        s.username = field(3)
        guard !s.host.isEmpty else { return nil }

        if kind == .ssh {
            let gwHost = field(8)
            if !gwHost.isEmpty {
                s.jumpHost = gwHost
                s.jumpPort = Int(field(9)) ?? 22
                s.jumpUser = field(10)
            }
            s.keyPath = macPath(field(14))
        }
        return s
    }

    /// Converts a Windows-style path from MobaXterm (often through CrossOver,
    /// where Z: is the Mac root) to a Mac path.
    static func macPath(_ p: String) -> String {
        guard !p.isEmpty else { return "" }
        var s = p
        s = s.replacingOccurrences(of: "_ProfileDir_", with: NSHomeDirectory())
        if s.count >= 2, s[s.index(after: s.startIndex)] == ":" {
            s = String(s.dropFirst(2))
        }
        s = s.replacingOccurrences(of: "\\", with: "/")
        return s
    }
}
