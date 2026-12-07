import AppKit

/// What the AI asks to highlight. It writes a fenced block:
///
///     ```annotate
///     {"title": "Why 192.0.2.34 is unreachable",
///      "highlights": [{"text": "100% packet loss", "label": "No reply inside the VRF", "color": "red"}]}
///     ```
struct AnnotationSpec: Codable, Equatable {
    struct Highlight: Codable, Equatable {
        var text: String
        var label: String?
        var color: String?
    }
    var title: String?
    var highlights: [Highlight]
    /// "focus" (default): crop to the highlighted lines. "screen": show the whole screen.
    var scope: String? = nil

    static func parse(_ json: String) -> AnnotationSpec? {
        let t = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let d = t.data(using: .utf8) else { return nil }
        if let s = try? JSONDecoder().decode(AnnotationSpec.self, from: d), !s.highlights.isEmpty { return s }
        // Tolerate a bare array of highlights.
        if let h = try? JSONDecoder().decode([Highlight].self, from: d), !h.isEmpty { return AnnotationSpec(title: nil, highlights: h) }
        return nil
    }
}

/// Draws terminal text as a clean image with numbered boxes, arrows and labels.
///
/// The text is re-rendered (not a pixel grab), so every highlight lands exactly
/// on its characters, and it works for tabs that aren't on screen.
enum TerminalAnnotator {
    struct Output { var image: AIImage; var missing: [String] }

    static let maxLines = 48
    static let context = 3

    struct Match { var row: Int; var col: Int; var len: Int; var index: Int; var h: AnnotationSpec.Highlight }

    /// `lines` is the terminal text (scrollback + screen), `screenRows` how many of the last lines are on screen.
    static func render(lines raw: [String], screenRows: Int, spec: AnnotationSpec, theme: TerminalTheme?,
                       font: NSFont? = nil, name: String = "Annotated screenshot") -> Output? {
        var lines = raw
        while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        guard !lines.isEmpty else { return nil }

        // Find each highlight, newest occurrence first (what's on screen now).
        var matches: [Match] = []
        var missing: [String] = []
        for (i, h) in spec.highlights.prefix(9).enumerated() {
            let needle = h.text.trimmingCharacters(in: .whitespaces)
            guard !needle.isEmpty else { continue }
            if let m = find(needle, in: lines) {
                matches.append(Match(row: m.row, col: m.col, len: m.len, index: i + 1, h: h))
            } else {
                missing.append(needle)
            }
        }
        guard !matches.isEmpty else { return nil }

        // Which lines to show.
        var rowsToShow: [Int]
        if spec.scope?.lowercased() == "screen" {
            // The screen, widened to include every match, then trimmed to fit.
            let screenStart = max(0, lines.count - max(screenRows, 1))
            var lo = max(0, min(screenStart, (matches.map(\.row).min() ?? screenStart) - context))
            var hi = lines.count - 1
            if hi - lo + 1 > maxLines {
                let first = matches.map(\.row).min()!, last = matches.map(\.row).max()!
                lo = max(0, first - context)
                hi = min(lines.count - 1, max(last + context, lo + maxLines - 1))
                if hi - lo + 1 > maxLines { lo = max(0, hi - maxLines + 1) }
            }
            rowsToShow = Array(lo...hi)
        } else {
            // Focus: each match with one line around it, plus the command that produced it.
            var set = Set<Int>()
            for m in matches {
                for r in max(0, m.row - 1)...min(lines.count - 1, m.row + 1) { set.insert(r) }
                if let cmd = (stride(from: m.row - 1, through: max(0, m.row - 25), by: -1)).first(where: { isPromptLine(lines[$0]) }) {
                    set.insert(cmd)
                }
            }
            rowsToShow = set.sorted()
            // Drop blank lines at the edges of each block.
            let matchRows = Set(matches.map(\.row))
            rowsToShow = rowsToShow.filter { r in !lines[r].trimmingCharacters(in: .whitespaces).isEmpty || matchRows.contains(r) }
            if rowsToShow.count > maxLines { rowsToShow = Array(rowsToShow.suffix(maxLines)) }
        }
        // Lay out, with a "⋯" row wherever lines were skipped.
        var shown: [String] = []
        var gapRows = Set<Int>()
        var displayIndex: [Int: Int] = [:]
        var prev: Int?
        for r in rowsToShow {
            if let p = prev, r > p + 1 {
                gapRows.insert(shown.count)
                shown.append("⋯  \(r - p - 1) line\(r - p - 1 == 1 ? "" : "s") hidden")
            }
            displayIndex[r] = shown.count
            shown.append(lines[r])
            prev = r
        }
        let visible = matches.compactMap { m -> Match? in
            guard let d = displayIndex[m.row] else { return nil }
            var x = m; x.row = d; return x
        }

        // Geometry (points; drawn at 2× for sharp text).
        let f = font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let charW = ("M" as NSString).size(withAttributes: [.font: f]).width
        let lineH = ceil((f.ascender - f.descender + f.leading) * 1.25)
        let longest = min(160, shown.map { $0.count }.max() ?? 80)
        let pad: CGFloat = 18, titleH: CGFloat = spec.title == nil ? 0 : 34
        let gutterW: CGFloat = 300
        let textW = max(CGFloat(longest) * charW, 420)
        let W = pad + textW + 28 + gutterW + pad
        let H = pad + titleH + CGFloat(shown.count) * lineH + pad
        let scale: CGFloat = 2

        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * scale), pixelsHigh: Int(H * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: W, height: H)
        NSGraphicsContext.saveGraphicsState()
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { NSGraphicsContext.restoreGraphicsState(); return nil }
        NSGraphicsContext.current = ctx
        defer { NSGraphicsContext.restoreGraphicsState() }

