import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// An image attached to a chat message. Stored downscaled (≤ 1568 px on the
/// long edge, the size vision models actually use) so requests and saved
/// history stay small.
struct AIImage: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var mediaType: String
    var data: Data
    var width: Int = 0
    var height: Int = 0

    static let maxEdge = 1568
    static let maxBytes = 3_500_000   // stays under every provider's 5 MB/base64 limit
    static let maxPerMessage = 6

    var nsImage: NSImage? { NSImage(data: data) }
    var sizeLabel: String { ContextItem.fmtBytes(data.count) }

    /// Decodes, downscales and re-encodes any image macOS can read (PNG, JPEG, HEIC, TIFF, GIF, WebP, …).
    static func make(from raw: Data, name: String) -> AIImage? {
        guard let src = CGImageSourceCreateWithData(raw as CFData, nil), CGImageSourceGetCount(src) > 0 else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        // Screenshots stay PNG (sharp text); photos or anything big become JPEG.
        var out = encode(cg, type: UTType.png, quality: nil)
        var mime = "image/png"
        if out == nil || out!.count > 1_500_000 {
            for q in [0.88, 0.75, 0.6] {
                out = encode(cg, type: UTType.jpeg, quality: q)
                mime = "image/jpeg"
                if let o = out, o.count <= maxBytes { break }
            }
        }
        guard let data = out, data.count <= maxBytes else { return nil }
        let base = (name as NSString).deletingPathExtension
        return AIImage(name: (base.isEmpty ? "image" : base) + (mime == "image/png" ? ".png" : ".jpg"),
                       mediaType: mime, data: data, width: cg.width, height: cg.height)
    }

    static func make(from image: NSImage, name: String) -> AIImage? {
        guard let tiff = image.tiffRepresentation else { return nil }
        return make(from: tiff, name: name)
    }

    private static func encode(_ img: CGImage, type: UTType, quality: Double?) -> Data? {
        let d = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(d, type.identifier as CFString, 1, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if let quality { props[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, img, props as CFDictionary)
        return CGImageDestinationFinalize(dest) ? d as Data : nil
    }
}

/// Turns dropped, pasted or picked files into chat attachments.
enum AIAttachmentLoader {
    enum Loaded { case image(AIImage), text(ContextItem), rejected(String) }

    static let textCap = 200_000
    static let fileSizeLimit = 25_000_000

    static func load(_ url: URL) -> Loaded {
        let name = url.lastPathComponent
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return .rejected("\(name) is a folder.") }
        guard size <= fileSizeLimit else { return .rejected("\(name) is too large (\(ContextItem.fmtBytes(size)); limit 25 MB).") }
        let type = UTType(filenameExtension: url.pathExtension.lowercased())
        if let type, type.conforms(to: .image) {
            guard let d = try? Data(contentsOf: url), let img = AIImage.make(from: d, name: name) else {
                return .rejected("Could not read the image \(name).")
            }
            return .image(img)
        }
        if let type, type.conforms(to: .pdf) {
            guard let doc = PDFDocument(url: url) else { return .rejected("Could not open \(name).") }
            let text = doc.string ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .rejected("\(name) has no selectable text (a scanned PDF). Attach a screenshot of the page instead.")
            }
            return .text(item(name: name, detail: "PDF · \(doc.pageCount) page\(doc.pageCount == 1 ? "" : "s")", body: text))
        }
        guard let d = try? Data(contentsOf: url) else { return .rejected("Could not read \(name).") }
        guard let text = decodeText(d) else {
            return .rejected("\(name) isn't a text file. You can attach images, PDFs and text files (logs, configs, scripts, CSV, JSON …).")
        }
        return .text(item(name: name, detail: ContextItem.fmtBytes(d.count), body: text))
    }

    /// Text, or nil for binary data (NUL bytes or invalid in every encoding tried).
    static func decodeText(_ d: Data) -> String? {
        if d.isEmpty { return "" }
        if d.prefix(8192).contains(0) { return nil }
        if let s = String(data: d, encoding: .utf8) { return s }
        if let s = String(data: d, encoding: .isoLatin1) {
            // Mostly printable? Otherwise it's binary.
            let ctrl = s.unicodeScalars.prefix(8192).filter { $0.value < 32 && ![9, 10, 13].contains($0.value) }.count
            return ctrl < 20 ? s : nil
        }
        return nil
    }

    static func item(name: String, detail: String, body: String) -> ContextItem {
        var b = body, note: String?
        if b.count > textCap {
            b = String(b.suffix(textCap))
            note = "\(name) was \(body.count / 1000) KB; only its last \(textCap / 1000) KB are included."
        }
        return ContextItem(kind: .file, title: name, detail: detail, body: b, truncationNote: note)
    }

    /// Images and files on a pasteboard (Finder copies, screenshots copied with ⌃⇧⌘4, images copied from browsers).
    static func fromPasteboard(_ pb: NSPasteboard) -> [Loaded] {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls.map(load)
        }
        for t in [NSPasteboard.PasteboardType.png, .tiff, NSPasteboard.PasteboardType("public.jpeg"), NSPasteboard.PasteboardType("public.heic")] {
            if let d = pb.data(forType: t), let img = AIImage.make(from: d, name: "Pasted image") { return [.image(img)] }
        }
        if let img = (pb.readObjects(forClasses: [NSImage.self]) as? [NSImage])?.first, let a = AIImage.make(from: img, name: "Pasted image") {
            return [.image(a)]
        }
        return []
    }

    static func pasteboardHasAttachment(_ pb: NSPasteboard) -> Bool {
        let types = pb.types ?? []
        if types.contains(.fileURL) { return true }
        let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff, .init("public.jpeg"), .init("public.heic")]
        // Rich text from browsers also carries a TIFF preview; only treat it as an image when there's no plain text.
        return types.contains(where: imageTypes.contains) && !types.contains(.string)
    }
}
