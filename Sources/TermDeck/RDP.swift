import AppKit
import SwiftUI

/// The seam for RDP engines. `FreeRDPEngine` (RDPFreeRDP.swift) draws the
/// desktop inside the tab via FreeRDP 3 and maps `RDPOptions.redirectDrives`
/// to the rdpdr drive channel (`/drive:Mac,$HOME`). `ExternalRDPEngine` opens
/// the session in an installed RDP app and stays available as a fallback.
@MainActor
protocol RDPEngine: AnyObject {
    var isEmbedded: Bool { get }
    /// The view that shows the desktop (nil for external engines).
    var view: NSView? { get }
    var onEvent: ((RDPEvent) -> Void)? { get set }
    func connect(_ session: Session, password: String?) throws
    func disconnect()
    func sendCtrlAltDel()
}

enum RDPEngineFactory {
    /// Embedded FreeRDP by default; set TERMDECK_RDP_EXTERNAL=1 to force the external app.
    @MainActor static func make() -> RDPEngine {
        ProcessInfo.processInfo.environment["TERMDECK_RDP_EXTERNAL"] == "1" ? ExternalRDPEngine() : FreeRDPEngine()
    }
}

/// Writes a .rdp file and hands it to the system's RDP client
/// (Windows App / Microsoft Remote Desktop, Royal TSX, …).
@MainActor
final class ExternalRDPEngine: RDPEngine {
    var isEmbedded: Bool { false }
    var view: NSView? { nil }
    var onEvent: ((RDPEvent) -> Void)?
    func sendCtrlAltDel() {}

    func connect(_ session: Session, password: String?) throws {
        let url = try Self.writeRDPFile(session)
        if !NSWorkspace.shared.open(url) {
            throw SFTPError.failed("No app is set to open .rdp files. Install Windows App from the App Store.")
        }
    }

    func disconnect() {}

    static func rdpFileContents(_ s: Session) -> String {
        let o = s.rdp
        var lines = [
            "full address:s:\(s.host):\(s.port)",
            "username:s:\(o.domain.isEmpty ? s.username : "\(o.domain)\\\(s.username)")",
            "prompt for credentials:i:0",
            "screen mode id:i:\(o.fullscreen ? 2 : 1)",
            "use multimon:i:0",
            "dynamic resolution:i:1",
            "smart sizing:i:1",
            "redirectclipboard:i:\(o.redirectClipboard ? 1 : 0)",
            "audiomode:i:\(o.redirectAudio ? 0 : 2)",
            "drivestoredirect:s:\(o.redirectDrives ? "*" : "")",
            "redirectdrives:i:\(o.redirectDrives ? 1 : 0)",
            "authentication level:i:2",
        ]
        if o.width > 0 && o.height > 0 {
            lines += ["desktopwidth:i:\(o.width)", "desktopheight:i:\(o.height)"]
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func writeRDPFile(_ s: Session) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("termdeck-rdp", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = s.name.replacingOccurrences(of: "/", with: "-").ifEmpty(s.host)
        let url = dir.appendingPathComponent("\(safe).rdp")
        try rdpFileContents(s).write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}


// MARK: - Session model

/// Drives one RDP tab: credentials (vault + prompt), engine events, TabItem status.
@MainActor
final class RDPSessionModel: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, connected
        case ended(String?)
        case failed(String)
        case needsPassword(retry: Bool, message: String?)
    }

    @Published var phase: Phase = .idle
    let engine: RDPEngine
    private unowned let tab: TabItem
    private var started = false
    private var password: String?
    private var triedVault = false

    init(tab: TabItem) {
        self.tab = tab
        self.engine = RDPEngineFactory.make()
        engine.onEvent = { [weak self] e in self?.handle(e) }
        tab.rdpTeardown = { [weak self] in self?.shutdown() }
        tab.rdpReconnect = { [weak self] in self?.reconnect() }
    }

    var session: Session { tab.session }

    func startIfNeeded() {
        guard !started else { return }
        started = true
        beginConnect()
    }

    func reconnect() {
        engine.disconnect()
        triedVault = false
        beginConnect()
    }

    func shutdown() {
        engine.disconnect()
        engine.onEvent = nil
        phase = .ended(nil)
    }

    private func beginConnect() {
        if !engine.isEmbedded { phase = .idle; return }
        if password == nil, !triedVault {
            triedVault = true
            password = Vault.password(for: session.vaultAccount)
            if password == nil, ExternalSecrets.provider(of: session.secretRef) != nil {
                // Keychain has nothing: try the password manager off the main thread.
                setPhase(.connecting)
                let s = session
                Task.detached {
                    let r = ExternalSecrets.fetch(s.secretRef)
                    await MainActor.run {
                        if case .success(let v) = r { self.password = v }
                        self.beginConnect()
                    }
                }
                return
            }
        }
        guard let pw = password else {
            setPhase(.needsPassword(retry: false, message: nil))
            return
        }
        connect(with: pw)
    }

    private func connect(with pw: String) {
        setPhase(.connecting)
        do { try engine.connect(session, password: pw) }
        catch { setPhase(.failed(error.localizedDescription)) }
    }

    func submitPassword(_ pw: String, save: Bool) {
        password = pw
        if save { Vault.setPassword(pw, for: session.vaultAccount) }
        connect(with: pw)
    }

    func cancelPrompt() { setPhase(.ended("Cancelled")) }

    func openExternally() {
        engine.disconnect()
        let ext = ExternalRDPEngine()
        do {
            try ext.connect(session, password: password ?? Vault.password(for: session.vaultAccount))
            setPhase(.ended("Opened in your RDP app"))
        } catch { setPhase(.failed(error.localizedDescription)) }
    }

    private func handle(_ e: RDPEvent) {
        switch e {
        case .connecting: setPhase(.connecting)
        case .connected: setPhase(.connected)
        case .desktopSize: break
        case .ended(let m): setPhase(.ended(m))
        case .failed(let m): setPhase(.failed(m))
        case .authFailed(let m):
            password = nil
            setPhase(.needsPassword(retry: true, message: m))
        }
    }

    private func setPhase(_ p: Phase) {
        phase = p
        switch p {
        case .idle: tab.status = .idle
        case .connecting: tab.status = .connecting
        case .connected:
            tab.status = .connected
            if tab.connectedAt == nil { tab.connectedAt = Date() }
        case .needsPassword: tab.status = .connecting
        case .ended: tab.status = .ended(nil)
        case .failed: tab.status = .ended(1)
        }
        if case .connected = p { engine.view?.window?.makeFirstResponder(engine.view) }
    }
}

// MARK: - Views

private struct RDPSurfaceHost: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct RDPTabView: View {
    @ObservedObject var tab: TabItem
    @StateObject private var model: RDPSessionModel
    @State private var hoverBar = false

