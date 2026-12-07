import AppKit
import SwiftUI

struct TermDeckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        WindowGroup("RohaXterm", for: WindowRequest.self) { $request in
            MainWindow(request: request)
        }
        .defaultSize(width: 1360, height: 840)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands { TermDeckCommands() }

        Window("Activity", id: "activity") { ActivityWindow() }
            .defaultSize(width: 1180, height: 760)
            .windowToolbarStyle(.unifiedCompact)

        Settings { SettingsView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set once quitting is confirmed, so closing windows doesn't ask a second time.
    nonisolated(unsafe) static var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        NSWindow.allowsAutomaticWindowTabbing = false
        AskPassBroker.shared.start()
        AgentService.shared.start()
        // Activity retention (Settings → Vault & Privacy).
        let days = UserDefaults.standard.object(forKey: "activityRetentionDays") as? Int ?? 365
        DispatchQueue.global(qos: .utility).async { ActivityStore.shared.purge(olderThanDays: days) }
        MainActor.assumeIsolated { TunnelManager.shared.startAutoStart() }
    }

    /// termdeck:// links (VPN Hub's "SSH" buttons).
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { for u in urls { DeepLink.handle(u) } }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            SessionStore.shared.flush()
            for m in WindowRegistry.all { m.closeAll() }
            TunnelManager.shared.stopAll()
            AskPassBroker.shared.stop()
            AgentService.shared.stop()
            ActivityStore.shared.flush()
            HostFacts.shared.save()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let live = MainActor.assumeIsolated {
            WindowRegistry.all.flatMap(\.tabs).filter { $0.status == .connected && $0.hasTerminal }.count
        }
        guard live > 0, MainActor.assumeIsolated({ AppSettings.shared.confirmCloseLive }) else { Self.isTerminating = true; return .terminateNow }
        let a = NSAlert()
        a.messageText = "Quit RohaXterm?"
        a.informativeText = "\(live) connected session\(live == 1 ? "" : "s") will be closed."
        a.addButton(withTitle: "Quit")
        a.addButton(withTitle: "Cancel")
        let quit = a.runModal() == .alertFirstButtonReturn
        if quit { Self.isTerminating = true }
        return quit ? .terminateNow : .terminateCancel
    }
}

/// Weak list of every open window's model, for moving tabs between windows.
@MainActor
enum WindowRegistry {
    private final class Box { weak var model: WindowModel?; init(_ m: WindowModel) { model = m } }
    private static var boxes: [Box] = []

    static func register(_ m: WindowModel) {
        boxes.removeAll { $0.model == nil || $0.model === m }
        boxes.append(Box(m))
    }

    static var all: [WindowModel] { boxes.compactMap(\.model) }

    static func owner(of tabID: UUID) -> (WindowModel, TabItem)? {
        for m in all { if let t = m.tabs.first(where: { $0.id == tabID }) { return (m, t) } }
        return nil
    }
}

@MainActor
enum Importer {
    static func pickAndImportMoba() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.init(filenameExtension: "ini")!, .plainText]
        p.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        p.message = "Choose MobaXterm.ini (MobaXterm: Settings → Configuration → General → “MobaXterm settings folder”)"
        guard p.runModal() == .OK, let url = p.url else { return }
        importMoba(url, showResult: true)
    }

    @discardableResult
    static func importMoba(_ url: URL, showResult: Bool) -> String {
        let msg: String
        do {
            let r = try MobaImporter.parse(url: url)
            let (added, skipped) = SessionStore.shared.importSessions(r.sessions, folders: r.folders)
            msg = "Imported \(added) session\(added == 1 ? "" : "s") in \(Set(r.folders).count) folders."
                + (skipped > 0 ? " \(skipped) already existed." : "")
                + (r.unsupported > 0 ? " \(r.unsupported) of an unsupported type were skipped." : "")
        } catch {
            msg = "Import failed: \(error.localizedDescription)"
        }
        if showResult {
            let a = NSAlert()
            a.messageText = "MobaXterm import"
            a.informativeText = msg + "\n\nPasswords are not imported. RohaXterm asks once per login and saves it in your Keychain."
            a.runModal()
        }
        return msg
    }
}

