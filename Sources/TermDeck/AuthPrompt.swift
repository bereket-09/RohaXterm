import AppKit
import SwiftUI

/// Who is asking, for the prompt header.
struct AuthPromptContext {
    var sessionID: UUID?
    var sessionName: String
    var symbol: String
    var color: String
    var account: String?
    var prompt: String
    var kind: Kind = .password
    var retry = false
    var allowSave = false

    enum Kind { case password, passphrase, otp, hostKey }
}

/// TermDeck's own password / passphrase / host-key prompts. Shown as a sheet on
/// the window of the tab that is connecting, without blocking the rest of the app.
@MainActor
enum AuthPrompt {
    static func askSecret(_ ctx: AuthPromptContext, completion: @escaping ((String, Bool)?) -> Void) {
        present(ctx) { holder in
            AnyView(SecretPromptView(ctx: ctx) { result in holder.close(); completion(result) })
        }
    }

    static func askHostKey(_ ctx: AuthPromptContext, completion: @escaping (Bool) -> Void) {
        present(ctx) { holder in
            AnyView(HostKeyPromptView(ctx: ctx) { ok in holder.close(); completion(ok) })
        }
    }

    final class Holder {
        var window: NSWindow?
        weak var parent: NSWindow?
        func close() {
            guard let w = window else { return }
            if let p = parent { p.endSheet(w) } else { w.orderOut(nil) }
            window = nil
        }
    }

    private static func present(_ ctx: AuthPromptContext, content: (Holder) -> AnyView) {
        NSApp.activate(ignoringOtherApps: true)
        let holder = Holder()
        let host = NSHostingController(rootView: content(holder))
        let panel = NSPanel(contentViewController: host)
        panel.styleMask = [.titled, .fullSizeContentView]
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground = true
        holder.window = panel

        if let parent = parentWindow(for: ctx.sessionID) {
            holder.parent = parent
            parent.makeKeyAndOrderFront(nil)
            parent.beginSheet(panel)
        } else {
            panel.level = .floating
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    /// The window showing the tab for this session (most recent first).
    private static func parentWindow(for id: UUID?) -> NSWindow? {
        if let id {
            for m in WindowRegistry.all {
                if let t = m.tabs.last(where: { $0.session.id == id }), let w = t.view?.window, w.isVisible, w.attachedSheet == nil {
                    m.select(t.id)
                    return w
                }
            }
        }
        if let w = NSApp.keyWindow ?? NSApp.mainWindow, w.attachedSheet == nil, !(w is NSPanel) { return w }
        return nil
    }
}

private struct PromptHeader: View {
    let ctx: AuthPromptContext
    var body: some View {
        HStack(spacing: 12) {
            SessionBadge(symbol: ctx.symbol, color: ctx.color, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(ctx.sessionName).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                if let a = ctx.account {
                    Text(a.hasPrefix("key:") ? String(a.dropFirst(4)) : a)
                        .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

struct SecretPromptView: View {
    let ctx: AuthPromptContext
    let done: ((String, Bool)?) -> Void
    @State private var value = ""
    @State private var reveal = false
    @State private var save = true
    @FocusState private var focused: Bool

    var label: String {
        switch ctx.kind {
        case .passphrase: "Key passphrase"
        case .otp: "Verification code"
        default: "Password"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PromptHeader(ctx: ctx)

            if ctx.retry {
                Label("The saved password was rejected. Enter it again.", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(label.uppercased()).font(.system(size: 10, weight: .bold)).kerning(0.5).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Image(systemName: ctx.kind == .otp ? "number" : ctx.kind == .passphrase ? "key.fill" : "lock.fill")
                        .foregroundStyle(.secondary).frame(width: 16)
                    Group {
                        if reveal { TextField("", text: $value) } else { SecureField("", text: $value) }
                    }
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, design: ctx.kind == .otp ? .monospaced : .default))
                    .focused($focused)
                    .onSubmit { done((value, save && ctx.allowSave)) }
                    if ctx.kind != .otp {
                        Button { reveal.toggle(); focused = true } label: { Image(systemName: reveal ? "eye.slash" : "eye") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help(reveal ? "Hide" : "Show").accessibilityLabel(reveal ? "Hide" : "Show")
                    }
                }
                .padding(.horizontal, 10).frame(height: 34)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? Color.accentColor : DS.hairline, lineWidth: focused ? 2 : 1))
                if !ctx.prompt.isEmpty, ctx.kind == .otp || ctx.account == nil {
                    Text(ctx.prompt).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3)
                }
            }

            if ctx.allowSave {
                Toggle(isOn: $save) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Remember in RohaXterm vault").font(.system(size: 12))
                        Text("Stored in your macOS Keychain. You won't be asked again for this login.")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
            }

            HStack {
                Image(systemName: "lock.shield").foregroundStyle(.tertiary)
                Text("Only connections RohaXterm started can use saved passwords.").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                Spacer()
            }

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { done(nil) }.keyboardShortcut(.cancelAction).controlSize(.large)
                Button(ctx.kind == .passphrase ? "Unlock Key" : "Connect") { done((value, save && ctx.allowSave)) }
                    .keyboardShortcut(.defaultAction).controlSize(.large).buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 420)
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}

struct HostKeyPromptView: View {
    let ctx: AuthPromptContext
    let done: (Bool) -> Void
    @State private var showRaw = false
    @State private var copied = false

    private var host: String {
        ctx.prompt.range(of: #"host '([^']+)'"#, options: .regularExpression)
            .map { String(ctx.prompt[$0]).replacingOccurrences(of: "host '", with: "").replacingOccurrences(of: "'", with: "") } ?? ctx.sessionName
    }
    private var keyType: String {
        ctx.prompt.range(of: #"[A-Z0-9-]+ key fingerprint"#, options: .regularExpression)
            .map { String(ctx.prompt[$0]).replacingOccurrences(of: " key fingerprint", with: "") } ?? "Host"
    }
    private var fingerprint: String {
        ctx.prompt.range(of: #"SHA256:[A-Za-z0-9+/=_-]+"#, options: .regularExpression).map { String(ctx.prompt[$0]) }
            ?? ctx.prompt.range(of: #"MD5:[0-9a-f:]+"#, options: .regularExpression).map { String(ctx.prompt[$0]) } ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PromptHeader(ctx: ctx)

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.shield").font(.system(size: 22)).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text("First connection to this server").font(.system(size: 13, weight: .semibold))
                    Text("Its identity isn't known yet. If you trust it, its key is saved and you won't be asked again. A changed key later means something is wrong.")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("\(keyType) FINGERPRINT").font(.system(size: 10, weight: .bold)).kerning(0.5).foregroundStyle(.secondary)
                    Spacer()
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(fingerprint, forType: .string)
                        copied = true
                    }
                    .buttonStyle(.link).font(.system(size: 11))
                }
                Text(fingerprint)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                Text(host).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            }

            DisclosureGroup("Details", isExpanded: $showRaw) {
                Text(ctx.prompt).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: 11))

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { done(false) }.keyboardShortcut(.cancelAction).controlSize(.large)
                Button("Trust & Connect") { done(true) }.keyboardShortcut(.defaultAction).controlSize(.large).buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}