        let bg = theme?.background ?? NSColor(white: 0.08, alpha: 1)
        let fg = theme?.foreground ?? NSColor(white: 0.88, alpha: 1)
        let dark = (bg.usingColorSpace(.deviceRGB)?.brightnessComponent ?? 0) < 0.5
        // y measured from the top.
        func y(_ top: CGFloat, _ h: CGFloat) -> CGFloat { H - top - h }

        bg.setFill(); NSRect(x: 0, y: 0, width: W, height: H).fill()
        // Gutter panel for labels.
        let gutterX = pad + textW + 28
        (dark ? NSColor.white.withAlphaComponent(0.04) : NSColor.black.withAlphaComponent(0.035)).setFill()
        NSBezierPath(roundedRect: NSRect(x: gutterX - 10, y: pad / 2, width: gutterW + 10 + pad / 2, height: H - pad), xRadius: 10, yRadius: 10).fill()

        if let t = spec.title {
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: fg]
            (t as NSString).draw(at: NSPoint(x: pad, y: y(pad + 4, 20)), withAttributes: attrs)
        }
        let top0 = pad + titleH

        // Text, dimmed except highlighted rows so the eye goes to the evidence.
        let hot = Set(visible.map(\.row))
        for (r, line) in shown.enumerated() {
            let s = line.count > 160 ? String(line.prefix(159)) + "…" : line
            let col = hot.contains(r) ? fg : fg.withAlphaComponent(gapRows.contains(r) ? 0.35 : 0.55)
            let f = gapRows.contains(r) ? NSFont.systemFont(ofSize: f.pointSize - 2, weight: .medium) : f
            (s as NSString).draw(at: NSPoint(x: pad, y: y(top0 + CGFloat(r) * lineH + (lineH - f.pointSize * 1.2) / 2, f.pointSize * 1.2)),
                                 withAttributes: [.font: f, .foregroundColor: col])
        }

        // Labels stacked in the gutter, kept near their target row without overlapping.
        let labelFont = NSFont.systemFont(ofSize: 12, weight: .medium)
        var nextFree: CGFloat = top0
        let ordered = visible.sorted { ($0.row, $0.col) < ($1.row, $1.col) }
        for m in ordered {
            let c = color(m.h.color, index: m.index)
            let x0 = pad + CGFloat(min(m.col, 159)) * charW - 3
            let wBox = CGFloat(max(1, min(m.len, 160 - m.col))) * charW + 6
            let boxTop = top0 + CGFloat(m.row) * lineH + 1
            let box = NSRect(x: x0, y: y(boxTop, lineH - 2), width: wBox, height: lineH - 2)
            c.withAlphaComponent(0.18).setFill()
            let bp = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4); bp.fill()
            c.setStroke(); bp.lineWidth = 2; bp.stroke()

            // Label card.
            let text = m.h.label?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? m.h.text
            let maxTextW = gutterW - 44
            let bounding = (text as NSString).boundingRect(with: NSSize(width: maxTextW, height: 200), options: [.usesLineFragmentOrigin],
                                                           attributes: [.font: labelFont])
            let cardH = max(26, ceil(bounding.height) + 12)
            let want = boxTop + (lineH - cardH) / 2
            let cardTop = max(want, nextFree)
            nextFree = cardTop + cardH + 8
            let card = NSRect(x: gutterX, y: y(cardTop, cardH), width: gutterW - 6, height: cardH)
            c.withAlphaComponent(dark ? 0.22 : 0.14).setFill()
            NSBezierPath(roundedRect: card, xRadius: 7, yRadius: 7).fill()
            c.withAlphaComponent(0.8).setStroke()
            let cp = NSBezierPath(roundedRect: card, xRadius: 7, yRadius: 7); cp.lineWidth = 1; cp.stroke()
            // Number badge.
            let badge = NSRect(x: card.minX + 7, y: card.maxY - 6 - 18, width: 18, height: 18)
            c.setFill(); NSBezierPath(ovalIn: badge).fill()
            let num = "\(m.index)" as NSString
            let na: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .bold), .foregroundColor: NSColor.white]
            let ns = num.size(withAttributes: na)
            num.draw(at: NSPoint(x: badge.midX - ns.width / 2, y: badge.midY - ns.height / 2), withAttributes: na)
            (text as NSString).draw(with: NSRect(x: card.minX + 32, y: card.minY + 6, width: maxTextW, height: cardH - 12),
                                    options: [.usesLineFragmentOrigin],
                                    attributes: [.font: labelFont, .foregroundColor: fg])

            // Arrow from the box to the card.
            // Start after the end of the line so the arrow never runs through text.
            let lineEnd = pad + CGFloat(min(160, shown[m.row].count)) * charW + 6
            let start = NSPoint(x: max(box.maxX + 2, lineEnd), y: box.midY)
            if start.x > box.maxX + 4 {
                let dots = NSBezierPath()
                dots.move(to: NSPoint(x: box.maxX + 2, y: box.minY - 1)); dots.line(to: NSPoint(x: start.x, y: box.minY - 1))
                dots.setLineDash([2, 3], count: 2, phase: 0); dots.lineWidth = 1
                c.withAlphaComponent(0.6).setStroke(); dots.stroke()
            }
            let end = NSPoint(x: card.minX - 2, y: card.maxY - 15)
            let arrow = NSBezierPath()
            arrow.move(to: start)
            let midX = max(start.x + 12, (start.x + end.x) / 2)
            arrow.curve(to: end, controlPoint1: NSPoint(x: midX, y: start.y), controlPoint2: NSPoint(x: midX, y: end.y))
            c.setStroke(); arrow.lineWidth = 1.8; arrow.stroke()
            let head = NSBezierPath()
            head.move(to: end)
            head.line(to: NSPoint(x: end.x - 8, y: end.y + 4.5))
            head.line(to: NSPoint(x: end.x - 8, y: end.y - 4.5))
            head.close()
            c.setFill(); head.fill()
            // Small badge at the box too, so numbers read without following arrows.
            let small = NSRect(x: box.minX - 8, y: box.maxY - 8, width: 14, height: 14)
            c.setFill(); NSBezierPath(ovalIn: small).fill()
            let sa: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 8.5, weight: .bold), .foregroundColor: NSColor.white]
            let ss = num.size(withAttributes: sa)
            num.draw(at: NSPoint(x: small.midX - ss.width / 2, y: small.midY - ss.height / 2), withAttributes: sa)
        }
        ctx.flushGraphics()

        guard let png = rep.representation(using: .png, properties: [:]),
              let img = AIImage.make(from: png, name: name) else { return nil }
        return Output(image: img, missing: missing)
    }

    /// A shell prompt line with a command after it ("user@host:/path$ cmd").
    static func isPromptLine(_ l: String) -> Bool {
        l.range(of: #"[A-Za-z0-9._-]+@[A-Za-z0-9._-]+:[^\s]*[$#] \S"#, options: .regularExpression) != nil
            || l.range(of: #"^\[[^\]]+\][$#] \S"#, options: .regularExpression) != nil
    }

    /// Newest line containing `needle` (exact, then case-insensitive, then whitespace-insensitive).
    static func find(_ needle: String, in lines: [String]) -> (row: Int, col: Int, len: Int)? {
        for opts: String.CompareOptions in [[], [.caseInsensitive]] {
            for r in stride(from: lines.count - 1, through: 0, by: -1) {
                if let range = lines[r].range(of: needle, options: opts) {
                    return (r, lines[r].distance(from: lines[r].startIndex, to: range.lowerBound), needle.count)
                }
            }
        }
        let squeezed = needle.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard squeezed != needle else { return nil }
        for r in stride(from: lines.count - 1, through: 0, by: -1) {
            let l = lines[r].split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            if l.range(of: squeezed, options: .caseInsensitive) != nil, let first = needle.split(separator: " ").first,
               let range = lines[r].range(of: String(first), options: .caseInsensitive) {
                return (r, lines[r].distance(from: lines[r].startIndex, to: range.lowerBound), min(lines[r].count, squeezed.count + 4))
            }
        }
        return nil
    }

    static func color(_ name: String?, index: Int) -> NSColor {
        switch name?.lowercased() {
        case "red", "error": return .systemRed
        case "orange", "warning", "warn": return .systemOrange
        case "yellow": return .systemYellow
        case "green", "ok", "success": return .systemGreen
        case "blue", "info": return .systemBlue
        case "purple": return .systemPurple
        case "pink": return .systemPink
        case "teal": return .systemTeal
        default: return [NSColor.systemRed, .systemOrange, .systemBlue, .systemPurple, .systemGreen, .systemTeal][(index - 1) % 6]
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
