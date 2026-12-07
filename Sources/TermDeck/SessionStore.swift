import Foundation
import Combine

/// The session library, shared by every window. Stored as JSON in
/// ~/Library/Application Support/TermDeck/library.json. Passwords never go
/// here; they live in the macOS Keychain (see Vault).
@MainActor
final class SessionStore: ObservableObject {
    static let shared = SessionStore()

    @Published private(set) var library = SessionLibrary()
    @Published var lastError: String?

    private var saveWork: DispatchWorkItem?

    nonisolated static var supportDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TermDeck", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Private to this user (session list, customers, agent socket live here).
        chmod(dir.path, 0o700)
        return dir
    }
    nonisolated static var libraryURL: URL { supportDir.appendingPathComponent("library.json") }
    nonisolated static var logosDir: URL {
        let d = supportDir.appendingPathComponent("logos", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    init() { load() }

    func load() {
        guard let data = try? Data(contentsOf: Self.libraryURL) else { return }
        do {
            library = try JSONDecoder.iso.decode(SessionLibrary.self, from: data)
        } catch {
            // Keep a copy rather than overwrite a file we could not read.
            let backup = Self.libraryURL.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.copyItem(at: Self.libraryURL, to: backup)
            lastError = "Could not read the session library (\(error.localizedDescription)). A copy was kept at \(backup.path)."
        }
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let snapshot = library
        let work = DispatchWorkItem {
            do {
                let data = try JSONEncoder.iso.encode(snapshot)
                try data.write(to: Self.libraryURL, options: .atomic)
                chmod(Self.libraryURL.path, 0o600)
            } catch {
                Task { @MainActor in SessionStore.shared.lastError = "Saving failed: \(error.localizedDescription)" }
            }
        }
        saveWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    func flush() {
        saveWork?.cancel()
        if let data = try? JSONEncoder.iso.encode(library) {
            try? data.write(to: Self.libraryURL, options: .atomic)
        }
    }

    // MARK: Sessions

    func session(_ id: UUID) -> Session? { library.sessions.first { $0.id == id } }

    func upsert(_ s: Session) {
        if let i = library.sessions.firstIndex(where: { $0.id == s.id }) {
            let before = library.sessions[i]
            library.sessions[i] = s
            if Self.meaningfullyChanged(before, s) {
                Activity.log(.admin, "session-edit", "Edited session \(s.name)", session: s, detail: Self.diff(before, s), status: .info)
            }
        } else {
            library.sessions.append(s)
            Activity.log(.admin, "session-create", "Created session \(s.name)", session: s, detail: s.subtitle, status: .info)
        }
        ensureFolder(s.folder)
        scheduleSave()
    }

    func delete(_ id: UUID) {
        if let gone = session(id) {
            Activity.log(.admin, "session-delete", "Deleted session \(gone.name)", session: gone, detail: gone.subtitle, status: .info)
        }
        library.sessions.removeAll { $0.id == id }
        scheduleSave()
    }

    func duplicate(_ id: UUID) -> Session? {
        guard var s = session(id) else { return nil }
        s.id = UUID()
        s.name += " (copy)"
        s.lastUsed = nil
        upsert(s)
        return s
    }

    func move(_ id: UUID, to folder: [String]) {
        guard var s = session(id), s.folder != folder else { return }
        s.folder = folder
        upsert(s)
    }

    /// Remembers the detected OS; not an edit, so nothing is logged.
    func setOS(_ id: UUID, _ key: String) {
        guard let i = library.sessions.firstIndex(where: { $0.id == id }), library.sessions[i].osID != key else { return }
        library.sessions[i].osID = key
        scheduleSave()
    }

    func markUsed(_ id: UUID) {
        guard let i = library.sessions.firstIndex(where: { $0.id == id }) else { return }
        library.sessions[i].lastUsed = Date()
        scheduleSave()
    }

    var recent: [Session] {
        library.sessions.filter { $0.lastUsed != nil }
            .sorted { $0.lastUsed! > $1.lastUsed! }
            .prefix(12).map { $0 }
    }

    // MARK: Folders

    func ensureFolder(_ path: [String]) {
        guard !path.isEmpty else { return }
        for depth in 1...path.count {
            let p = Array(path.prefix(depth))
            if !library.folders.contains(p) { library.folders.append(p) }
        }
    }

    func addFolder(_ path: [String]) {
        Activity.log(.admin, "folder-create", "Created folder \(path.joined(separator: " › "))", status: .info)
        ensureFolder(path)
        scheduleSave()
    }

    func renameFolder(_ path: [String], to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty, !name.isEmpty else { return }
        var newPath = path
        newPath[newPath.count - 1] = name
        Activity.log(.admin, "folder-rename", "Renamed folder \(path.last ?? "") → \(name)", detail: path.joined(separator: " › "), status: .info)
        rebase(from: path, to: newPath)
    }

    func moveFolder(_ path: [String], into parent: [String]) {
        guard !path.isEmpty, !parent.starts(with: path) else { return }
        Activity.log(.admin, "folder-move", "Moved folder \(path.last!) → \(parent.isEmpty ? "top level" : parent.joined(separator: " › "))", status: .info)
        rebase(from: path, to: parent + [path.last!])
    }

    private func rebase(from old: [String], to new: [String]) {
        func remap(_ p: [String]) -> [String] {
            p.starts(with: old) ? new + p.dropFirst(old.count) : p
        }
        library.folders = Array(Set(library.folders.map(remap)).map { $0 }).sorted { $0.lexicographicallyPrecedes($1) }
        var newMeta: [String: FolderMeta] = [:]
        for (k, v) in library.folderMeta {
            let p = k.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            newMeta[FolderNode.key(remap(p))] = v
        }
        library.folderMeta = newMeta
        // A renamed top-level folder stays hidden from AI agents if it was.
        if old.count == 1, new.count == 1 {
            let key = AgentPolicy.defaultsKeys.blocked
            var blocked = UserDefaults.standard.stringArray(forKey: key) ?? []
            if let i = blocked.firstIndex(of: old[0]) { blocked[i] = new[0]; UserDefaults.standard.set(blocked, forKey: key) }
        }
        // A renamed or moved top-level folder keeps its customer profile.
        if old.count == 1, let profile = library.customers.removeValue(forKey: old[0]) {
            if new.count == 1 { library.customers[new[0]] = profile }
        }
        for i in library.sessions.indices {
            library.sessions[i].folder = remap(library.sessions[i].folder)
        }
        ensureFolder(new)
        scheduleSave()
    }

    /// Deletes a folder. Sessions inside move up to the parent folder unless
    /// `deleteSessions` is true.
    func deleteFolder(_ path: [String], deleteSessions: Bool) {
        Activity.log(.admin, "folder-delete", "Deleted folder \(path.joined(separator: " › "))",
                     detail: deleteSessions ? "Sessions inside were deleted too" : "Sessions moved up one level", status: .info)
        let parent = Array(path.dropLast())
        library.folders.removeAll { $0.starts(with: path) }
        if deleteSessions {
            library.sessions.removeAll { $0.folder.starts(with: path) }
        } else {
            for i in library.sessions.indices where library.sessions[i].folder.starts(with: path) {
                library.sessions[i].folder = parent
            }
        }
        scheduleSave()
    }

    // MARK: Activity helpers

    private static func meaningfullyChanged(_ a: Session, _ b: Session) -> Bool {
        var x = a, y = b
        x.lastUsed = nil; y.lastUsed = nil
        x.osID = ""; y.osID = ""
        return x != y
    }

    /// Human-readable list of changed fields (no secrets are stored on Session).
    private static func diff(_ a: Session, _ b: Session) -> String {
        var out: [String] = []
        func chk<T: Equatable>(_ name: String, _ x: T, _ y: T) { if x != y { out.append("\(name): \(x) → \(y)") } }
        chk("name", a.name, b.name); chk("host", a.host, b.host); chk("port", a.port, b.port)
        chk("user", a.username, b.username); chk("key", a.keyPath, b.keyPath)
        chk("folder", a.folder.joined(separator: " › "), b.folder.joined(separator: " › "))
        chk("jump host", a.jumpHost, b.jumpHost); chk("keepalive", a.keepAlive, b.keepAlive)
        chk("startup command", a.startupCommand, b.startupCommand); chk("extra options", a.extraArgs, b.extraArgs)
        if a.icon != b.icon || a.color != b.color { out.append("icon/color changed") }
        if a.notes != b.notes { out.append("notes changed") }
        if a.rdp != b.rdp { out.append("RDP options changed") }
        return out.isEmpty ? "settings changed" : out.joined(separator: "\n")
    }

    // MARK: Folder appearance

    func meta(_ path: [String]) -> FolderMeta { library.folderMeta[FolderNode.key(path)] ?? FolderMeta() }

    func setMeta(_ meta: FolderMeta, for path: [String]) {
        library.folderMeta[FolderNode.key(path)] = meta
        scheduleSave()
    }

    /// Copies an image into the logos folder and returns its file name.
    func importLogo(_ url: URL) -> String? {
        let name = UUID().uuidString + "." + (url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased())
        do {
            try FileManager.default.copyItem(at: url, to: Self.logosDir.appendingPathComponent(name))
            return name
        } catch {
            lastError = "Could not copy the logo: \(error.localizedDescription)"
            return nil
        }
    }

    // MARK: Customers

    func profile(_ folder: String) -> CustomerProfile { library.customers[folder] ?? CustomerProfile() }

    func setProfile(_ p: CustomerProfile, for folder: String) {
        let existed = library.customers[folder] != nil
        library.customers[folder] = p
        Activity.log(.admin, existed ? "customer-edit" : "customer-create",
                     "\(existed ? "Updated" : "Created") customer profile \(p.displayName.ifEmpty(FolderLabel.clean(folder)))", status: .info)
        scheduleSave()
    }

    /// Top-level folders, i.e. customers.
    var customerFolders: [String] {
        Set(library.folders.filter { $0.count == 1 }.map { $0[0] } + library.sessions.compactMap(\.folder.first))
            .sorted { FolderLabel.clean($0).localizedStandardCompare(FolderLabel.clean($1)) == .orderedAscending }
    }

    func sessions(ofCustomer folder: String) -> [Session] {
        library.sessions.filter { $0.folder.first == folder }
    }

    // MARK: Tunnels

    func upsertTunnel(_ t: Tunnel) {
        if let i = library.tunnels.firstIndex(where: { $0.id == t.id }) { library.tunnels[i] = t } else { library.tunnels.append(t) }
        scheduleSave()
    }

    func deleteTunnel(_ id: UUID) {
        library.tunnels.removeAll { $0.id == id }
        scheduleSave()
    }

    // MARK: Tree

    func tree(filter: String = "") -> FolderNode {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        let matching = q.isEmpty ? library.sessions : library.sessions.filter {
            $0.name.lowercased().contains(q) || $0.host.lowercased().contains(q)
                || $0.username.lowercased().contains(q) || $0.folder.joined(separator: " ").lowercased().contains(q)
        }
        var allFolders = Set(library.folders)
        for s in matching where !s.folder.isEmpty {
            for d in 1...s.folder.count { allFolders.insert(Array(s.folder.prefix(d))) }
        }

        func build(_ path: [String]) -> FolderNode {
            let kids = allFolders.filter { $0.count == path.count + 1 && $0.starts(with: path) }
                .sorted { $0.last!.localizedStandardCompare($1.last!) == .orderedAscending }
                .map(build)
            let sess = matching.filter { $0.folder == path }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return FolderNode(path: path, children: q.isEmpty ? kids : kids.filter { $0.totalCount > 0 }, sessions: sess)
        }
        return build([])
    }

    // MARK: Import

    /// Returns (added, skipped).
    @discardableResult
    func importSessions(_ incoming: [Session], folders: [[String]]) -> (Int, Int) {
        var added = 0, skipped = 0
        for f in folders { ensureFolder(f) }
        for s in incoming {
            let dup = library.sessions.contains { $0.folder == s.folder && $0.name == s.name && $0.host == s.host }
            if dup { skipped += 1; continue }
            library.sessions.append(s)
            ensureFolder(s.folder)
            added += 1
        }
        scheduleSave()
        Activity.log(.admin, "import", "Imported \(added) sessions", detail: "\(skipped) already existed · \(folders.count) folders", status: .info)
        return (added, skipped)
    }
}

extension JSONEncoder {
    static var iso: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}

extension JSONDecoder {
    static var iso: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