    init(tab: TabItem) {
        self.tab = tab
        _model = StateObject(wrappedValue: RDPSessionModel(tab: tab))
    }

    var body: some View {
        Group {
            if let v = model.engine.view { embedded(v) } else { ExternalRDPLauncher(tab: tab, engine: model.engine) }
        }
        .preferredColorScheme(.dark)
        .onAppear { model.startIfNeeded() }
    }

    private func embedded(_ v: NSView) -> some View {
        ZStack {
            Color.black
            RDPSurfaceHost(view: v)
            overlay
            VStack {
                HStack { Spacer(); toolbar }
                Spacer()
            }
            .padding(8)
        }
    }

    @ViewBuilder private var overlay: some View {
        switch model.phase {
        case .connecting:
            VStack(spacing: 10) {
                ProgressView().controlSize(.large)
                Text("Connecting to \(tab.session.host)…").foregroundStyle(.secondary)
            }
            .padding(24).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        case .needsPassword(let retry, let msg):
            RDPPasswordPrompt(session: tab.session, retry: retry, message: msg,
                              onSubmit: { model.submitPassword($0, save: $1) },
                              onCancel: { model.cancelPrompt() })
        case .ended(let m):
            statusCard(icon: "display.trianglebadge.exclamationmark", title: "Session ended", detail: m)
        case .failed(let m):
            statusCard(icon: "exclamationmark.triangle", title: "Connection failed", detail: m)
        default:
            EmptyView()
        }
    }

    private func statusCard(icon: String, title: String, detail: String?) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 34)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            if let detail, !detail.isEmpty {
                Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
            }
            HStack {
                Button("Reconnect") { model.reconnect() }.keyboardShortcut(.defaultAction)
                Button("Open in RDP App") { model.openExternally() }
            }
        }
        .padding(24).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            barButton("arrow.clockwise", "Reconnect") { model.reconnect() }
            barButton("command", "Send Ctrl+Alt+Del") { model.engine.sendCtrlAltDel() }
                .disabled(model.phase != .connected)
            barButton("arrow.up.left.and.arrow.down.right", "Full Screen") { tab.view.window?.toggleFullScreen(nil) }
            barButton("arrow.up.forward.app", "Open in RDP App") { model.openExternally() }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(.black.opacity(0.55), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
        .opacity(hoverBar ? 1 : 0.28)
        .animation(.easeOut(duration: 0.15), value: hoverBar)
        .onHover { hoverBar = $0 }
    }

    private func barButton(_ icon: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 11, weight: .medium)).frame(width: 22, height: 20) }
            .buttonStyle(.plain).help(help).foregroundStyle(.white).accessibilityLabel(help).foregroundStyle(.white)
    }
}

struct RDPPasswordPrompt: View {
    let session: Session
    let retry: Bool
    let message: String?
    let onSubmit: (String, Bool) -> Void
    let onCancel: () -> Void
    @State private var password = ""
    @State private var save = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(retry ? "Sign-in failed" : "Password required", systemImage: retry ? "exclamationmark.lock" : "lock")
                .font(.headline)
            Text(retry ? "The server rejected \(session.vaultAccount). Enter the password again." : "Enter the password for \(session.vaultAccount).")
                .font(.callout).foregroundStyle(.secondary)
            if let message, !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary) }
            SecureField("Password", text: $password).textFieldStyle(.roundedBorder).onSubmit(submit)
            Toggle("Save in vault", isOn: $save)
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Connect", action: submit).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 340)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func submit() { onSubmit(password, save) }
}

/// Used only when the external engine is forced (TERMDECK_RDP_EXTERNAL=1).
struct ExternalRDPLauncher: View {
    @ObservedObject var tab: TabItem
    let engine: RDPEngine
    @State private var message: String?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "display").font(.system(size: 54)).foregroundStyle(.secondary)
            Text(tab.session.name.ifEmpty(tab.session.host)).font(.title2.weight(.semibold))
            Text(tab.session.subtitle).foregroundStyle(.secondary)
            Button("Open in RDP App") {
                do {
                    try engine.connect(tab.session, password: Vault.password(for: tab.session.vaultAccount))
                    tab.status = .connected
                } catch { message = error.localizedDescription }
            }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
