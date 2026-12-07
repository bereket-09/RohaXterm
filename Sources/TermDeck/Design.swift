import AppKit
import SwiftUI

// MARK: - Tokens

enum DS {
    static let railWidth: CGFloat = 52
    static let tabHeight: CGFloat = 34
    static let statusHeight: CGFloat = 26
    static let corner: CGFloat = 8

    static let rail = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.085, alpha: 1) : NSColor(white: 0.915, alpha: 1)
    })
    static let panel = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.955, alpha: 1)
    })
    static let chrome = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.15, alpha: 1) : NSColor(white: 0.935, alpha: 1)
    })
    static let canvasNS = NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.06, alpha: 1) : NSColor(white: 0.985, alpha: 1)
    }
    static let canvas = Color(nsColor: canvasNS)
    static let hairline = Color.primary.opacity(0.09)
    static let hover = Color.primary.opacity(0.06)
    static let selected = Color.accentColor.opacity(0.20)
}

// MARK: - Tag colors

enum TagColor: String, CaseIterable, Identifiable {
    case none = "", red, orange, yellow, green, mint, teal, blue, indigo, purple, pink, gray
    var id: String { rawValue }
    var color: Color {
        switch self {
        case .none: .secondary
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .mint: .mint
        case .teal: .teal
        case .blue: .blue
        case .indigo: .indigo
        case .purple: .purple
        case .pink: .pink
        case .gray: .gray
        }
    }
    static func of(_ raw: String) -> TagColor { TagColor(rawValue: raw) ?? .none }
}

enum IconCatalog {
    static let symbols: [String] = [
        "terminal", "apple.terminal", "server.rack", "desktopcomputer", "laptopcomputer", "display",
        "cpu", "memorychip", "externaldrive", "internaldrive", "cylinder.split.1x2", "shippingbox",
        "cloud", "globe", "network", "antenna.radiowaves.left.and.right", "wifi", "dot.radiowaves.left.and.right",
        "lock.shield", "key", "bolt", "flame", "leaf", "bolt.horizontal",
        "building.2", "building.columns", "phone", "envelope", "cart", "creditcard",
        "chart.bar", "gearshape.2", "hammer", "wrench.and.screwdriver", "ladybug", "testtube.2",
        "flask", "star", "heart", "flag", "bell", "briefcase",
        "house", "folder", "tray.2", "archivebox", "film", "music.note",
        "gamecontroller", "airplane", "car", "tram", "map", "person.2",
    ]
}

// MARK: - Badges

/// A session icon in a tinted rounded square.
struct SessionBadge: View {
    let symbol: String
    var color: String = ""
    var size: CGFloat = 22
    /// OS logo key (Session.osLogo); shown instead of the symbol when known.
    var os: String = ""

    var body: some View {
        let tag = TagColor.of(color)
        let logo = OSLogo.of(os)
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(logo.map { $0.color.opacity(0.16) } ?? (tag == .none ? Color.primary.opacity(0.10) : tag.color.opacity(0.22)))
            .frame(width: size, height: size)
            .overlay {
                if let logo {
                    OSLogoMark(logo: logo, size: size * 0.7)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: size * 0.5, weight: .semibold))
                        .foregroundStyle(tag == .none ? Color.primary.opacity(0.75) : tag.color)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                // Keep the session's colour tag visible on a logo tile.
                if logo != nil, tag != .none {
                    Circle().fill(tag.color).frame(width: size * 0.3, height: size * 0.3)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
                        .offset(x: size * 0.06, y: size * 0.06)
                }
            }
            .help(logo?.name ?? "")
    }
}

/// A folder icon: its logo image if it has one, otherwise a tinted symbol.
struct FolderBadge: View {
    let meta: FolderMeta
    var open: Bool = false
    var size: CGFloat = 20

    var body: some View {
        if !meta.logo.isEmpty, let img = NSImage(contentsOf: SessionStore.logosDir.appendingPathComponent(meta.logo)) {
            Image(nsImage: img)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        } else {
            let tag = TagColor.of(meta.color)
            Image(systemName: meta.icon.isEmpty ? (open ? "folder.fill" : "folder") : meta.icon)
                .font(.system(size: size * 0.72, weight: .medium))
                .foregroundStyle(tag == .none ? Color.accentColor : tag.color)
                .frame(width: size, height: size)
        }
    }
}

