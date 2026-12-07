import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct RemoteEntry: Identifiable, Hashable {
    var name: String
    var isDirectory: Bool
    var isLink: Bool
    var size: Int64
    var permissions: String
    var owner: String
    var modified: String
    var id: String { name }
}

enum SFTPError: LocalizedError {
    case failed(String)
    var errorDescription: String? {
        switch self { case .failed(let s): s }
    }
}

/// Runs /usr/bin/sftp in batch mode over the session's ControlMaster socket.
struct SFTPRunner {
    let session: Session

    private func run(_ exe: String, _ args: [String], stdin: String? = nil, env: [String: String]) async throws -> (Int32, String, String) {
        try await withCheckedThrowingContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            p.environment = env
            let out = Pipe(), err = Pipe(), inp = Pipe()
            p.standardOutput = out
            p.standardError = err
            p.standardInput = inp
            let outData = LockedData(), errData = LockedData()
            let group = DispatchGroup()
            group.enter(); group.enter()
            out.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; group.leave() } else { outData.append(d) }
            }
            err.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; group.leave() } else { errData.append(d) }
            }
            p.terminationHandler = { proc in
                group.notify(queue: .global()) {
                    cont.resume(returning: (proc.terminationStatus,
                                            String(decoding: outData.value, as: UTF8.self),
                                            String(decoding: errData.value, as: UTF8.self)))
                }
            }
            do {
                try p.run()
                if let stdin { inp.fileHandleForWriting.writeQuietly(Data(stdin.utf8)) }
                try? inp.fileHandleForWriting.close()
            } catch {
                cont.resume(throwing: error)
            }
        }
    }

    func masterIsUp() async -> Bool {
        let env = SSHCommand.environment(for: session)
        return ((try? await run(SSHCommand.ssh, SSHCommand.checkArgs(session), env: env))?.0 ?? 1) == 0
    }

    /// Makes sure a master connection exists (logging in through askpass if needed).
    func ensureMaster() async throws {
        let env = SSHCommand.environment(for: session)
        if await masterIsUp() { return }
        let (code, _, err) = try await run(SSHCommand.ssh, SSHCommand.masterArgs(session), env: env)
        if code != 0 {
            throw SFTPError.failed(err.trimmingCharacters(in: .whitespacesAndNewlines).ifEmpty("Could not connect to \(session.host)"))
        }
    }

    func batch(_ commands: [String]) async throws -> String {
        // One command per line: a newline (or CR/NUL) inside a name would start a new sftp
        // command — including `!cmd`, which runs on this Mac.
        guard commands.allSatisfy({ !$0.unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0.value == 0 } }) else {
            throw SFTPError.failed("A file or folder name contains a line break, which RohaXterm refuses to send to sftp.")
        }
        let env = SSHCommand.environment(for: session)
        let script = commands.joined(separator: "\n") + "\n"
        let (code, out, err) = try await run(SSHCommand.sftp, SSHCommand.sftpArgs(session), stdin: script, env: env)
        if code != 0 {
            throw SFTPError.failed(err.trimmingCharacters(in: .whitespacesAndNewlines).ifEmpty("sftp exited with \(code)"))
        }
        return out
    }

    /// sftp quoting: backslash, quote, and glob characters (sftp expands * ? [ ] even inside quotes,
    /// so deleting a file named "*" would otherwise delete everything in the folder).
    static func quote(_ path: String, glob: Bool = true) -> String {
        var out = "\""
        for ch in path {
            if "\\\"".contains(ch) || (glob && "*?[]".contains(ch)) { out.append("\\") }
            out.append(ch)
        }
        return out + "\""
    }

    /// A name from a server listing that is safe to use as a local file name.
    static func safeLocalName(_ name: String) -> String? {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              name.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else { return nil }
        return name
    }

    func list(_ path: String) async throws -> (String, [RemoteEntry]) {
        let target = path.isEmpty ? "." : path
        let out = try await batch(["cd \(Self.quote(target, glob: false))", "pwd", "ls -la"])
        var cwd = target
        var entries: [RemoteEntry] = []
        for line in out.components(separatedBy: "\n") {
            if line.hasPrefix("Remote working directory: ") {
                cwd = String(line.dropFirst("Remote working directory: ".count))
                continue
            }
            if let e = Self.parseLS(line), e.name != ".", e.name != ".." { entries.append(e) }
        }
        entries.sort {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return (cwd, entries)
    }

    private static let lsRegex = try! NSRegularExpression(
        pattern: #"^([dlcbps-][rwxsStTl-]{9}[@+.]?)\s+\S+\s+(\S+)\s+(\S+)\s+(\d+)\s+(\w{3}\s+\d+\s+(?:\d{1,2}:\d{2}|\d{4}))\s(.+)$"#)

    static func parseLS(_ line: String) -> RemoteEntry? {
        let ns = line as NSString
        guard let m = lsRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let perms = ns.substring(with: m.range(at: 1))
        var name = ns.substring(with: m.range(at: 6))
        let isLink = perms.hasPrefix("l")
        if isLink, let r = name.range(of: " -> ") { name = String(name[..<r.lowerBound]) }
        // A hostile server could list "../../x" or names with control characters.
        guard name == "." || name == ".." || SFTPRunner.safeLocalName(name) != nil else { return nil }
        return RemoteEntry(name: name,
                           isDirectory: perms.hasPrefix("d"),
                           isLink: isLink,
                           size: Int64(ns.substring(with: m.range(at: 4))) ?? 0,
                           permissions: perms,
                           owner: ns.substring(with: m.range(at: 2)),
                           modified: ns.substring(with: m.range(at: 5)))
    }
}

/// State for one file browser (the sidebar of an SSH tab, or an SFTP tab).
@MainActor
final class RemoteFilesModel: ObservableObject {
    @Published var path = ""
    @Published var entries: [RemoteEntry] = []
    @Published var loading = false
    @Published var error: String?
    @Published var transfers: [String] = []
    @Published var selection = Set<String>()

    let session: Session
    weak var tab: TabItem?
    private var runner: SFTPRunner { SFTPRunner(session: session) }
    private var started = false
    private var watcher: Timer?
    /// Files opened with Open / Edit: local copy → remote path, the local mtime last uploaded
    /// (or downloaded), and the server's size + date at that point, to spot edits made by others.
    private struct Watched { var remote: String; var mtime: Date; var remoteStamp: String? }
    private var watched: [String: Watched] = [:]
    private var saving = Set<String>()

    init(session: Session, tab: TabItem?) {
        self.session = session
        self.tab = tab
    }

    func connectWhenReady() {
        guard !started else { return }
        started = true
        Task {
            if session.kind == .ssh {
                // The terminal owns the login. Wait for its master socket rather
                // than logging in a second time (which would ask twice).
                loading = true
                for _ in 0..<180 {
                    if await runner.masterIsUp() { break }
                    if case .ended = tab?.status ?? .connected { loading = false; return }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            await connect()
        }
    }

    /// Lets the browser reconnect after the terminal's session ends and restarts.
    func reset() { started = false }

    func connect() async {
        loading = true
        error = nil
        do {
            try await runner.ensureMaster()
            try await load(path)
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    func load(_ p: String) async throws {
        loading = true
        defer { loading = false }
        let (cwd, list) = try await runner.list(p)
        if p.isEmpty, home == nil { home = cwd }
        path = cwd
        entries = list
        selection.removeAll()
        error = nil
    }

    var visibleEntries: [RemoteEntry] {
        AppSettings.shared.showHiddenFiles ? entries : entries.filter { !$0.name.hasPrefix(".") }
    }

    func go(_ p: String) {
        Task {
            do { try await load(p) } catch { self.error = error.localizedDescription }
        }
    }

    func refresh() {
        if !started { started = true; Task { await connect() } } else { go(path) }
    }

    func up() { go(path == "/" ? "/" : (path as NSString).deletingLastPathComponent.ifEmpty("/")) }

    /// The login folder (where sftp starts), learned from the first listing.
    var home: String?
    /// The terminal's current folder as last seen (absolute, or relative to home).
    var terminalDirectory: String?

    func follow(_ p: String) {
        guard p != path, started else { return }
        go(p)
    }

    func full(_ name: String) -> String { (path as NSString).appendingPathComponent(name) }

    /// Double-click: folders and links are entered; files open only when
    /// "Open files on double-click" is on (Settings → Files).
    func activate(_ e: RemoteEntry) {
        if e.isDirectory || e.isLink { go(full(e.name)) }
        else if UserDefaults.standard.bool(forKey: "openFilesOnDoubleClick") { edit(e) }
    }

    func open(_ e: RemoteEntry) {
        if e.isDirectory || e.isLink { go(full(e.name)) } else { edit(e) }
    }

    /// What to record in the Activity Center for one file operation.
    struct FileActivity { let action: String; let title: String; var detail = ""; var bytes: Int64? = nil }

    private func perform(_ label: String, _ cmds: [String], reload: Bool = true, activity: FileActivity? = nil,
                         done: ((Bool) -> Void)? = nil) {
        transfers.append(label)
        let started = Date()
        Task {
            defer { transfers.removeAll { $0 == label } }
            do {
                _ = try await runner.batch(cmds)
                done?(true)
                if let a = activity {
                    Activity.log(.file, a.action, a.title, session: session, detail: a.detail, bytes: a.bytes,
                                 duration: Date().timeIntervalSince(started))
                }
                if reload { try await load(path) }
            } catch {
                done?(false)
                self.error = "\(label): \(error.localizedDescription)"
                if let a = activity {
                    Activity.log(.file, a.action, a.title + " — failed", session: session,
                                 detail: [a.detail, error.localizedDescription].filter { !$0.isEmpty }.joined(separator: "\n"),
                                 status: .failed, bytes: a.bytes)
                }
            }
        }
    }

    private static func localSize(_ u: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        var total: Int64 = 0
        if let en = fm.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let f as URL in en { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
        return total
    }

    func download(_ names: [String]) {
        let dest = AppSettings.shared.downloadFolder
        let cmds = names.map { "get -r \(SFTPRunner.quote(full($0))) \(SFTPRunner.quote(dest))" }
        let size = entries.filter { names.contains($0.name) && !$0.isDirectory }.reduce(Int64(0)) { $0 + $1.size }
        perform("Downloading \(names.count == 1 ? names[0] : "\(names.count) items")", cmds, reload: false,
                activity: FileActivity(action: "download",
                                       title: "Downloaded \(names.count == 1 ? names[0] : "\(names.count) items")",
                                       detail: names.map(full).joined(separator: "\n") + "\n→ \(dest)",
                                       bytes: size > 0 ? size : nil))
        Task {
            while transfers.contains(where: { $0.hasPrefix("Downloading") }) { try? await Task.sleep(nanoseconds: 200_000_000) }
            if error == nil, let first = names.first {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: dest).appendingPathComponent(first)])
            }
        }
    }

    /// Types that macOS would run, install or follow instead of showing: open those in a text editor.
    static let runnableExtensions: Set<String> = [
        "command", "tool", "terminal", "workflow", "scpt", "scptd", "applescript", "app", "pkg", "mpkg", "jar", "sh", "bash", "zsh",
        "py", "rb", "pl", "php", "js", "webloc", "inetloc", "fileloc", "url", "shortcut", "dmg", "prefpane", "kext", "plugin",
        "bundle", "action", "osax", "saver", "service", "mobileconfig", "terminal", "itermcolors", "ics", "vcf", "html", "htm", "svg",
    ]

    static func openSafely(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext.isEmpty || runnableExtensions.contains(ext),
           let editor = NSWorkspace.shared.urlForApplication(toOpen: .plainText) {
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    static func quarantine(_ url: URL) {
        var u = url
        var v = URLResourceValues()
        v.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload,
                                  kLSQuarantineAgentNameKey as String: "RohaXterm"]
        try? u.setResourceValues(v)
    }

    func upload(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let cmds = urls.map { u -> String in
            let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return "put \(isDir ? "-r " : "")\(SFTPRunner.quote(u.path)) \(SFTPRunner.quote(full(u.lastPathComponent)))"
        }
        let size = urls.reduce(Int64(0)) { $0 + Self.localSize($1) }
        perform("Uploading \(urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items")", cmds,
                activity: FileActivity(action: "upload",
                                       title: "Uploaded \(urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items")",
                                       detail: urls.map(\.path).joined(separator: "\n") + "\n→ \(path)",
                                       bytes: size))
    }

    func mkdir(_ name: String) {
        perform("Creating \(name)", ["mkdir \(SFTPRunner.quote(full(name), glob: false))"],
                activity: FileActivity(action: "mkdir", title: "Created folder \(name)", detail: full(name)))
    }

    func rename(_ old: String, to new: String) {
        perform("Renaming \(old)", ["rename \(SFTPRunner.quote(full(old), glob: false)) \(SFTPRunner.quote(full(new), glob: false))"],
                activity: FileActivity(action: "rename", title: "Renamed \(old) → \(new)", detail: path))
    }

    /// `folder` is the folder the user saw when confirming: the browser may have moved on
    /// (following the terminal) while the dialog was open.
    func delete(_ items: [RemoteEntry], in folder: String) {
        func full(_ name: String) -> String { (folder as NSString).appendingPathComponent(name) }
        let cmds = items.map { e in (e.isDirectory ? "rmdir " + SFTPRunner.quote(full(e.name), glob: false) : "rm " + SFTPRunner.quote(full(e.name))) }
        perform("Deleting \(items.count) item(s)", cmds,
                activity: FileActivity(action: "delete", title: "Deleted \(items.count == 1 ? items[0].name : "\(items.count) items")",
                                       detail: items.map { full($0.name) }.joined(separator: "\n")))
    }

    /// Downloads a file to a temp folder, opens it in the default app, and
    /// uploads it back each time it is saved.
    func edit(_ e: RemoteEntry) {
        guard let safe = SFTPRunner.safeLocalName(e.name) else { error = "Refusing to open a file with an unsafe name."; return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("termdeck-edit/\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let local = dir.appendingPathComponent(safe)
        let remote = full(e.name)
        transfers.append("Opening \(e.name)")
        Task {
            defer { transfers.removeAll { $0 == "Opening \(e.name)" } }
            do {
                _ = try await runner.batch(["get \(SFTPRunner.quote(remote)) \(SFTPRunner.quote(local.path))"])
                // Never run what the server sent: drop execute bits and mark it as downloaded.
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: local.path)
                Self.quarantine(local)
                let m = (try? local.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                watched[local.path] = Watched(remote: remote, mtime: m, remoteStamp: await remoteStamp(remote))
                startWatching()
                Self.openSafely(local)
            } catch {
                self.error = "Open \(e.name): \(error.localizedDescription)"
            }
        }
    }

    private func startWatching() {
        guard watcher == nil else { return }
        watcher = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkWatched() }
        }
    }

    /// Size and date of a remote file as the listing shows them, or nil if it can't be read.
    private func remoteStamp(_ remote: String) async -> String? {
        let dir = (remote as NSString).deletingLastPathComponent, name = (remote as NSString).lastPathComponent
        guard let (_, list) = try? await runner.list(dir.isEmpty ? "/" : dir),
              let e = list.first(where: { $0.name == name }) else { return nil }
        return "\(e.size) \(e.modified)"
    }

    private func checkWatched() {
        for (local, info) in watched where !saving.contains(local) {
            let url = URL(fileURLWithPath: local)
            guard let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  m > info.mtime else { continue }
            save(local, info, localMtime: m)
        }
    }

    /// Uploads one edited file. The saved mtime only moves forward once the upload worked, so a
    /// failed save is tried again on the next check. If someone changed the file on the server
    /// since it was opened, the user decides whether to overwrite it.
    private func save(_ local: String, _ info: Watched, localMtime m: Date) {
        saving.insert(local)
        let url = URL(fileURLWithPath: local)
        Task {
            let now = await remoteStamp(info.remote)
            if let was = info.remoteStamp, let now, now != was {
                let a = NSAlert()
                a.messageText = "“\(url.lastPathComponent)” changed on \(session.host) since you opened it."
                a.informativeText = "\(info.remote)\n\nUploading your copy will replace those changes."
                a.addButton(withTitle: "Keep Server Version")
                a.addButton(withTitle: "Overwrite")
                if a.runModal() != .alertSecondButtonReturn {
                    // Stop syncing this copy; the server's version stays.
                    watched.removeValue(forKey: local)
                    saving.remove(local)
                    self.error = "Not saved: \(url.lastPathComponent) changed on the server. Open it again to edit the current version."
                    return
                }
            }
            perform("Saving \(url.lastPathComponent)", ["put \(SFTPRunner.quote(local)) \(SFTPRunner.quote(info.remote))"],
                    activity: FileActivity(action: "edit-save", title: "Saved edited \(url.lastPathComponent)", detail: info.remote,
                                           bytes: Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))) { [weak self] ok in
                guard let self else { return }
                Task { @MainActor in
                    if ok, self.watched[local] != nil {
                        self.watched[local]?.mtime = m
                        self.watched[local]?.remoteStamp = await self.remoteStamp(info.remote)
                    }
                    self.saving.remove(local)
                }
            }
        }
    }

    /// Edits saved but not uploaded yet (the tab is closing).
    var unsavedEdits: [String] {
        watched.compactMap { local, info in
            guard let m = try? URL(fileURLWithPath: local).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  m > info.mtime else { return nil }
            return URL(fileURLWithPath: local).lastPathComponent
        }
    }

    func stop() {
        // Upload anything saved since the last check: the master connection outlives the tab
        // for a while (ControlPersist), so this normally still works.
        checkWatched()
        watcher?.invalidate()
        watcher = nil
    }
}

final class LockedData: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    /// Appends but keeps memory bounded: only the last `keepingLast` bytes are kept.
    func append(_ d: Data, keepingLast cap: Int) {
        lock.lock(); data.append(d)
        if data.count > cap { data = Data(data.suffix(cap)); dropped = true }
        lock.unlock()
    }
    private(set) var dropped = false
    var value: Data { lock.lock(); defer { lock.unlock() }; return data }
}

extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}

struct FileBrowserView: View {
    @ObservedObject var model: RemoteFilesModel
    @ObservedObject var settings = AppSettings.shared
    var standalone = false
    @State private var pathField = ""
    @State private var editingPath = false
    @State private var newFolder: String?
    @State private var renaming: RemoteEntry?
    @State private var renameText = ""
    @State private var dropTarget = false
    @FocusState private var pathFocused: Bool
    /// Pane width, so columns drop out before the name gets squeezed.
    @State private var paneWidth: CGFloat = 300

    private var showModified: Bool { standalone || paneWidth >= 360 }
    private var showSize: Bool { standalone || paneWidth >= 210 }
    private var modifiedWidth: CGFloat { standalone ? 110 : 92 }

    private var sorted: [RemoteEntry] {
        model.visibleEntries.sorted {
            let d0 = $0.isDirectory || $0.isLink, d1 = $1.isDirectory || $1.isLink
            if d0 != d1 { return d0 }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private var waiting: Bool { model.loading && model.entries.isEmpty && model.error == nil }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { paneWidth = g.size.width }
                        .onChange(of: g.size.width) { _, w in paneWidth = w }
                })
            Rectangle().fill(DS.hairline).frame(height: 1)
            columnHeader
            Rectangle().fill(DS.hairline).frame(height: 1)

