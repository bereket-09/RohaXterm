import AppKit
import SwiftUI

/// A distro / OS logo (Simple Icons path data, drawn in the brand colour).
struct OSLogo {
    let key: String
    let name: String
    let hex: String
    let path: String

    static func of(_ key: String) -> OSLogo? { key.isEmpty ? nil : all[key] }

    var color: Color { Self.color(hex) }

    static func color(_ hex: String) -> Color {
        let v = UInt32(hex, radix: 16) ?? 0
        return Color(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    /// Brand colour nudged so the logo stays readable: lighter on dark backgrounds, darker on light ones.
    func readableHex(dark: Bool) -> String {
        let v = UInt32(hex, radix: 16) ?? 0
        var r = Double(v >> 16 & 0xFF), g = Double(v >> 8 & 0xFF), b = Double(v & 0xFF)
        let lum = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255
        // Pull luminance up to 0.66 on dark backgrounds, down to 0.55 on light ones.
        let mix: (Double, Double)? = dark ? (lum < 0.66 ? (255, (0.66 - lum) / (1 - lum)) : nil)
                                          : (lum > 0.55 ? (0, (lum - 0.55) / lum) : nil)
        if let (to, t) = mix { r += (to - r) * t; g += (to - g) * t; b += (to - b) * t }
        return String(format: "%02X%02X%02X", Int(r), Int(g), Int(b))
    }

    private static var cache: [String: NSImage] = [:]

    /// The logo as an image; `tint` overrides the brand colour (e.g. white on a coloured tile).
    @MainActor func image(tint: String? = nil) -> NSImage? {
        let fill = tint ?? hex
        let id = key + fill
        if let i = Self.cache[id] { return i }
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\"><path fill=\"#\(fill)\" d=\"\(path)\"/></svg>"
        guard let img = NSImage(data: Data(svg.utf8)) else { return nil }
        Self.cache[id] = img
        return img
    }

    // MARK: Detection

    /// The script that tells which OS a server runs: os-release, then the issue / release files, then uname.
    static let detectScript = """
    echo "@@osrel"; ( . /etc/os-release 2>/dev/null && printf 'ID=%s\\nLIKE=%s\\nNAME=%s\\n' "$ID" "$ID_LIKE" "$PRETTY_NAME" )
    echo "@@issue"; for f in /etc/issue /etc/redhat-release /etc/system-release /etc/SuSE-release; do [ -r "$f" ] && head -n 3 "$f"; done
    echo "@@uname"; uname -s 2>/dev/null
    echo "@@end"
    """

    /// Logo key from the output of `detectScript`; nil if nothing is recognisable.
    static func detect(output: String) -> String? {
        var id = "", like = "", name = "", issue = "", uname = "", section = ""
        for raw in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("@@") { section = line; continue }
            switch section {
            case "@@osrel":
                if line.hasPrefix("ID=") { id = String(line.dropFirst(3)) }
                else if line.hasPrefix("LIKE=") { like = String(line.dropFirst(5)) }
                else if line.hasPrefix("NAME=") { name = String(line.dropFirst(5)) }
            case "@@issue": issue += line + "\n"
            case "@@uname": if uname.isEmpty { uname = line }
            default: break
            }
        }
        return key(id: id, like: like, text: name + "\n" + issue, uname: uname)
    }

    static func key(id: String, like: String = "", text: String = "", uname: String = "") -> String? {
        let clean = { (s: String) in s.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")) }
        if let k = byID[clean(id)] { return k }
        let ids = clean(id)
        if ids.hasPrefix("opensuse") { return "opensuse" }
        if ids.hasPrefix("sles") || ids.hasPrefix("sled") { return "suse" }
        // Text of /etc/issue, redhat-release and friends (older servers have no os-release).
        if let k = fromText(text) { return k }
        for l in clean(like).split(separator: " ").map(String.init) {
            switch l {
            case "rhel", "fedora", "centos": return "redhat"
            case "debian": return "debian"
            case "ubuntu": return "ubuntu"
            case "arch": return "archlinux"
            case "suse", "opensuse": return "suse"
            case "gentoo": return "gentoo"
            default: continue
            }
        }
        switch clean(uname) {
        case "linux": return "linux"
        case "darwin": return "apple"
        case "freebsd": return "freebsd"
        default: break
        }
        if text.lowercased().contains("windows") { return "windows" }
        return nil
    }

    static func fromText(_ text: String) -> String? {
        let t = text.lowercased()
        guard !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let order: [(String, String)] = [
            ("ubuntu", "ubuntu"), ("linux mint", "linuxmint"), ("pop!_os", "popos"), ("kali", "kalilinux"),
            ("raspbian", "raspberrypi"), ("debian", "debian"),
            ("centos", "centos"), ("rocky", "rockylinux"), ("almalinux", "almalinux"), ("oracle", "oracle"),
            ("amazon linux", "amazon"), ("fedora", "fedora"), ("red hat", "redhat"), ("rhel", "redhat"),
            ("opensuse", "opensuse"), ("suse", "suse"), ("alpine", "alpinelinux"), ("arch linux", "archlinux"),
            ("manjaro", "manjaro"), ("gentoo", "gentoo"), ("nixos", "nixos"), ("freebsd", "freebsd"),
        ]
        return order.first { t.contains($0.0) }?.1
    }

    private static let byID: [String: String] = [
        "debian": "debian", "ubuntu": "ubuntu", "raspbian": "raspberrypi", "linuxmint": "linuxmint", "pop": "popos",
        "kali": "kalilinux", "rhel": "redhat", "redhat": "redhat", "centos": "centos", "rocky": "rockylinux",
        "almalinux": "almalinux", "fedora": "fedora", "ol": "oracle", "amzn": "amazon", "arch": "archlinux",
        "archarm": "archlinux", "manjaro": "manjaro", "alpine": "alpinelinux", "gentoo": "gentoo", "nixos": "nixos",
        "freebsd": "freebsd", "suse": "suse", "macos": "apple",
    ]
}

/// Reads a server's OS once per connection and remembers it on the saved session.
enum OSDetect {
    /// SSH: runs the detect script over the tab's own connection (no new login).
    static func run(_ s: Session) {
        guard s.kind == .ssh else { return }
        Task.detached(priority: .utility) {
            guard let out = await LocalRun.run(SSHCommand.ssh, SSHCommand.muxExecArgs(s), env: SSHCommand.muxEnvironment(),
                                               stdin: Data(OSLogo.detectScript.utf8), timeout: 15),
                  out.contains("@@end"), let key = OSLogo.detect(output: out) else { return }
            await MainActor.run { SessionStore.shared.setOS(s.id, key) }
        }
    }

    /// SSM: the cloud read already has PRETTY_NAME; no extra session.
    @MainActor static func remember(_ s: Session, prettyName: String) {
        guard let key = OSLogo.fromText(prettyName) ?? OSLogo.key(id: "", text: prettyName) else { return }
        SessionStore.shared.setOS(s.id, key)
    }
}

/// Logo of a detected OS inside the session badge's tile.
struct OSLogoMark: View {
    let logo: OSLogo
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let img = logo.image(tint: logo.readableHex(dark: scheme == .dark)) {
            Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        }
    }
}
