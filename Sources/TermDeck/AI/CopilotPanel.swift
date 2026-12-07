import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Markdown-ish parsing

enum MDBlock: Identifiable {
    case text(Int, String)
    case code(Int, lang: String, body: String, open: Bool)
    var id: Int {
        switch self { case .text(let i, _): i; case .code(let i, _, _, _): i }
    }
}

enum MarkdownLite {
    static func parse(_ s: String) -> [MDBlock] {
        var blocks: [MDBlock] = []
        var textBuf: [String] = []
        var codeBuf: [String] = []
        var lang = ""
        var inCode = false
        func flushText() {
            let t = textBuf.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !t.isEmpty { blocks.append(.text(blocks.count, t)) }
            textBuf = []
        }
        for line in s.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    blocks.append(.code(blocks.count, lang: lang, body: codeBuf.joined(separator: "\n"), open: false))
                    codeBuf = []
                    inCode = false
                } else {
                    flushText()
                    lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces).lowercased()
                    inCode = true
                }
            } else if inCode {
                codeBuf.append(line)
            } else {
                textBuf.append(line)
            }
        }
        if inCode { blocks.append(.code(blocks.count, lang: lang, body: codeBuf.joined(separator: "\n"), open: true)) }
        else { flushText() }
        return blocks
    }

    static let shellLangs: Set<String> = ["", "sh", "bash", "shell", "zsh", "console", "terminal", "shell-session", "shellsession", "ssh", "cmd"]
    static func isShell(_ lang: String) -> Bool { shellLangs.contains(lang) }
}

// MARK: - Inline text

