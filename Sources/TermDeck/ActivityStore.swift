import Foundation
import SQLite3

/// What TermDeck itself did on this Mac. Terminal commands typed by the user
/// are NOT captured here; server-side audit logs are a separate thing.
struct ActivityEvent: Identifiable, Hashable {
    enum Kind: String, CaseIterable, Identifiable {
        case connection, file, tunnel, terminal, admin, ai
        var id: String { rawValue }
        var label: String {
            switch self {
            case .connection: "Connections"
            case .file: "Files"
            case .tunnel: "Tunnels"
            case .terminal: "Terminal"
            case .admin: "Changes"
            case .ai: "AI"
            }
        }
        var symbol: String {
            switch self {
            case .connection: "bolt.horizontal"
            case .file: "doc"
            case .tunnel: "point.3.connected.trianglepath.dotted"
            case .terminal: "terminal"
            case .admin: "slider.horizontal.3"
            case .ai: "sparkles"
            }
        }
    }
    enum Status: String { case ok, failed, info }

    var id: Int64 = 0
    var time: Date = Date()
    var kind: Kind
    var action: String
    var title: String
    var detail: String = ""
    var status: Status = .ok
    var sessionID: UUID?
    var sessionName: String = ""
    var customer: String = ""
    var host: String = ""
    var proto: String = ""
    var bytes: Int64? = nil
    var duration: TimeInterval? = nil
    /// Groups the events of one connection attempt (connect → disconnect).
    var connectionID: String = ""
    var note: String = ""
    var ticket: String = ""
}

struct ActivityQuery: Equatable {
    var text = ""
    var kinds: Set<ActivityEvent.Kind> = []
    var customer = ""
    var sessionID: UUID?
    var failuresOnly = false
    var since: Date?
    var limit = 2000
}

/// SQLite-backed activity log at ~/Library/Application Support/TermDeck/activity.sqlite.
/// All access goes through one serial queue.
final class ActivityStore: @unchecked Sendable {
    static let shared = ActivityStore(path: SessionStore.supportDir.appendingPathComponent("activity.sqlite").path)