struct TermDeckCommands: Commands {
    @FocusedObject var model: WindowModel?
    @Environment(\.openWindow) var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About RohaXterm") { AppInfo.showAboutPanel() }
        }
        CommandGroup(after: .newItem) {
            Button("New Local Terminal") { model?.openLocal() }
                .keyboardShortcut("t", modifiers: .command)
            Button("New Session…") { model?.editing = .blank() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Quick Connect…") { model?.quickConnectFocus += 1 }
                .keyboardShortcut("l", modifiers: .command)
            Button("Command Palette…") { model?.showPalette.toggle() }
                .keyboardShortcut("p", modifiers: .command)
            Button("Command Palette (All Actions)…") { model?.showPalette.toggle() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Divider()
            Button("Import from MobaXterm…") { Importer.pickAndImportMoba() }
            Button("Import from ~/.ssh/config…") { ImportSources.importSSHConfig() }
            Button("Import Ansible Inventory…") { ImportSources.pickAnsible() }
            Button("Import Terraform State…") { ImportSources.pickTerraform() }
        }
        CommandGroup(replacing: .saveItem) {
            Button("Close Tab") {
                if let m = model, let t = m.active { m.requestClose(t) } else { NSApp.keyWindow?.performClose(nil) }
            }
            .keyboardShortcut("w", modifiers: .command)
            Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w", modifiers: [.command, .shift])
            Divider()
            Button("Save Output to File…") { model?.active?.saveOutput() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(model?.active?.hasTerminal != true)
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Copy All Text") { model?.active?.copyAll() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Find in Terminal…") { model?.active?.find() }
                .keyboardShortcut("f", modifiers: .command)
            Button("Clear Scrollback") { model?.active?.clearScrollback() }
                .keyboardShortcut("k", modifiers: .command)
            Button("Reset Terminal") { model?.active?.resetTerminal() }
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { model?.showShortcuts = true }
                .keyboardShortcut("/", modifiers: .command)
            Button("About RohaXterm") { AppInfo.showAboutPanel() }
        }
        CommandMenu("AI") {
            Button("Ask AI About Selection") {
                guard let t = model?.active else { return }
                Copilot.shared.ask(about: t.terminal?.getSelection() ?? "", from: t)
            }
            .keyboardShortcut("j", modifiers: .command)
            Button("Explain Selection") { Copilot.explainSelection(tab: model?.active) }
                .keyboardShortcut("j", modifiers: [.command, .shift])
            Divider()
            Button("Show/Hide AI Panel") { model?.toggleAI() }
                .keyboardShortcut("5", modifiers: [.command, .control])
            Button("Kubernetes Panel") { model?.showSidebar = true; model?.sidebarPane = .kube }
            Button("AWS Panel") { model?.showSidebar = true; model?.sidebarPane = .aws }
        }
        CommandMenu("Terminal") {
            Button("Bigger") { model?.active?.zoom(1) }.keyboardShortcut("=", modifiers: .command)
            Button("Smaller") { model?.active?.zoom(-1) }.keyboardShortcut("-", modifiers: .command)
            Button("Actual Size") { model?.active?.zoom(0) }.keyboardShortcut("0", modifiers: .command)
            Divider()
            Button(model?.active?.logURL != nil ? "Stop Logging" : "Log Output to File") { model?.active?.toggleLogging() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            Toggle("Type in All Tabs (MultiExec)", isOn: Binding(get: { model?.broadcast ?? false }, set: { model?.broadcast = $0 }))
                .keyboardShortcut("b", modifiers: [.command, .shift])
            Toggle("Highlight Keywords in This Tab", isOn: Binding(get: { model?.active?.highlightKeywords ?? true },
                                                                  set: { model?.active?.highlightKeywords = $0 }))
                .keyboardShortcut("h", modifiers: [.command, .option])
            Picker("MultiExec Sends To", selection: Binding(get: { model?.broadcastScope ?? .visible }, set: { model?.broadcastScope = $0 })) {
                ForEach(WindowModel.BroadcastScope.allCases) { Text($0.label).tag($0) }
            }
            Toggle("Exclude This Tab from MultiExec", isOn: Binding(get: { model?.active?.excludeFromBroadcast ?? false },
                                                                   set: { model?.active?.excludeFromBroadcast = $0 }))
            Divider()
            Button("Reconnect") { model?.active?.reconnect() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Edit Session…") {
                if let m = model, let t = m.active { m.editing = SessionStore.shared.session(t.session.id) ?? t.session }
            }
            .keyboardShortcut("e", modifiers: .command)
        }
        CommandMenu("Tab") {
            Button("Show Home") { model?.goHome() }.keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Next Tab") { model?.selectRelative(1) }.keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { model?.selectRelative(-1) }.keyboardShortcut("[", modifiers: [.command, .shift])
            Divider()
            Button("Duplicate Tab") { if let m = model, let t = m.active { m.duplicate(t) } }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Button("Detach Tab to New Window") {
                guard let m = model, let t = m.active else { return }
                let req = WindowRequest()
                m.remove(t)
                TabTransfer.pending[req.token] = t
                openWindow(value: req)
            }
            .keyboardShortcut("m", modifiers: [.command, .option])
            Button("Close Tabs to the Right") { if let m = model, let t = m.active { m.closeToRight(t) } }
            Button("Close Other Tabs") { if let m = model, let t = m.active { m.closeOthers(t) } }
            Divider()
            ForEach(1..<10) { i in
                Button("Tab \(i)") { model?.select(index: i - 1) }
                    .keyboardShortcut(KeyEquivalent(Character("\(i)")), modifiers: .command)
            }
        }
        CommandGroup(before: .windowList) {
            Button("Activity") { openWindow(id: "activity") }
                .keyboardShortcut("a", modifiers: [.command, .shift])
            Divider()
        }
        CommandGroup(after: .sidebar) {
            Button("Customers Panel") { model?.showSidebar = true; model?.sidebarPane = .customers }
                .keyboardShortcut("0", modifiers: [.command, .control])
            Button("Sessions Panel") { model?.showSidebar = true; model?.sidebarPane = .sessions }
                .keyboardShortcut("1", modifiers: [.command, .control])
            Button("Files Panel") { model?.showSidebar = true; model?.sidebarPane = .files }
                .keyboardShortcut("2", modifiers: [.command, .control])
            Button("Docker Panel") { model?.showSidebar = true; model?.sidebarPane = .docker }
                .keyboardShortcut("3", modifiers: [.command, .control])
            Button("Telecom Panel") { model?.showSidebar = true; model?.sidebarPane = .telecom }
                .keyboardShortcut("5", modifiers: [.command, .control])
            Button("Tunnels Panel") { model?.showSidebar = true; model?.sidebarPane = .tunnels }
                .keyboardShortcut("4", modifiers: [.command, .control])
            Button("Snippets Panel") { model?.showSidebar = true; model?.sidebarPane = .snippets }
                .keyboardShortcut("6", modifiers: [.command, .control])
            Button("Toggle Side Panel") { model?.showSidebar.toggle() }
                .keyboardShortcut("s", modifiers: [.command, .control])
            Divider()
            Menu("Split View") {
                Button("Single Pane") { model?.layout = .single }.keyboardShortcut("1", modifiers: [.command, .option])
                Button("2 Side by Side") { model?.layout = .columns }.keyboardShortcut("2", modifiers: [.command, .option])
                Button("2 Stacked") { model?.layout = .rows }.keyboardShortcut("3", modifiers: [.command, .option])
                Button("4 Grid") { model?.layout = .grid }.keyboardShortcut("4", modifiers: [.command, .option])
            }
            Menu("Focus Pane") {
                Button("Left") { model?.focusPane(.left) }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button("Right") { model?.focusPane(.right) }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("Up") { model?.focusPane(.up) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("Down") { model?.focusPane(.down) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Button("Next Pane") { model?.focusPane(.next) }.keyboardShortcut("]", modifiers: [.command, .option])
                Button("Previous Pane") { model?.focusPane(.previous) }.keyboardShortcut("[", modifiers: [.command, .option])
            }
            Button("Focus Mode") { model?.focusMode.toggle() }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
            Button("Full Screen Terminal") {
                model?.focusMode = true
                if let w = NSApp.keyWindow, !w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
            }
            .keyboardShortcut(.return, modifiers: [.command, .option])
            Divider()
        }
    }
}