private struct MarkdownText: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, raw in
                line(raw)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder private func line(_ raw: String) -> some View {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t.isEmpty {
            Color.clear.frame(height: 2)
        } else if let h = heading(t) {
            inline(h.text).font(.system(size: h.level <= 2 ? 14 : 12.5, weight: .semibold)).padding(.top, 4)
        } else if t.hasPrefix("- ") || t.hasPrefix("* ") {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("•").foregroundStyle(.tertiary)
                inline(String(t.dropFirst(2)))
            }
            .padding(.leading, CGFloat(raw.prefix { $0 == " " }.count) * 3)
        } else {
            inline(raw)
        }
    }

    private func heading(_ t: String) -> (level: Int, text: String)? {
        let n = t.prefix { $0 == "#" }.count
        guard n > 0, n <= 6, t.dropFirst(n).hasPrefix(" ") else { return nil }
        return (n, String(t.dropFirst(n + 1)))
    }

    private func inline(_ s: String) -> some View {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let a = (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
        return Text(a).font(.system(size: 13)).lineSpacing(2.5).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Code block with actions

/// The window whose Copilot panel is showing this view (Copilot itself is shared by all windows).
private struct CopilotWindowKey: EnvironmentKey { static let defaultValue: WindowModel? = nil }
extension EnvironmentValues {
    var copilotWindow: WindowModel? {
        get { self[CopilotWindowKey.self] }
        set { self[CopilotWindowKey.self] = newValue }
    }
}

private struct CodeBlockView: View {
    let lang: String
    let code: String
    let open: Bool
    @ObservedObject var copilot = Copilot.shared
    @Environment(\.copilotWindow) private var window
    @State private var copied = false
    @State private var hover = false

    /// A block that only echoes a shell prompt ("user@host:~$") is not a command.
    private var promptOnly: Bool {
        let lines = code.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return !lines.isEmpty && lines.allSatisfy { $0.range(of: #"^(\S+@\S+:\S*\s*)?[$#>]$"#, options: .regularExpression) != nil }
    }
    private var isShell: Bool { MarkdownLite.isShell(lang) && !open && !promptOnly }
    private var multiline: Bool { code.contains("\n") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text(lang.isEmpty ? "shell" : lang)
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(.tertiary)
                Spacer()
                iconButton(copied ? "checkmark" : "doc.on.doc", copied ? "Copied" : "Copy") { copy() }
                if isShell {
                    iconButton("arrow.down.to.line", "Type into the terminal without pressing Return") { if copilot.ensureBound(to: window) { copilot.insert(code) } }
                        .disabled(multiline && !copilot.canInsertMultiline())
                    Button { if copilot.ensureBound(to: window) { copilot.requestRun(code) } } label: {
                        Label("Run", systemImage: "play.fill").labelStyle(.titleAndIcon)
                            .font(.system(size: 10.5, weight: .semibold))
                            .padding(.horizontal, 7).padding(.vertical, 2.5)
                            .background(Color.accentColor, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .help("Review and approve, then run in the terminal")
                }
            }
            .padding(.leading, 10).padding(.trailing, 5).padding(.top, 3)
            ScrollView(.horizontal, showsIndicators: true) {
                Text(code.isEmpty ? " " : code)
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.top, 1).padding(.bottom, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(DS.canvas.opacity(0.9), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(DS.hairline))
        .onHover { hover = $0 }
    }

    private func iconButton(_ icon: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 10.5, weight: .medium))
                .frame(width: 22, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(HoverButtonStyle())
        .foregroundStyle(.secondary)
        .help(help)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

// MARK: - Message rendering

private struct RichText: View {
    let text: String
    /// Rendered annotated screenshots, one per ```annotate block, in order.
    var images: [AIImage] = []
    var finished = true
    var body: some View {
        let blocks = MarkdownLite.parse(text)
        let annotateOrder: [Int: Int] = {
            var m: [Int: Int] = [:], n = 0
            for b in blocks { if case .code(let id, let lang, _, _) = b, lang == "annotate" { m[id] = n; n += 1 } }
            return m
        }()
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { b in
                switch b {
                case .text(_, let t): MarkdownText(text: t)
                case .code(let id, let lang, let body, let open):
                    if lang == "annotate" {
                        if let k = annotateOrder[id], k < images.count {
                            AnnotatedImageView(image: images[k])
                        } else if open || !finished {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Drawing annotated screenshot…").font(.system(size: 11.5)).foregroundStyle(.secondary)
                            }
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        }
                    } else {
                        CodeBlockView(lang: lang, code: body, open: open)
                    }
                }
            }
        }
    }
}

/// A rendered annotated screenshot in an answer: full width, click to enlarge, copy or save.
private struct AnnotatedImageView: View {
    let image: AIImage
    @State private var big = false
    @State private var copied = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let ns = image.nsImage {
                Image(nsImage: ns).resizable().aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(DS.hairline))
                    .onTapGesture { big = true }
                    .help("Click to enlarge")
            }
            HStack(spacing: 10) {
                Button { copy() } label: { Label(copied ? "Copied" : "Copy image", systemImage: copied ? "checkmark" : "doc.on.doc") }
                Button { save() } label: { Label("Save…", systemImage: "square.and.arrow.down") }
                Button { big = true } label: { Label("Enlarge", systemImage: "arrow.up.left.and.arrow.down.right") }
            }
            .buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $big) { EnlargedImageSheet(image: image, onCopy: copy, onSave: save) { big = false } }
    }
    private func copy() {
        NSPasteboard.general.clearContents()
        if let ns = image.nsImage { NSPasteboard.general.writeObjects([ns]) }
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
    private func save() {
        let p = NSSavePanel()
        p.nameFieldStringValue = image.name
        p.allowedContentTypes = [image.mediaType == "image/png" ? .png : .jpeg]
        if p.runModal() == .OK, let url = p.url { try? image.data.write(to: url) }
    }
}

/// Full view of an annotated screenshot. Opens as large as the screen allows and
/// fits the whole image (no sideways scrolling); "Actual Size" zooms to 1:1.
private struct EnlargedImageSheet: View {
    let image: AIImage
    let onCopy: () -> Void
    let onSave: () -> Void
    let onClose: () -> Void
    @State private var actual = false

    /// Sheet size: the image at its natural size, capped at 90 % of the screen.
    private var sheetSize: CGSize {
        let vis = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let w = CGFloat(image.width) / scale, h = CGFloat(image.height) / scale
        return CGSize(width: min(max(w + 28, 640), vis.width * 0.9),
                      height: min(max(h + 70, 360), vis.height * 0.9))
    }

    var body: some View {
        VStack(spacing: 10) {
            if let ns = image.nsImage {
                if actual {
                    let scale = NSScreen.main?.backingScaleFactor ?? 2
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: ns).resizable()
                            .frame(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
                    }
                } else {
                    Image(nsImage: ns).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onTapGesture(count: 2) { actual = true }
                        .help("Double-click for actual size")
                }
            }
            HStack {
                Button("Copy Image", action: onCopy)
                Button("Save…", action: onSave)
                Toggle("Actual Size", isOn: $actual).toggleStyle(.button)
                Spacer()
                Button("Close", action: onClose).keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: sheetSize.width, height: sheetSize.height)
    }
}

/// Small round mark used for the assistant's turns.
private struct CopilotMark: View {
    var size: CGFloat = 20
    var body: some View {
        Image(systemName: "sparkles")
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: [Color.accentColor, Color.purple.opacity(0.85)], startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: Circle())
    }
}

private struct MessageView: View {
    let message: AIMessage
    @State private var showContext = false
    @State private var hover = false
    @State private var copied = false

    var body: some View {
        if message.role == .user {
            VStack(alignment: .trailing, spacing: 3) {
                if !message.images.isEmpty {
                    HStack(spacing: 6) {
                        Spacer(minLength: 36)
                        ForEach(message.images) { img in AttachmentThumb(image: img, size: 96, remove: nil) }
                    }
                }
                Text(message.content)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .padding(.horizontal, 11).padding(.vertical, 7)
                    .background(Color.accentColor.opacity(0.26), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.leading, 36)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                if !message.contextTitles.isEmpty {
                    Button { showContext.toggle() } label: {
                        Label("\(message.contextTitles.count)", systemImage: "paperclip")
                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Context sent with this question: " + message.contextTitles.joined(separator: ", "))
                    .popover(isPresented: $showContext) {
                        ScrollView {
                            Text(message.context ?? message.contextTitles.joined(separator: "\n"))
                                .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(width: 420, height: 300)
                    }
                }
                notes
            }
        } else {
            HStack(alignment: .top, spacing: 8) {
                CopilotMark()
                VStack(alignment: .leading, spacing: 6) {
                    RichText(text: message.content, images: message.images)
                    notes
                    HStack(spacing: 2) {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(message.content, forType: .string)
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 10.5))
                                .frame(width: 22, height: 18).contentShape(Rectangle())
                        }
                        .buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary).help("Copy answer").accessibilityLabel("Copy answer")
                        Text(message.date.formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                        Spacer()
                    }
                    .opacity(hover || copied ? 1 : 0)
                }
            }
            .contentShape(Rectangle())
            .onHover { hover = $0 }
        }
    }

    @ViewBuilder private var notes: some View {
        ForEach(message.notes, id: \.self) { n in
            Label(n, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5)).foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Attachment thumbnail

struct AttachmentThumb: View {
    let image: AIImage
    var size: CGFloat = 52
    var remove: (() -> Void)?
    @State private var preview = false
    @State private var hover = false

    var body: some View {
        // Show the top-left of the shot (where a terminal's text starts), not a blurry centre.
        Color.primary.opacity(0.06)
            .frame(width: size * 1.4, height: size)
            .overlay(alignment: .topLeading) {
                if let ns = image.nsImage {
                    Image(nsImage: ns).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                        .frame(width: size * 1.4, alignment: .topLeading)
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if image.width > 0 {
                    Text("\(image.width)×\(image.height)")
                        .font(.system(size: 9, weight: .medium).monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Color.black.opacity(0.6), in: Capsule())
                        .padding(3)
                }
            }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(DS.hairline))
        .overlay(alignment: .topTrailing) {
            if let remove, hover {
                Button(action: remove) {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 16, height: 16).background(Color.black.opacity(0.7), in: Circle())
                }
                .buttonStyle(.plain).padding(3).help("Remove").accessibilityLabel("Remove")
            }
        }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { preview = true }
        .help("\(image.name) · \(image.width)×\(image.height) · \(image.sizeLabel) — click to view")
        .accessibilityLabel("Image \(image.name)")
        .popover(isPresented: $preview) {
            VStack(alignment: .leading, spacing: 6) {
                if let ns = image.nsImage {
                    Image(nsImage: ns).resizable().aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 720, maxHeight: 520)
                }
                HStack {
                    Text("\(image.name) · \(image.width)×\(image.height) · \(image.sizeLabel)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        if let ns = image.nsImage { NSPasteboard.general.writeObjects([ns]) }
                    }.controlSize(.small)
                }
            }
            .padding(10)
        }
    }
}

// MARK: - Layout helper

private struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > w, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
        return CGSize(width: w, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
    }
}