struct StatusDot: View {
    let status: TabItem.Status
    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7)
            .overlay(Circle().stroke(color.opacity(0.35), lineWidth: status == .connecting ? 3 : 0))
            .accessibilityElement()
            .accessibilityLabel(label)
            .help(label)
    }
    var label: String {
        switch status {
        case .connected: "Connected"
        case .connecting: "Connecting"
        case .ended: "Disconnected"
        case .idle: "Not connected"
        }
    }
    var color: Color {
        switch status {
        case .connected: .green
        case .connecting: .yellow
        case .ended: .red
        case .idle: .gray
        }
    }
}

// MARK: - Pickers

struct ColorPickerRow: View {
    @Binding var selection: String
    var body: some View {
        HStack(spacing: 6) {
            ForEach(TagColor.allCases) { c in
                Button { selection = c.rawValue } label: {
                    ZStack {
                        Circle().fill(c == .none ? Color.primary.opacity(0.12) : c.color)
                            .frame(width: 18, height: 18)
                        if c == .none { Image(systemName: "slash.circle").font(.system(size: 10)).foregroundStyle(.secondary) }
                        if selection == c.rawValue {
                            Circle().stroke(Color.primary, lineWidth: 2).frame(width: 23, height: 23)
                        }
                    }
                    .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(c == .none ? "No color" : c.rawValue.capitalized)
            }
        }
    }
}

struct IconGrid: View {
    @Binding var selection: String
    var color: String
    var defaultSymbol: String

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 6), count: 12), spacing: 6) {
            ForEach([""] + IconCatalog.symbols, id: \.self) { sym in
                Button { selection = sym } label: {
                    SessionBadge(symbol: sym.isEmpty ? defaultSymbol : sym, color: color, size: 28)
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(selection == sym ? Color.accentColor : .clear, lineWidth: 2).padding(-2))
                }
                .buttonStyle(.plain)
                .help(sym.isEmpty ? "Default" : sym)
            }
        }
    }
}

/// Edit a folder's icon, color and logo.
struct FolderAppearanceSheet: View {
    let path: [String]
    @State var meta: FolderMeta
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                FolderBadge(meta: meta, size: 44)
                VStack(alignment: .leading) {
                    Text(path.last ?? "Folder").font(.title3.weight(.semibold))
                    Text(path.dropLast().joined(separator: " › ").ifEmpty("Top level")).font(.caption).foregroundStyle(.secondary)
                }
            }
            GroupBox("Logo") {
                HStack {
                    Text(meta.logo.isEmpty ? "Use a company or client logo (PNG, JPG, SVG, ICNS)." : "Logo set.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if !meta.logo.isEmpty { Button("Remove") { meta.logo = "" } }
                    Button("Choose Image…") {
                        let p = NSOpenPanel()
                        p.allowedContentTypes = [.image]
                        if p.runModal() == .OK, let u = p.url, let name = SessionStore.shared.importLogo(u) { meta.logo = name }
                    }
                }
                .padding(4)
            }
            GroupBox("Color") { ColorPickerRow(selection: $meta.color).padding(4) }
            GroupBox("Icon") {
                IconGrid(selection: $meta.icon, color: meta.color, defaultSymbol: "folder").padding(4)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { SessionStore.shared.setMeta(meta, for: path); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}

// MARK: - Small views

struct HoverButtonStyle: ButtonStyle {
    var active = false
    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, active: active)
    }
    private struct HoverBody: View {
        let configuration: ButtonStyleConfiguration
        let active: Bool
        @State private var hover = false
        var body: some View {
            configuration.label
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(active ? DS.selected : hover ? DS.hover : .clear))
                .opacity(configuration.isPressed ? 0.6 : 1)
                .onHover { hover = $0 }
                .contentShape(Rectangle())
        }
    }
}

struct MeterBar: View {
    let fraction: Double
    var width: CGFloat = 36
    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.primary.opacity(0.12))
            Capsule().fill(color).frame(width: max(2, width * min(1, max(0, fraction))))
        }
        .frame(width: width, height: 5)
    }
    var color: Color { fraction > 0.9 ? .red : fraction > 0.7 ? .orange : .green }
}

extension NSColor {
    var swiftTermColor: SwiftTermColor {
        let c = usingColorSpace(.sRGB) ?? self
        return SwiftTermColor(red: UInt16(c.redComponent * 65535), green: UInt16(c.greenComponent * 65535), blue: UInt16(c.blueComponent * 65535))
    }
}