    static let didChange = Notification.Name("TermDeckActivityChanged")

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "termdeck.activity")
    private static let TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String) {
        queue.sync {
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
                db = nil; return
            }
            chmod(path, 0o600)
            exec("PRAGMA journal_mode=WAL;")
            exec("""
            CREATE TABLE IF NOT EXISTS events(
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              ts REAL NOT NULL, kind TEXT NOT NULL, action TEXT NOT NULL,
              title TEXT NOT NULL, detail TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'ok',
              session_id TEXT, session_name TEXT NOT NULL DEFAULT '', customer TEXT NOT NULL DEFAULT '',
              host TEXT NOT NULL DEFAULT '', proto TEXT NOT NULL DEFAULT '',
              bytes INTEGER, duration REAL, connection_id TEXT NOT NULL DEFAULT '',
              note TEXT NOT NULL DEFAULT '', ticket TEXT NOT NULL DEFAULT '');
            CREATE INDEX IF NOT EXISTS events_ts ON events(ts);
            CREATE INDEX IF NOT EXISTS events_session ON events(session_id);
            CREATE INDEX IF NOT EXISTS events_customer ON events(customer);
            """)
        }
    }

    deinit { if let db { sqlite3_close(db) } }

    var isOpen: Bool { db != nil }

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    // MARK: Write

    /// Records an event in the background and notifies observers.
    func record(_ e: ActivityEvent) {
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            let sql = """
            INSERT INTO events(ts,kind,action,title,detail,status,session_id,session_name,customer,host,proto,bytes,duration,connection_id,note,ticket)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(st) }
            sqlite3_bind_double(st, 1, e.time.timeIntervalSince1970)
            self.bind(st, 2, e.kind.rawValue); self.bind(st, 3, e.action); self.bind(st, 4, e.title)
            self.bind(st, 5, e.detail); self.bind(st, 6, e.status.rawValue)
            if let s = e.sessionID { self.bind(st, 7, s.uuidString) } else { sqlite3_bind_null(st, 7) }
            self.bind(st, 8, e.sessionName); self.bind(st, 9, e.customer); self.bind(st, 10, e.host); self.bind(st, 11, e.proto)
            if let b = e.bytes { sqlite3_bind_int64(st, 12, b) } else { sqlite3_bind_null(st, 12) }
            if let d = e.duration { sqlite3_bind_double(st, 13, d) } else { sqlite3_bind_null(st, 13) }
            self.bind(st, 14, e.connectionID); self.bind(st, 15, e.note); self.bind(st, 16, e.ticket)
            sqlite3_step(st)
            DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
        }
    }

    func update(id: Int64, note: String, ticket: String) {
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE events SET note=?, ticket=? WHERE id=?", -1, &st, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(st) }
            self.bind(st, 1, note); self.bind(st, 2, ticket); sqlite3_bind_int64(st, 3, id)
            sqlite3_step(st)
            DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
        }
    }

    /// Deletes events older than `days` (0 = keep forever). Returns rows deleted.
    @discardableResult
    func purge(olderThanDays days: Int) -> Int {
        guard days > 0 else { return 0 }
        return queue.sync {
            guard let db else { return 0 }
            let cutoff = Date().addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970
            exec("DELETE FROM events WHERE ts < \(cutoff)")
            return Int(sqlite3_changes(db))
        }
    }

    func clearAll() {
        queue.sync { _ = exec("DELETE FROM events") }
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    /// Waits until queued writes are on disk (tests, quitting).
    func flush() { queue.sync {} }

    // MARK: Read

    func query(_ q: ActivityQuery) -> [ActivityEvent] {
        queue.sync {
            guard let db else { return [] }
            var clauses: [String] = []
            var args: [Any] = []
            if !q.kinds.isEmpty {
                clauses.append("kind IN (" + q.kinds.map { _ in "?" }.joined(separator: ",") + ")")
                args += q.kinds.map(\.rawValue)
            }
            if !q.customer.isEmpty { clauses.append("customer = ?"); args.append(q.customer) }
            if let s = q.sessionID { clauses.append("session_id = ?"); args.append(s.uuidString) }
            if q.failuresOnly { clauses.append("status = 'failed'") }
            if let since = q.since { clauses.append("ts >= ?"); args.append(since.timeIntervalSince1970) }
            let t = q.text.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty {
                clauses.append("(title LIKE ? OR detail LIKE ? OR session_name LIKE ? OR host LIKE ? OR customer LIKE ? OR note LIKE ? OR ticket LIKE ?)")
                args += Array(repeating: "%\(t)%", count: 7)
            }
            let sql = "SELECT id,ts,kind,action,title,detail,status,session_id,session_name,customer,host,proto,bytes,duration,connection_id,note,ticket FROM events"
                + (clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND "))
                + " ORDER BY ts DESC, id DESC LIMIT \(q.limit)"
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(st) }
            for (i, a) in args.enumerated() {
                if let s = a as? String { bind(st, Int32(i + 1), s) }
                else if let d = a as? Double { sqlite3_bind_double(st, Int32(i + 1), d) }
            }
            var out: [ActivityEvent] = []
            while sqlite3_step(st) == SQLITE_ROW {
                func text(_ c: Int32) -> String { sqlite3_column_text(st, c).map { String(cString: $0) } ?? "" }
                var e = ActivityEvent(kind: ActivityEvent.Kind(rawValue: text(2)) ?? .admin, action: text(3), title: text(4))
                e.id = sqlite3_column_int64(st, 0)
                e.time = Date(timeIntervalSince1970: sqlite3_column_double(st, 1))
                e.detail = text(5)
                e.status = ActivityEvent.Status(rawValue: text(6)) ?? .info
                e.sessionID = UUID(uuidString: text(7))
                e.sessionName = text(8); e.customer = text(9); e.host = text(10); e.proto = text(11)
                if sqlite3_column_type(st, 12) != SQLITE_NULL { e.bytes = sqlite3_column_int64(st, 12) }
                if sqlite3_column_type(st, 13) != SQLITE_NULL { e.duration = sqlite3_column_double(st, 13) }
                e.connectionID = text(14); e.note = text(15); e.ticket = text(16)
                out.append(e)
            }
            return out
        }
    }

    func customers() -> [String] {
        queue.sync {
            guard let db else { return [] }
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT DISTINCT customer FROM events WHERE customer != '' ORDER BY customer", -1, &st, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(st) }
            var out: [String] = []
            while sqlite3_step(st) == SQLITE_ROW { if let c = sqlite3_column_text(st, 0) { out.append(String(cString: c)) } }
            return out
        }
    }

    private func bind(_ st: OpaquePointer?, _ i: Int32, _ s: String) {
        sqlite3_bind_text(st, i, s, -1, Self.TRANSIENT)
    }
}

// MARK: - Convenience recording API

enum Activity {
    /// Off for headless runs (self-tests, --list, …) so they never touch your history.
    nonisolated(unsafe) static var enabled = true
    static func customer(of s: Session) -> String {
        guard let f = s.folder.first else { return "" }
        return FolderLabel.clean(f)
    }

    static func event(_ kind: ActivityEvent.Kind, _ action: String, _ title: String, session: Session? = nil,
                      detail: String = "", status: ActivityEvent.Status = .ok, bytes: Int64? = nil,
                      duration: TimeInterval? = nil, connectionID: String = "") -> ActivityEvent {
        var e = ActivityEvent(kind: kind, action: action, title: title, detail: detail, status: status,
                              bytes: bytes, duration: duration, connectionID: connectionID)
        if let s = session {
            e.sessionID = s.id
            e.sessionName = s.name.isEmpty ? s.subtitle : s.name
            e.customer = customer(of: s)
            e.host = s.host
            e.proto = s.kind.label
        }
        return e
    }

    static func log(_ kind: ActivityEvent.Kind, _ action: String, _ title: String, session: Session? = nil,
                    detail: String = "", status: ActivityEvent.Status = .ok, bytes: Int64? = nil,
                    duration: TimeInterval? = nil, connectionID: String = "") {
        guard enabled else { return }
        ActivityStore.shared.record(event(kind, action, title, session: session, detail: detail, status: status,
                                          bytes: bytes, duration: duration, connectionID: connectionID))
    }

    static func formatDuration(_ d: TimeInterval) -> String {
        let s = Int(d)
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        if s < 86400 { return "\(s / 3600)h \((s % 3600) / 60)m" }
        return "\(s / 86400)d \((s % 86400) / 3600)h"
    }
}

// MARK: - Self-test (`TermDeck --activity-selftest`)

enum ActivitySelfTest {
    @MainActor static func run() -> Int32 {
        var ok = true
        func check(_ n: String, _ c: Bool) { print((c ? "PASS " : "FAIL ") + n); ok = ok && c }
        let path = NSTemporaryDirectory() + "td-activity-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = ActivityStore(path: path)
        check("database opens", store.isOpen)
        let perms = (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) ?? 0
        check("database file is private (0600)", perms == 0o600)

        var s = Session(name: "Staging API", kind: .ssh, host: "203.0.113.93", port: 22, username: "ubuntu")
        s.folder = ["Acme  [VPN: WARP]", "Shop"]
        let old = Activity.event(.connection, "connect", "Connected to Staging API", session: s)
        var o = old; o.time = Date().addingTimeInterval(-40 * 86400)
        store.record(o)
        store.record(Activity.event(.connection, "connect", "Connected to Staging API", session: s, connectionID: "c1"))
        store.record(Activity.event(.connection, "close", "Closed Staging API", session: s, duration: 3725, connectionID: "c1"))
        store.record(Activity.event(.connection, "fail", "Failed to connect to Branch DC1", detail: "user@10.0.0.1\nConnection timed out", status: .failed))
        store.record(Activity.event(.file, "upload", "Uploaded app.jar", session: s, bytes: 5_700_000))
        store.record(Activity.event(.admin, "session-edit", "Edited session Staging API", session: s, detail: "port: 22 → 2222", status: .info))
        store.flush()

        check("customer derived from top folder (VPN tag stripped)", store.query(ActivityQuery()).first?.customer == "Acme")
        check("all 6 events stored", store.query(ActivityQuery()).count == 6)
        check("filter by type", store.query(ActivityQuery(kinds: [.file])).count == 1)
        check("failures only", store.query(ActivityQuery(failuresOnly: true)).map(\.title) == ["Failed to connect to Branch DC1"])
        check("filter by customer", store.query(ActivityQuery(customer: "Acme")).count == 5)
        check("filter by session", store.query(ActivityQuery(sessionID: s.id)).count == 5)
        check("search matches detail text", store.query(ActivityQuery(text: "timed out")).count == 1)
        check("date range excludes old events", store.query(ActivityQuery(since: Date().addingTimeInterval(-7 * 86400))).count == 5)
        check("customers list", store.customers() == ["Acme"])

        if let id = store.query(ActivityQuery(kinds: [.file])).first?.id {
            store.update(id: id, note: "deployed hotfix", ticket: "OPS-248")
            store.flush()
            let e = store.query(ActivityQuery(text: "OPS-248")).first
            check("note and ticket saved and searchable", e?.note == "deployed hotfix" && e?.ticket == "OPS-248")
        }

        let all = store.query(ActivityQuery())
        let csv = ActivityViewModel.csv(all)
        let records = csv.components(separatedBy: "\n").filter { $0.hasPrefix("\"20") }.count
        check("CSV export has header + 6 records, quotes intact", csv.hasPrefix("time,type,") && records == 6 && csv.contains("\"port: 22 → 2222\""))
        let md = ActivityViewModel.markdown(all, title: "test")
        check("Markdown export marks failures and says commands aren't recorded", md.contains("❌ Failed to connect") && md.contains("not recorded"))

        check("purge removes events older than 30 days", store.purge(olderThanDays: 30) == 1 && store.query(ActivityQuery()).count == 5)

        print(ok ? "ALL PASS" : "SOME FAILED")
        return ok ? 0 : 1
    }
}