private struct ChipView: View {
    let item: ContextItem
    let remove: () -> Void
    @State private var inspect = false

    var body: some View {
        HStack(spacing: 4) {
            Button { inspect.toggle() } label: {
                HStack(spacing: 4) {
                    TDSymbol(item.icon, size: 10)
                    Text(item.title).lineLimit(1).truncationMode(.middle)
                    Text(item.sizeLabel).foregroundStyle(.tertiary).fixedSize()
                    if item.truncationNote != nil {
                        Image(systemName: "scissors").foregroundStyle(.orange).help(item.truncationNote ?? "").accessibilityLabel(item.truncationNote ?? "")
                    }
                }
            }
            .buttonStyle(.plain)
            Button(action: remove) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove from context").accessibilityLabel("Remove from context")
        }
        .font(.system(size: 10.5))
        .padding(.horizontal, 7).padding(.vertical, 3)
        .frame(maxWidth: 230, alignment: .leading)
        .background(Color.primary.opacity(0.07), in: Capsule())
        .help(item.title)
        .popover(isPresented: $inspect) {
            VStack(alignment: .leading, spacing: 6) {
                Text(item.title).font(.headline)
                if !item.detail.isEmpty { Text(item.detail).font(.caption.monospaced()).foregroundStyle(.secondary) }
                if let n = item.truncationNote { Label(n, systemImage: "scissors").font(.caption).foregroundStyle(.orange) }
                ScrollView {
                    Text(item.body).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Text("Shown before redaction. Use “What will be sent” for the final text.").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(12).frame(width: 440, height: 320)
        }
    }
}

// MARK: - Panel

struct CopilotPanel: View {
    @ObservedObject var window: WindowModel
    @ObservedObject private var copilot = Copilot.shared
    @ObservedObject private var config = AIConfig.shared
    @State private var showPreview = false
    @State private var remoteMode: RemoteSourceSheet.Mode?
    @FocusState private var inputFocused: Bool
    @State private var dropTargeted = false
    @State private var showAnnotateAsk = false
    @AppStorage("ai.imageNoticeSeen") private var imageNoticeSeen = false
    @State private var pasteMonitor: Any?

    init(window: WindowModel) { self.window = window }

    // MARK: Attachments

    private func pickFiles() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.message = "Attach images (screenshots, photos), PDFs or text files such as logs and configs"
        p.prompt = "Attach"
        if p.runModal() == .OK { copilot.attach(urls: p.urls) }
    }

    private func handleDrop(_ providers: [NSItemProvider]) {
        for prov in providers {
            if prov.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = prov.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    let loaded = AIAttachmentLoader.load(url)
                    DispatchQueue.main.async { copilot.attach([loaded]) }
                }
            } else if prov.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                prov.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data, let img = AIImage.make(from: data, name: prov.suggestedName ?? "Dropped image") else { return }
                    DispatchQueue.main.async { copilot.attach([.image(img)]) }
                }
            }
        }
    }

    /// Copilot input keys: ⇧↩ inserts a new line; ⌘V with an image or file on the clipboard attaches it
    /// (text still pastes normally).
    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [copilot] e in
            // Shift+Return (or Option+Return) adds a new line at the cursor; Return alone sends.
            let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if e.keyCode == 36 || e.keyCode == 76, mods == .shift || mods == .option,
               MainActor.assumeIsolated({ copilot.inputHasFocus }),
               let tv = e.window?.firstResponder as? NSTextView {
                tv.insertNewlineIgnoringFieldEditor(nil)
                return nil
            }
            guard e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  e.charactersIgnoringModifiers == "v",
                  AIAttachmentLoader.pasteboardHasAttachment(.general) else { return e }
            // Only when the Copilot input has focus.
            guard let tv = e.window?.firstResponder as? NSTextView, tv.isFieldEditor || tv.enclosingScrollView != nil,
                  MainActor.assumeIsolated({ copilot.inputHasFocus }) else { return e }
            let items = AIAttachmentLoader.fromPasteboard(.general)
            guard !items.isEmpty else { return e }
            MainActor.assumeIsolated { copilot.attach(items) }
            return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let w = copilot.smallModelWarning {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(w).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Use better model") { copilot.switchToBestLocalModel() }.controlSize(.small)
                }
                .padding(8)
                .background(Color.orange.opacity(0.10))
            }
            conversation
            if let e = copilot.error {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                    Text(e).font(.system(size: 11.5)).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button { copilot.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
                .padding(8)
                .background(Color.red.opacity(0.10))
            }
            ForEach(copilot.infoLines, id: \.self) { i in
                Label(i, systemImage: "arrow.triangle.branch").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 3).frame(maxWidth: .infinity, alignment: .leading)
            }
            composer
        }
        .background(DS.panel)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(Label("Drop to attach", systemImage: "paperclip").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.accentColor))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { providers in
            handleDrop(providers); return true
        }
        .onAppear { installPasteMonitor() }
        .onDisappear { if let m = pasteMonitor { NSEvent.removeMonitor(m); pasteMonitor = nil } }
        .environment(\.copilotWindow, window)
        .onAppear { copilot.bind(window.active) }
        .onChange(of: window.activeID) { copilot.bind(window.active) }
        .onChange(of: copilot.focusInput) { inputFocused = true }
        .sheet(isPresented: $showPreview) { PreviewSheet(text: copilot.previewText(question: copilot.input)) }
        .sheet(item: $remoteMode) { RemoteSourceSheet(mode: $0) }
        .sheet(item: $copilot.pendingRun) { RunApprovalSheet(run: $0) }
        .sheet(isPresented: $showAnnotateAsk) {
            AnnotateAskSheet { focus in
                showAnnotateAsk = false
                copilot.quickAnnotatedScreenshot(focus: focus)
            } cancel: { showAnnotateAsk = false }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            CopilotMark(size: 22)
            VStack(alignment: .leading, spacing: 0) {
                Text("Copilot").font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
                modelSwitcher
            }
            Spacer(minLength: 4)
            Menu {
                if copilot.history.isEmpty { Text("No saved chats for this session") }
                ForEach(copilot.history) { c in
                    Button { copilot.open(c) } label: {
                        Text("\(c.title) — \(c.updated.formatted(date: .abbreviated, time: .shortened))")
                    }
                }
                if !copilot.history.isEmpty {
                    Divider()
                    Menu("Delete…") {
                        ForEach(copilot.history) { c in Button("Delete “\(c.title)”", role: .destructive) { copilot.deleteConversation(c) } }
                    }
                }
            } label: { Image(systemName: "clock").font(.system(size: 12.5)).frame(width: 26, height: 24) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Chat history for this session").accessibilityLabel("Chat history for this session")
            Button { copilot.newChat() } label: {
                Image(systemName: "square.and.pencil").font(.system(size: 12.5)).frame(width: 26, height: 24)
            }
            .buttonStyle(HoverButtonStyle()).help("New chat").accessibilityLabel("New chat")
        }
        .foregroundStyle(.secondary)
        .padding(.leading, 12).padding(.trailing, 8)
        .frame(height: 48)
    }

    private var modelSwitcher: some View {
        Menu {
            Section("Provider") {
                ForEach(config.providerChoices) { c in
                    Button { config.providerChoiceID = c.id } label: {
                        if c.id == config.providerChoiceID { Label(c.label, systemImage: "checkmark") } else { Text(c.label) }
                    }
                }
            }
            Divider()
            Button("AI Settings…") { NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) }
        } label: {
            HStack(spacing: 3) {
                Text(config.provider.label.replacingOccurrences(of: " (beta)", with: "").replacingOccurrences(of: "Google ", with: "")
                        .replacingOccurrences(of: " CLI", with: "")).fontWeight(.medium).lineLimit(1).fixedSize()
                Text("· " + Self.shortModel(config.model(for: config.provider)))
                    .lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold))
            }
            .font(.system(size: 10.5)).foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .help("\(config.providerLabel) · \(config.model(for: config.provider)) — click to switch")
        .accessibilityLabel("AI provider: \(config.providerLabel), model \(config.model(for: config.provider))")
    }

    /// "models/gemini-2.5-pro" → "gemini-2.5-pro", "anthropic/claude-x" → "claude-x".
    static func shortModel(_ m: String) -> String {
        var t = m.split(separator: "/").last.map(String.init) ?? m
        if let r = t.range(of: "…") { t = String(t[r.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "-_ ")) }
        return t.isEmpty ? m : t
    }

    // MARK: Conversation

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if copilot.conversation.messages.isEmpty, !copilot.streaming {
                        emptyState
                    }
                    ForEach(copilot.conversation.messages) { MessageView(message: $0) }
                    if copilot.streaming {
                        HStack(alignment: .top, spacing: 8) {
                            CopilotMark()
                            if copilot.streamText.isEmpty {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini)
                                    Text(copilot.status ?? "Thinking…").font(.system(size: 12)).foregroundStyle(.secondary)
                                }
                                .frame(height: 20)
                            } else {
                                RichText(text: copilot.streamText, finished: false)
                            }
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 14).padding(.vertical, 14)
            }
            .onChange(of: copilot.conversation.messages.count) { proxy.scrollTo("bottom") }
            .onChange(of: copilot.streamText) { proxy.scrollTo("bottom") }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                CopilotMark(size: 34)
                Text(window.active.map { "Ask about \($0.title)" } ?? "Ask Copilot")
                    .font(.system(size: 15, weight: .semibold)).lineLimit(2)
                Text(AIConfig.shared.autoContext
                     ? "Copilot sees this tab's screen, server stats and Docker status when you ask. Commands only run after you approve them."
                     : "Add context with + below, then ask. Commands only run after you approve them.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let issue = setupIssue {
                VStack(alignment: .leading, spacing: 6) {
                    Label(issue, systemImage: "key.fill").font(.system(size: 11.5)).foregroundStyle(.orange)
                    Button("Open AI Settings") { NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) }
                        .controlSize(.small)
                }
            }
            if window.active != nil {
                VStack(spacing: 0) {
                    suggestion("Explain the last error", "exclamationmark.bubble") { copilot.quickExplainLastError() }
                    suggestion("What should I check next?", "list.number") { copilot.quickNextSteps() }
                    suggestion("Annotated screenshot…", "camera.viewfinder") { showAnnotateAsk = true }
                    suggestion("Analyze a log…", "doc.text.magnifyingglass") { remoteMode = .analyze }
                    suggestion("Write a script", "scroll") { copilot.quickWriteScript() }
                }
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(DS.hairline))
                .disabled(copilot.streaming)
            } else {
                Text("Open a session to give Copilot something to look at.").font(.system(size: 11.5)).foregroundStyle(.tertiary)
            }
        }
        .padding(.top, 18)
    }

    private func suggestion(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.system(size: 12)).foregroundStyle(Color.accentColor).frame(width: 18)
                Text(title).font(.system(size: 12.5))
                Spacer()
                Image(systemName: "arrow.up.right").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 11).padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverButtonStyle())
    }

    private var setupIssue: String? {
        let k = config.provider
        if config.localOnly, !(AIHTTP.isLocal(config.baseURL(for: k)) && k == .openai) {
            return "“Local models only” is on: choose the OpenAI-compatible provider with a local URL (Ollama or LM Studio)."
        }
        if k.usesKey, k != .openai || !AIHTTP.isLocal(config.baseURL(for: k)), Vault.password(for: k.keyAccount) == nil {
            return "No API key saved for \(k.label)."
        }
        return nil
    }

    // MARK: Composer

    private var liveContext: Bool { AIConfig.shared.autoContext && copilot.tab?.hasTerminal == true }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if liveContext || !copilot.chips.isEmpty {
                FlowLayout(spacing: 4) {
                    if liveContext {
                        Label("Live screen", systemImage: "eye")
                            .font(.system(size: 10.5))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .foregroundStyle(Color.accentColor)
                            .background(Color.accentColor.opacity(0.10), in: Capsule())
                            .help("The terminal screen, server stats and Docker status are attached when you ask. Turn off in Settings → AI.")
                    }
                    ForEach(copilot.chips) { c in ChipView(item: c) { copilot.removeChip(c.id) } }
                }
            }
            if !copilot.pendingImages.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(copilot.pendingImages) { img in
                            AttachmentThumb(image: img, size: 52) { copilot.removeImage(img.id) }
                        }
                    }
                    .padding(.top, 2)
                }
                if let w = copilot.imageWarning {
                    let privacy = w.hasPrefix("Images are sent")
                    if !privacy {
                        Label(w, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11)).foregroundStyle(Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if !imageNoticeSeen {
                        HStack(spacing: 4) {
                            Label("Text inside images isn't redacted.", systemImage: "eye.trianglebadge.exclamationmark")
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Button("Got it") { imageNoticeSeen = true }.buttonStyle(.link)
                        }
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .help(w)
                    }
                }
            }
            TextField(window.active == nil ? "Ask Copilot…" : "Ask about this server…", text: $copilot.input, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(1...8)
                .focused($inputFocused)
                .onChange(of: inputFocused) { _, f in copilot.inputHasFocus = f }
                .onSubmit { if copilot.ensureBound(to: window) { copilot.send() } }
                .padding(.vertical, 3)
            HStack(spacing: 2) {
                contextMenu
                Button { pickFiles() } label: {
                    Image(systemName: "paperclip").font(.system(size: 12)).frame(width: 24, height: 22)
                }
                .buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary)
                .help("Attach images or files (or drop / paste them here)")
                .accessibilityLabel("Attach images or files (or drop / paste them here)")
                actionsMenu
                if !copilot.chips.isEmpty || !copilot.input.isEmpty {
                    Button {
                        guard copilot.ensureBound(to: window) else { return }
                        if AIConfig.shared.autoContext { copilot.attachLiveContext() }
                        showPreview = true
                    } label: { Image(systemName: "eye").font(.system(size: 12)).frame(width: 24, height: 22) }
                        .buttonStyle(HoverButtonStyle()).foregroundStyle(.secondary)
                        .help("Show exactly what will be sent")
                        .accessibilityLabel("Show exactly what will be sent")
                }
                Spacer()
                if copilot.streaming {
                    Button { copilot.stop() } label: {
                        Image(systemName: "stop.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 24, height: 24).background(Color.primary.opacity(0.75), in: Circle())
                    }
                    .buttonStyle(.plain).help("Stop").accessibilityLabel("Stop")
                } else {
                    let empty = copilot.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && copilot.pendingImages.isEmpty
                    Button { if copilot.ensureBound(to: window) { copilot.send() } } label: {
                        Image(systemName: "arrow.up").font(.system(size: 11.5, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(empty ? Color.secondary.opacity(0.35) : Color.accentColor, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(empty)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Send (Return) · new line: Shift-Return")
                }
            }
        }
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 7)
        .background(DS.canvas.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(inputFocused ? Color.accentColor.opacity(0.55) : DS.hairline, lineWidth: inputFocused ? 1.5 : 1))
        .animation(.easeOut(duration: 0.12), value: inputFocused)
        .padding(.horizontal, 10).padding(.bottom, 10).padding(.top, 4)
    }

    private var hasTerminal: Bool { window.active?.hasTerminal ?? false }

    private var contextMenu: some View {
        Menu {
            Button("Tab info (session, customer, OS, load)") { copilot.addTabInfo() }
            Button("Terminal selection") { copilot.addSelection() }
            Button("Last \(config.tailLines) terminal lines") { copilot.addLastLines() }
            Button("Docker containers") { copilot.addDocker() }
            Button("Telecom & Products") { copilot.addTelecom() }
            Divider()
            Button("Remote log or file…") { remoteMode = .attach }
        } label: {
            Image(systemName: "plus").font(.system(size: 12, weight: .medium)).frame(width: 24, height: 22)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(.secondary)
        .help("Add context")
        .accessibilityLabel("Add context")
        .disabled(window.active == nil)
    }

    private var actionsMenu: some View {
        Menu {
            Button { copilot.quickExplainSelection() } label: { Label("Explain selection", systemImage: "text.cursor") }
            Button { copilot.quickExplainLastError() } label: { Label("Explain last error", systemImage: "exclamationmark.bubble") }
            Button { remoteMode = .analyze } label: { Label("Analyze log…", systemImage: "doc.text.magnifyingglass") }
            Button { showAnnotateAsk = true } label: { Label("Annotated screenshot…", systemImage: "camera.viewfinder") }
            Button { copilot.quickNextSteps() } label: { Label("Next steps", systemImage: "list.number") }
            Button { copilot.quickWriteScript() } label: { Label("Write script", systemImage: "scroll") }
            Divider()
            Button { copilot.quickSummarize(.incident) } label: { Label("Incident summary", systemImage: "doc.richtext") }
            Button { copilot.quickSummarize(.customer) } label: { Label("Customer update", systemImage: "person.text.rectangle") }
        } label: {
            Image(systemName: "bolt").font(.system(size: 12)).frame(width: 24, height: 22)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(.secondary)
        .help("Quick actions")
        .accessibilityLabel("Quick actions")
        .disabled(copilot.streaming || window.active == nil)
    }
}

// MARK: - Sheets

/// Asks what the annotated screenshot should prove, so the AI marks only that.
private struct AnnotateAskSheet: View {
    var go: (String?) -> Void
    var cancel: () -> Void
    @State private var focus = ""
    @FocusState private var fieldFocused: Bool
    private let examples = ["Why can't we reach the server on that port?", "Where does it fail?", "Is the service actually running?"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("What should the screenshot point out?", systemImage: "camera.viewfinder")
                .font(.system(size: 14, weight: .semibold))
            Text("Copilot will box only the lines that answer this, crop to them, and keep the explanation short.")
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
            TextField("e.g. why we can't reach the .34 OCS server", text: $focus, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...3)
                .focused($fieldFocused)
                .onSubmit { if !focus.trimmingCharacters(in: .whitespaces).isEmpty { go(focus) } }
            HStack(spacing: 6) {
                ForEach(examples, id: \.self) { e in
                    Button(e) { focus = e }
                        .buttonStyle(.plain).font(.system(size: 10.5))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
            }
            HStack {
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Just mark up my screen") { go(nil) }
                    .help("No question: highlight the 1–3 most important lines on screen")
                Button("Make screenshot") { go(focus) }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(focus.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(18).frame(width: 520)
        .onAppear { fieldFocused = true }
    }
}

private struct PreviewSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("What will be sent").font(.title3.weight(.semibold))
            Text("This is the exact request text, after redaction. Nothing else is transmitted.").font(.callout).foregroundStyle(.secondary)
            ScrollView {
                Text(text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 640, height: 520)
    }
}

struct RunApprovalSheet: View {
    let run: PendingRun
    @ObservedObject private var copilot = Copilot.shared
    @State private var acknowledged = false
    @Environment(\.dismiss) private var dismiss

    private var destructive: Bool { run.findings.contains { !$0.label.hasPrefix("runs with sudo") } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Run this command?", systemImage: destructive ? "exclamationmark.triangle.fill" : "terminal")
                .font(.title3.weight(.semibold)).foregroundStyle(destructive ? .red : .primary)
            HStack(spacing: 6) {
                Text("Target session").foregroundStyle(.secondary)
                Text(run.sessionName).fontWeight(.medium)
                Text(run.subtitle).font(.callout.monospaced()).foregroundStyle(.secondary)
            }
            ScrollView {
                Text(run.command).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .frame(minHeight: 60, maxHeight: 180)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(destructive ? Color.red.opacity(0.7) : DS.hairline))
            if !run.findings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(run.findings, id: \.label) { f in
                        Label(f.label.hasPrefix("runs with sudo") ? f.label : "Potentially destructive: \(f.label)", systemImage: "exclamationmark.triangle.fill")
                            .font(.callout).foregroundStyle(f.label.hasPrefix("runs with sudo") ? .orange : .red)
                    }
                }
                if destructive {
                    Toggle("I understand this can cause data loss or an outage on this server", isOn: $acknowledged)
                }
            }
            Text("The command is typed into the terminal and Return is pressed. You can watch it run and press Ctrl-C to interrupt.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button { copilot.confirmRun(run) } label: { Text(destructive ? "Run anyway" : "Run") }
                    .keyboardShortcut(destructive ? KeyboardShortcut("r", modifiers: .command) : .defaultAction)
                    .tint(destructive ? .red : .accentColor)
                    .buttonStyle(.borderedProminent)
                    .disabled(destructive && !acknowledged)
            }
        }
        .padding(18).frame(width: 520)
    }
}

struct RemoteSourceSheet: View {
    enum Mode: String, Identifiable { case attach, analyze; var id: String { rawValue } }
    let mode: Mode
    init(mode: Mode) { self.mode = mode }

    @ObservedObject private var copilot = Copilot.shared
    @State private var src: RemoteSource = .journal
    @State private var param = ""
    @State private var lines = 300
    @State private var busy = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var preview: String? {
        src.command(param: param, lines: lines, sudoDocker: copilot.tab?.docker?.usesSudo ?? false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(mode == .analyze ? "Analyze a log" : "Attach remote output").font(.title3.weight(.semibold))
            Text("Fetched read-only over this tab's existing SSH connection. Output is capped at \(RemoteSource.byteCap / 1024) KB (the most recent part is kept) and any truncation is reported.")
                .font(.callout).foregroundStyle(.secondary)
            Picker("Source", selection: $src) {
                ForEach(RemoteSource.allCases) { Text($0.title).tag($0) }
            }
            if let label = src.paramLabel {
                HStack {
                    TextField(label, text: $param, prompt: Text(src.paramPlaceholder))
                    if src == .dockerLogs, let cs = copilot.tab?.docker?.containers, !cs.isEmpty {
                        Menu("Pick") { ForEach(cs) { c in Button(c.name) { param = c.name } } }.fixedSize()
                    }
                }
            }
            Stepper("Lines: \(lines)", value: $lines, in: 50...5000, step: 50)
            if let p = preview {
                Text("$ " + p).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
            if let e = error { Text(e).font(.callout).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(mode == .analyze ? "Fetch & analyze" : "Attach") { go() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(busy || preview == nil)
            }
        }
        .padding(18).frame(width: 520)
    }

    private func go() {
        busy = true; error = nil
        Task {
            do {
                let item = try await copilot.fetchRemote(src, param: param, lines: lines)
                if item.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    error = "The command returned no output."
                } else {
                    if mode == .analyze { copilot.analyzeLog(item) } else { copilot.add(item) }
                    dismiss()
                }
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}