            ZStack {
                if let err = model.error, model.entries.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 20))
                        Text(err).font(.system(size: 11)).multilineTextAlignment(.center).textSelection(.enabled)
                        Button("Retry") { Task { await model.connect() } }.controlSize(.small)
                    }.padding().foregroundStyle(.secondary)
                } else if waiting {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for the SSH login…").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                } else {
                    List(selection: $model.selection) {
                        ForEach(Array(sorted.enumerated()), id: \.element.id) { i, e in
                            row(e)
                                .tag(e.name)
                                .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                                .listRowSeparator(.hidden)
                                .listRowBackground(i % 2 == 1 ? Color.primary.opacity(0.03) : Color.clear)
                                .contextMenu { menu(for: e) }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { names in
                        if let n = names.first, let e = model.entries.first(where: { $0.name == n }) { model.activate(e) }
                    }
                    if sorted.isEmpty && !model.loading {
                        Text("Empty folder").font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if dropTarget {
                    ZStack {
                        Color.accentColor.opacity(0.10)
                        RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])).padding(4)
                        Label("Drop to upload", systemImage: "arrow.up.doc")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.accentColor)
                    }.allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $dropTarget) { providers in
                loadURLs(providers) { model.upload($0) }
                return true
            }

            if !model.transfers.isEmpty || (model.error != nil && !model.entries.isEmpty) {
                Rectangle().fill(DS.hairline).frame(height: 1)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(model.transfers, id: \.self) { t in
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(t).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                            Spacer()
                        }
                    }
                    if let err = model.error, !model.entries.isEmpty {
                        HStack(alignment: .top) {
                            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(.red)
                            Text(err).font(.system(size: 11)).foregroundStyle(.red).lineLimit(2)
                            Spacer()
                            Button { model.error = nil } label: { Image(systemName: "xmark").font(.system(size: 9)) }.buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(DS.chrome)
            }

            Rectangle().fill(DS.hairline).frame(height: 1)
            HStack {
                Text("\(sorted.count) item\(sorted.count == 1 ? "" : "s")" + (model.selection.isEmpty ? "" : " · \(model.selection.count) selected"))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Toggle(isOn: $settings.sftpFollowsTerminal) { Text("Follow terminal").font(.system(size: 11)) }
                    .toggleStyle(.checkbox).controlSize(.small)
                    .help("Move this file list to the folder you cd into in the terminal")
            }
            .padding(.horizontal, 8).frame(height: 24).background(DS.chrome)
        }
        .background(DS.panel)
        .onChange(of: model.path) { _, p in pathField = p; editingPath = false }
        .onChange(of: settings.sftpFollowsTerminal) { _, on in
            if on, let d = model.terminalDirectory { model.follow(d) }
        }
        .onAppear { pathField = model.path; if standalone { model.connectWhenReady() } }
        .alert("New folder", isPresented: Binding(get: { newFolder != nil }, set: { if !$0 { newFolder = nil } })) {
            TextField("Name", text: Binding(get: { newFolder ?? "" }, set: { newFolder = $0 }))
            Button("Create") { if let n = newFolder, !n.isEmpty { model.mkdir(n) }; newFolder = nil }
            Button("Cancel", role: .cancel) { newFolder = nil }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") { if let r = renaming, !renameText.isEmpty { model.rename(r.name, to: renameText) }; renaming = nil }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 2) {
            toolButton("arrow.up", "Parent folder") { model.up() }
            toolButton("arrow.clockwise", "Refresh") { model.refresh() }
            toolButton("house", "Home folder") { model.go("") }
            pathBar
            Menu {
                Button("New Folder…") { newFolder = "" }
                Button("Upload Files…") { pickUpload() }
                Divider()
                Toggle("Show Hidden Files", isOn: $settings.showHiddenFiles)
                Toggle("Follow Terminal Folder", isOn: $settings.sftpFollowsTerminal)
            } label: { Image(systemName: "ellipsis").font(.system(size: 11, weight: .semibold)).frame(width: 22, height: 22) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background(DS.chrome)
    }

    private func toolButton(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium)).frame(width: 18, height: 18)
        }
        .buttonStyle(HoverButtonStyle())
        .help(help)
        .accessibilityLabel(help)
    }

    private var crumbs: [(name: String, path: String)] {
        var out: [(String, String)] = [("/", "/")]
        var acc = ""
        for c in model.path.split(separator: "/") {
            acc += "/" + c
            out.append((String(c), acc))
        }
        return out
    }

    private var pathBar: some View {
        Group {
            if editingPath {
                TextField("Path", text: $pathField)
                    .textFieldStyle(.plain)
                    .focused($pathFocused)
                    .onSubmit { model.go(pathField); editingPath = false }
                    .onExitCommand { pathField = model.path; editingPath = false }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(Array(crumbs.enumerated()), id: \.offset) { i, c in
                            if i > 1 { Text("/").foregroundStyle(.tertiary) }
                            Button { model.go(c.path) } label: {
                                Text(c.name).padding(.horizontal, 2)
                                    .foregroundStyle(i == crumbs.count - 1 ? Color.primary : Color.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { pathField = model.path; editingPath = true; pathFocused = true }
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 6).frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.black.opacity(0.25)))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(editingPath ? Color.accentColor : DS.hairline, lineWidth: 1))
        .help("Double-click to type a path")
    }

    private var columnHeader: some View {
        HStack(spacing: 6) {
            Text("Name").frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 22).layoutPriority(1)
            if showSize { Text("Size").frame(width: 58, alignment: .trailing) }
            if showModified { Text("Modified").frame(width: modifiedWidth, alignment: .trailing) }
            if standalone { Text("Permissions").frame(width: 84, alignment: .trailing) }
        }
        .font(.system(size: 10, weight: .semibold)).textCase(.uppercase)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8).frame(height: 20)
        .background(DS.chrome)
    }

    // MARK: Rows

    private static let textExt: Set<String> = ["txt", "md", "log", "conf", "cfg", "ini", "json", "yaml", "yml", "xml", "toml", "py", "js", "ts", "swift", "go", "rs", "c", "h", "cpp", "java", "rb", "php", "html", "css", "sql", "env", "csv"]
    private static let imageExt: Set<String> = ["png", "jpg", "jpeg", "gif", "svg", "webp", "heic", "bmp", "tiff", "ico"]
    private static let archiveExt: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst", "jar", "war", "deb", "rpm"]
    private static let keyExt: Set<String> = ["pem", "key", "pub", "crt", "cer", "p12", "pfx", "gpg", "asc"]

    private func icon(_ e: RemoteEntry) -> (String, Color) {
        if e.isLink { return ("link", .teal) }
        if e.isDirectory { return ("folder.fill", Color.accentColor) }
        let ext = (e.name as NSString).pathExtension.lowercased()
        let lower = e.name.lowercased()
        if ext == "sh" || ext == "bash" || ext == "zsh" { return ("terminal", .green) }
        if Self.keyExt.contains(ext) || lower.hasPrefix("id_") || lower == "authorized_keys" { return ("lock", .yellow) }
        if Self.archiveExt.contains(ext) { return ("archivebox", .orange) }
        if Self.imageExt.contains(ext) { return ("photo", .purple) }
        if Self.textExt.contains(ext) { return ("doc.text", .secondary) }
        return ("doc", .secondary)
    }

    private func row(_ e: RemoteEntry) -> some View {
        let (sym, tint) = icon(e)
        return HStack(spacing: 6) {
            Image(systemName: sym).font(.system(size: 11)).foregroundStyle(tint).frame(width: 16)
            Text(e.name).font(.system(size: 12)).foregroundStyle(.primary)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            if showSize {
                Text(e.isDirectory ? "–" : ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file))
                    .lineLimit(1).frame(width: 58, alignment: .trailing)
            }
            if showModified { Text(e.modified).lineLimit(1).frame(width: modifiedWidth, alignment: .trailing) }
            if standalone { Text(e.permissions).frame(width: 84, alignment: .trailing) }
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.secondary)
        .frame(height: 22)
        .contentShape(Rectangle())
        .help(e.isDirectory ? e.name : "\(e.name)\n\(ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file)) · \(e.modified) · \(e.permissions)")
    }


    @ViewBuilder private func menu(for e: RemoteEntry) -> some View {
        let targets = model.selection.contains(e.name) ? model.entries.filter { model.selection.contains($0.name) } : [e]
        Button(e.isDirectory ? "Open" : "Open / Edit") { model.open(e) }
        Button("Download") { model.download(targets.map(\.name)) }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(model.full(e.name), forType: .string)
        }
        if let tab = model.tab, tab.hasTerminal, e.isDirectory {
            Button("cd Here in Terminal") {
                // This tab only, and only at an empty prompt (not into vim or a running command).
                if tab.typeCommandAtPrompt("cd \(SSHCommand.shellQuote(model.full(e.name)))") != .sent {
                    model.error = "The terminal is busy or has text typed; cd was not sent."
                }
            }
        }
        Divider()
        Button("Rename…") { renameText = e.name; renaming = e }
        Button("Delete", role: .destructive) { confirmDelete(targets) }
    }

    private func confirmDelete(_ items: [RemoteEntry]) {
        let folder = model.path   // fixed now: what the user sees in the dialog is what gets deleted
        let a = NSAlert()
        a.messageText = "Delete \(items.count == 1 ? "“\(items[0].name)”" : "\(items.count) items") on \(model.session.host)?"
        a.informativeText = "In \(folder)\n\nThis cannot be undone. Folders must be empty."
        a.addButton(withTitle: "Delete")
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { model.delete(items, in: folder) }
    }

    private func pickUpload() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = true
        if p.runModal() == .OK { model.upload(p.urls) }
    }
}

func loadURLs(_ providers: [NSItemProvider], _ done: @escaping ([URL]) -> Void) {
    var urls: [URL] = []
    let g = DispatchGroup()
    for p in providers {
        g.enter()
        _ = p.loadObject(ofClass: URL.self) { u, _ in
            DispatchQueue.main.async {
                if let u { urls.append(u) }
                g.leave()
            }
        }
    }
    g.notify(queue: .main) { done(urls) }
}
