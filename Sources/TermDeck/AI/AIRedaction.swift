import Foundation

/// Removes secrets (and optionally IPs/hostnames) from text before it leaves the Mac.
struct Redactor {
    var secrets = true
    var ips = false
    var hostnames = false
    /// Exact hostnames to mask (the session's own host, jump host...).
    var knownHosts: [String] = []

    struct Result { var text: String; var count: Int }

    /// Placeholders shared by every `redact` call on this redactor (and its copies), so one IP or
    /// host is [IP-1] everywhere in a payload: server info, screen, titles and notes.
    final class Placeholders { var ips: [String: String] = [:]; var hosts: [String: String] = [:] }
    var placeholders = Placeholders()

    private static func re(_ p: String, _ o: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: o)
    }

    private static let privateKey = re(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----"#)
    private static let danglingKey = re(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*\z"#)
    /// The tail of a key whose BEGIN line scrolled off (or was not selected).
    private static let headlessKey = re(#"\A(?:(?!-----BEGIN)[\s\S])*?-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----"#)
    /// Two or more lines of nothing but base64, the body of a key, certificate request or token.
    private static let base64Block = re(#"(?m)(?:^[ \t]*[A-Za-z0-9+/]{60,}={0,2}[ \t]*(?:\n|\z)){2,}"#)
    private static let authHeader = re(#"\b(authorization|proxy-authorization)("?\s*[:=]\s*"?)(?:(bearer|basic|token|digest|apikey|api-key|negotiate|ntlm|aws4-hmac-sha256)\s+)?[^\s"',;]+"#, .caseInsensitive)
    private static let cookie = re(#"(?im)^([ \t>"]*(?:set-)?cookie"?\s*:\s*"?)[^\n]+"#)
    /// <password>x</password>, <secret>, <apiKey> … (XML and Tomcat/JBoss/Maven configs).
    private static let xmlSecret = re(#"<((?:[A-Za-z0-9_.-]*:)?[A-Za-z0-9_.-]*(?:password|passwd|secret|token|api[_-]?key|apikey|credential)[A-Za-z0-9_.-]*)(\s[^>]*)?>[^<\n]*</"#, .caseInsensitive)
    /// redis.conf requirepass / masterauth, SQL IDENTIFIED BY / PASSWORD '…', Cisco secret/password <type> <hash>.
    private static let confSecret = re(#"(?im)(\b(?:requirepass|masterauth|key-string|pre-shared-key|snmp-server\s+community|wpa-psk|psk)\s+(?:\d\s+)?)(\S+)"#)
    private static let sqlPass = re(#"(?i)(\b(?:identified\s+(?:with\s+\S+\s+)?by|password)\s+)('[^'\n]*'|"[^"\n]*")"#)
    private static let ciscoSecret = re(#"(?i)(\b(?:secret|password)\s+[0-9]\s+)(\S+)"#)
    /// user:$6$salt$hash: lines from /etc/shadow (and similar crypt(3) hashes).
    private static let shadowHash = re(#"(?m)^([a-z_][a-z0-9_.-]*\$?:)(\$[0-9a-z]{1,3}\$[^:\n]+)"#, .caseInsensitive)
    /// redis-cli -a x, ldapsearch -w x, docker/podman login -p x.
    private static let toolPass = re(#"(\b(?:redis-cli\b[^\n|;&]*?\s-a|ldap[a-z]*\b[^\n|;&]*?\s-w|(?:docker|podman|helm\s+registry)\s+login\b[^\n|;&]*?\s-p)\s+)('[^'\n]*'|"[^"\n]*"|\S+)"#)
    private static let bearer = re(#"\b(bearer)\s+[A-Za-z0-9._~+/=-]{8,}"#, .caseInsensitive)
    private static let urlCreds = re(#"\b([a-z][a-z0-9+.-]*://[^\s:/@]*):([^\s/]+)@"#, .caseInsensitive)
    private static let kv = re(#"\b([A-Za-z0-9_.-]*(?:password|passwd|passphrase|pass|pwd|secret|api[_-]?key|apikey|access[_-]?key|auth[_-]?token|access[_-]?token|refresh[_-]?token|session[_-]?token|token|private[_-]?key|credential)[A-Za-z0-9_.-]*)(["']?\s*[:=]\s*)("[^"\n]*"|'[^'\n]*'|[^\s"'&]+)"#, .caseInsensitive)
    private static let cliFlag = re(#"(--?(?:password|passwd|pass|token|secret|api-key)(?:\s+|=))("[^"\n]*"|'[^'\n]*'|\S+)"#, .caseInsensitive)
    private static let awsKey = re(#"\b(?:AKIA|ASIA|AGPA|AIDA|AROA|ANPA|ANVA|AIPA)[A-Z0-9]{16}\b"#)
    private static let jwt = re(#"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*"#)
    private static let vendorKeys = re(#"\b(?:sk-ant-[A-Za-z0-9_-]{16,}|sk-[A-Za-z0-9_-]{20,}|AIza[0-9A-Za-z_-]{30,}|gh[pousr]_[A-Za-z0-9]{30,}|xox[baprs]-[A-Za-z0-9-]{10,}|glpat-[A-Za-z0-9_-]{16,}|[sr]k_(?:live|test)_[A-Za-z0-9]{16,}|npm_[A-Za-z0-9]{30,}|ya29\.[A-Za-z0-9_-]{20,}|SG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}|xapp-[A-Za-z0-9-]{20,})"#)
    /// mysql -pSECRET, sshpass -p SECRET, curl -u user:SECRET, echo SECRET | sudo -S
    private static let mysqlPass = re(#"(\b(?:mysql|mysqldump|mysqladmin|mariadb|mariadb-dump)\b[^\n|;&]*?\s-p)(?!\s)('[^'\n]*'|"[^"\n]*"|\S+)"#)
    private static let sshpass = re(#"(\bsshpass\s+-p\s*)('[^'\n]*'|"[^"\n]*"|\S+)"#)
    private static let userPass = re(#"((?:\s|^)(?:-u|--user)\s+[^\s:]+:)('[^'\n]*'|"[^"\n]*"|\S+)"#)
    private static let sudoPipe = re(#"(\becho\s+)('[^'\n]*'|"[^"\n]*"|\S+)(\s*\|\s*sudo\s+-S)"#)
    private static let ipv4 = re(#"\b(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)\b"#)
    private static let fqdn = re(#"\b(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+(?:com|net|org|io|dev|cloud|local|lan|internal|corp|intra|home|co|et|uk|de|fr|us|eu|app|biz|info|edu|gov|mil|ae|sa|ke|za)\b"#, .caseInsensitive)

    func redact(_ input: String) -> Result {
        var s = input
        var n = 0
        func sub(_ r: NSRegularExpression, _ f: (NSTextCheckingResult, NSString) -> String) {
            let ns = s as NSString
            let ms = r.matches(in: s, range: NSRange(location: 0, length: ns.length))
            guard !ms.isEmpty else { return }
            var out = ""
            var last = 0
            for m in ms {
                out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                out += f(m, ns)
                last = m.range.location + m.range.length
            }
            out += ns.substring(from: last)
            n += ms.count
            s = out
        }
        if secrets {
            sub(Self.privateKey) { _, _ in "[REDACTED PRIVATE KEY]" }
            sub(Self.danglingKey) { _, _ in "[REDACTED PRIVATE KEY]" }
            sub(Self.headlessKey) { _, _ in "[REDACTED PRIVATE KEY]" }
            sub(Self.base64Block) { _, _ in "[REDACTED BASE64 BLOCK]\n" }
            sub(Self.cookie) { m, ns in ns.substring(with: m.range(at: 1)) + "[REDACTED]" }
            sub(Self.xmlSecret) { m, ns in
                let attrs = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : ""
                return "<" + ns.substring(with: m.range(at: 1)) + attrs + ">[REDACTED]</"
            }
            sub(Self.shadowHash) { m, ns in ns.substring(with: m.range(at: 1)) + "[REDACTED HASH]" }
            sub(Self.authHeader) { m, ns in
                let scheme = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)) + " " : ""
                return ns.substring(with: m.range(at: 1)) + ns.substring(with: m.range(at: 2)) + scheme + "[REDACTED]"
            }
            sub(Self.bearer) { m, ns in ns.substring(with: m.range(at: 1)) + " [REDACTED]" }
            sub(Self.urlCreds) { m, ns in ns.substring(with: m.range(at: 1)) + ":[REDACTED]@" }
            sub(Self.kv) { m, ns in
                let v = ns.substring(with: m.range(at: 3))
                if v.hasPrefix("[REDACTED") { n -= 1; return ns.substring(with: m.range) }
                return ns.substring(with: m.range(at: 1)) + ns.substring(with: m.range(at: 2)) + "[REDACTED]"
            }
            sub(Self.cliFlag) { m, ns in
                if ns.substring(with: m.range(at: 2)).hasPrefix("[REDACTED") { n -= 1; return ns.substring(with: m.range) }
                return ns.substring(with: m.range(at: 1)) + "[REDACTED]"
            }
            for r in [Self.mysqlPass, Self.sshpass, Self.userPass, Self.toolPass, Self.confSecret, Self.sqlPass, Self.ciscoSecret] {
                sub(r) { m, ns in
                    if ns.substring(with: m.range(at: 2)).hasPrefix("[REDACTED") { n -= 1; return ns.substring(with: m.range) }
                    return ns.substring(with: m.range(at: 1)) + "[REDACTED]"
                }
            }
            sub(Self.sudoPipe) { m, ns in ns.substring(with: m.range(at: 1)) + "[REDACTED]" + ns.substring(with: m.range(at: 3)) }
            sub(Self.awsKey) { _, _ in "[REDACTED AWS KEY]" }
            sub(Self.jwt) { _, _ in "[REDACTED JWT]" }
            sub(Self.vendorKeys) { _, _ in "[REDACTED KEY]" }
        }
        let ph = placeholders
        if ips {
            sub(Self.ipv4) { m, ns in
                let ip = ns.substring(with: m.range)
                if ip.hasPrefix("127.") || ip == "0.0.0.0" || ip == "255.255.255.255" { n -= 1; return ip }
                if let e = ph.ips[ip] { return e }
                let p = "[IP-\(ph.ips.count + 1)]"
                ph.ips[ip] = p
                return p
            }
        }
        if hostnames {
            func tag(_ h: String) -> String {
                let k = h.lowercased()
                if let e = ph.hosts[k] { return e }
                let p = "[HOST-\(ph.hosts.count + 1)]"
                ph.hosts[k] = p
                return p
            }
            for h in knownHosts where h.count > 2 && !h.allSatisfy({ $0.isNumber || $0 == "." }) {
                let esc = NSRegularExpression.escapedPattern(for: h)
                if let r = try? NSRegularExpression(pattern: "\\b\(esc)\\b", options: .caseInsensitive) {
                    sub(r) { m, ns in tag(ns.substring(with: m.range)) }
                }
            }
            sub(Self.fqdn) { m, ns in tag(ns.substring(with: m.range)) }
        }
        return Result(text: s, count: n)
    }
}
