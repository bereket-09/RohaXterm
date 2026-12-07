import CryptoKit
import AppKit
import CFreeRDPBridge

// MARK: - Events

enum RDPEvent {
    case connecting
    case connected
    case desktopSize(Int, Int)
    case ended(String?)          // clean end, optional reason
    case failed(String)          // connection error
    case authFailed(String?)     // credentials rejected: ask again
}

// MARK: - Key table (macOS virtual key code -> RDP set-1 scancode)

enum RDPKeyMap {
    /// Value: scancode | 0x100 when the key is an "extended" (E0) key.
    static let table: [UInt16: Int] = [
        0: 0x1E, 1: 0x1F, 2: 0x20, 3: 0x21, 4: 0x23, 5: 0x22, 6: 0x2C, 7: 0x2D, 8: 0x2E, 9: 0x2F,
        10: 0x56, 11: 0x30, 12: 0x10, 13: 0x11, 14: 0x12, 15: 0x13, 16: 0x15, 17: 0x14,
        18: 0x02, 19: 0x03, 20: 0x04, 21: 0x05, 22: 0x07, 23: 0x06, 24: 0x0D, 25: 0x0A, 26: 0x08,
        27: 0x0C, 28: 0x09, 29: 0x0B, 30: 0x1B, 31: 0x18, 32: 0x16, 33: 0x1A, 34: 0x17, 35: 0x19,
        36: 0x1C, 37: 0x26, 38: 0x24, 39: 0x28, 40: 0x25, 41: 0x27, 42: 0x2B, 43: 0x33, 44: 0x35,
        45: 0x31, 46: 0x32, 47: 0x34, 48: 0x0F, 49: 0x39, 50: 0x29, 51: 0x0E, 53: 0x01,
        // keypad
        65: 0x53, 67: 0x37, 69: 0x4E, 71: 0x45, 75: 0x135, 76: 0x11C, 78: 0x4A, 81: 0x0D,
        82: 0x52, 83: 0x4F, 84: 0x50, 85: 0x51, 86: 0x4B, 87: 0x4C, 88: 0x4D, 89: 0x47, 91: 0x48, 92: 0x49,
        // function row
        122: 0x3B, 120: 0x3C, 99: 0x3D, 118: 0x3E, 96: 0x3F, 97: 0x40, 98: 0x41, 100: 0x42,
        101: 0x43, 109: 0x44, 103: 0x57, 111: 0x58,
        105: 0x137,  // F13 -> Print Screen
        107: 0x46,   // F14 -> Scroll Lock
        113: 0x45,   // F15 -> Pause-ish (Num Lock position)
        // navigation (extended)
        114: 0x152, 115: 0x147, 116: 0x149, 117: 0x153, 119: 0x14F, 121: 0x151,
        123: 0x14B, 124: 0x14D, 125: 0x150, 126: 0x148,
        110: 0x15D,  // context menu key
    ]

    // Modifier key codes
    static let lShift: UInt16 = 56, rShift: UInt16 = 60, lCtrl: UInt16 = 59, rCtrl: UInt16 = 62
    static let lAlt: UInt16 = 58, rAlt: UInt16 = 61, lCmd: UInt16 = 55, rCmd: UInt16 = 54, caps: UInt16 = 57

    /// Modifiers: Left Cmd acts as Ctrl (Mac muscle memory: Cmd+C/V/A/Z…),
    /// Right Cmd is the Windows key, Option is Alt (right Option is AltGr).
    static let modifiers: [UInt16: Int] = [
        lShift: 0x2A, rShift: 0x36, lCtrl: 0x1D, rCtrl: 0x11D,
        lAlt: 0x38, rAlt: 0x138, lCmd: 0x1D, rCmd: 0x15C,
    ]
}

// MARK: - Callback plumbing

/// Box passed to C as `user`. The engine is reached through a weak reference
/// so late callbacks after teardown are harmless.
final class RDPCallbackBox: @unchecked Sendable {
    weak var engine: FreeRDPEngine?
    private let lock = NSLock()
    private var _alive = true
    private var pendingCert: DispatchSemaphore?
    var alive: Bool { lock.lock(); defer { lock.unlock() }; return _alive }

    func shutdown() {
        lock.lock(); _alive = false; let p = pendingCert; lock.unlock()
        p?.signal()
    }
    func setPending(_ s: DispatchSemaphore?) { lock.lock(); pendingCert = s; lock.unlock() }

    // Dirty-rect coalescing (worker thread -> main at <= 60 Hz).
    private var dirty: NSRect?
    private var flushScheduled = false
    func addDirty(_ r: NSRect) {
        lock.lock()
        dirty = dirty.map { $0.union(r) } ?? r
        let schedule = !flushScheduled
        flushScheduled = true
        lock.unlock()
        guard schedule else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self else { return }
            self.lock.lock(); let r = self.dirty; self.dirty = nil; self.flushScheduled = false; self.lock.unlock()
            if let r, self.alive { MainActor.assumeIsolated { self.engine?.surface.invalidateDesktop(r) } }
        }
    }
}

private func box(_ p: UnsafeMutableRawPointer?) -> RDPCallbackBox? {
    p.map { Unmanaged<RDPCallbackBox>.fromOpaque($0).takeUnretainedValue() }
}

// MARK: - Engine

@MainActor
final class FreeRDPEngine: RDPEngine {
    var isEmbedded: Bool { true }
    var view: NSView? { surface }
    let surface = RDPSurfaceView(frame: NSRect(x: 0, y: 0, width: 1024, height: 700))
    var onEvent: ((RDPEvent) -> Void)?

    private(set) var handle: OpaquePointer?
    private var cbox: RDPCallbackBox?
    private var fit = true
    private var resizeWork: DispatchWorkItem?
    private var clipTimer: Timer?
    private var lastPasteboardCount = -1
    private var redirectClipboard = false
    private var connected = false
    private static let stopQueue = DispatchQueue(label: "termdeck.rdp.stop")

    init() {
        surface.engine = self
        surface.onViewResize = { [weak self] size in self?.viewResized(size) }
    }

    func connect(_ session: Session, password: String?) throws {
        disconnect()
        let o = session.rdp
        fit = o.width <= 0 || o.height <= 0
        var w = o.width, h = o.height
        if fit {
            let b = surface.bounds.size
            w = Int(b.width); h = Int(b.height)
            if w < 640 || h < 480 { w = 1280; h = 800 }
        }
        w = max(200, w & ~1); h = max(200, h)
        surface.setDesktopSize(w, h)
        redirectClipboard = o.redirectClipboard

        let b = RDPCallbackBox(); b.engine = self; cbox = b
        let user = Unmanaged.passRetained(b).toOpaque()   // balanced in release below

        var cb = TDRdpCallbacks()
        cb.user = user
        cb.state = { u, state, msg in
            guard let b = box(u), b.alive else { return }
            let m = msg.map { String(cString: $0) }
            DispatchQueue.main.async {
                guard b.alive, let e = b.engine else { return }
                switch Int(state) {
                case Int(TD_STATE_CONNECTING): e.emit(.connecting)
                case Int(TD_STATE_CONNECTED): e.connected = true; e.emit(.connected)
                case Int(TD_STATE_DISCONNECTED): e.connected = false; e.emit(.ended(m))
                case Int(TD_STATE_AUTH_FAILED): e.connected = false; e.emit(.authFailed(m))
                default: e.connected = false; e.emit(.failed(m ?? "Connection failed"))
                }
            }
        }
        cb.frame = { u, x, y, w, h in
            guard let b = box(u), b.alive else { return }
            b.addDirty(NSRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h)))
        }
        cb.desktop_size = { u, w, h in
            guard let b = box(u), b.alive else { return }
            DispatchQueue.main.async {
                guard b.alive, let e = b.engine else { return }
                e.surface.setDesktopSize(Int(w), Int(h))
                e.emit(.desktopSize(Int(w), Int(h)))
            }
        }
        cb.certificate = { u, host, port, cn, subject, issuer, fp, changed in
            guard let b = box(u), b.alive else { return 0 }
            let info = RDPCertInfo(host: host.map { String(cString: $0) } ?? "", port: Int(port),
                                   commonName: cn.map { String(cString: $0) } ?? "",
                                   subject: subject.map { String(cString: $0) } ?? "",
                                   issuer: issuer.map { String(cString: $0) } ?? "",
                                   fingerprint: fp.map { String(cString: $0) } ?? "",
                                   changed: changed != 0)
            let sem = DispatchSemaphore(value: 0)
            let result = RDPResultBox()
            b.setPending(sem)
            DispatchQueue.main.async {
                if b.alive { result.value = RDPCertPrompt.ask(info) }
                sem.signal()
            }
            sem.wait()
            b.setPending(nil)
            return b.alive ? Int32(result.value) : 0
        }
        cb.clipboard_text = { u, text in
            guard let b = box(u), b.alive, let text else { return }
            let s = String(cString: text)
            DispatchQueue.main.async {
                guard b.alive, let e = b.engine else { return }
                let pb = NSPasteboard.general
                pb.clearContents(); pb.setString(s, forType: .string)
                e.lastPasteboardCount = pb.changeCount
            }
        }

        let configDir = FreeRDPEngine.configDir()
        let addin = FreeRDPEngine.addinPath()
        // The bridge copies every string, so temporary C copies are freed right after td_rdp_new.
        var owned: [UnsafeMutablePointer<CChar>?] = []
        func c(_ str: String) -> UnsafePointer<CChar>? {
            let p = strdup(str); owned.append(p); return UnsafePointer(p)
        }
        var cfg = TDRdpConfig()
        cfg.host = c(session.host); cfg.port = Int32(session.port)
        cfg.username = c(session.username); cfg.password = c(password ?? ""); cfg.domain = c(o.domain)
        cfg.width = Int32(w); cfg.height = Int32(h)
        cfg.dynamic_resize = fit ? 1 : 0
        cfg.redirect_drives = o.redirectDrives ? 1 : 0
        // Settings → Connection decides which folder (default ~/TermDeck Shared, never the home folder unless chosen).
        cfg.drive_name = c("Mac"); cfg.drive_path = c(AppSettings.shared.rdpSharePath)
        cfg.redirect_clipboard = o.redirectClipboard ? 1 : 0
        cfg.redirect_audio = o.redirectAudio ? 1 : 0
        cfg.config_dir = c(configDir)
        cfg.addin_path = addin.flatMap { c($0) }
        let created = td_rdp_new(&cfg, &cb)
        owned.forEach { free($0) }
        var ok = false
        if let r = created {
            handle = r
            ok = td_rdp_start(r) == 0
        }
        if !ok {
            if let h = handle { td_rdp_free(h); handle = nil }
            b.shutdown(); Unmanaged<RDPCallbackBox>.fromOpaque(user).release(); cbox = nil
            throw SFTPError.failed("Could not start the RDP client.")
        }
        // `user` stays retained until disconnect() releases it.
        retainedUser = user
        startClipboardWatch()
    }

    private var retainedUser: UnsafeMutableRawPointer?

    func disconnect() {
        clipTimer?.invalidate(); clipTimer = nil
        resizeWork?.cancel()
        connected = false
        surface.releaseAllKeys()
        guard let h = handle else { return }
        handle = nil
        cbox?.shutdown(); cbox = nil
        let user = retainedUser; retainedUser = nil
        let hp = UncheckedBox(h), up = UncheckedBox(user)
        // Join the worker off the main thread so a blocked connect can't freeze the UI.
        FreeRDPEngine.stopQueue.async {
            td_rdp_stop(hp.v); td_rdp_free(hp.v)
            if let u = up.v { Unmanaged<RDPCallbackBox>.fromOpaque(u).release() }
        }
        surface.clearDesktop()
    }

    private func emit(_ e: RDPEvent) { onEvent?(e) }

    // MARK: Input

    func mouse(_ flags: UInt16, x: Int, y: Int) { if let h = handle, connected { td_rdp_mouse(h, flags, Int32(x), Int32(y)) } }
    func key(_ scancode: Int, down: Bool) {
        guard let h = handle, connected else { return }
        td_rdp_key(h, Int32(scancode & 0xFF), (scancode & 0x100) != 0 ? 1 : 0, down ? 1 : 0)
    }
    func unicode(_ unit: UInt16, down: Bool) { if let h = handle, connected { td_rdp_unicode_key(h, unit, down ? 1 : 0) } }
    var isConnected: Bool { connected }

    func sendCtrlAltDel() {
        let seq = [0x1D, 0x38, 0x153]
        for k in seq { key(k, down: true) }
        for k in seq.reversed() { key(k, down: false) }
    }

    // MARK: Resize (display control channel)

    private func viewResized(_ size: NSSize) {
        guard fit, connected else { return }
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let h = self.handle, self.connected else { return }
            let w = max(200, Int(size.width) & ~1), ht = max(200, Int(size.height))
            td_rdp_resize(h, Int32(w), Int32(ht))
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    // MARK: Clipboard

    private func startClipboardWatch() {
        guard redirectClipboard else { return }
        lastPasteboardCount = -1
        clipTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollClipboard() }
        }
    }

    private func pollClipboard() {
        guard connected, let h = handle else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastPasteboardCount else { return }
        lastPasteboardCount = pb.changeCount
        if let s = pb.string(forType: .string) { td_rdp_set_clipboard(h, s) }
    }

    // MARK: Paths

    static func configDir() -> String {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TermDeck/freerdp", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    /// Channel plugins bundled inside the .app (nil when running from `swift run`).
    static func addinPath() -> String? {
        let p = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/freerdp-addins").path
        return FileManager.default.fileExists(atPath: p) ? p : nil
    }
}

final class RDPResultBox: @unchecked Sendable { var value = 0 }
struct UncheckedBox<T>: @unchecked Sendable { let v: T; init(_ v: T) { self.v = v } }

// MARK: - Certificate prompt

struct RDPCertInfo {
    var host: String, port: Int, commonName: String, subject: String, issuer: String, fingerprint: String
    var changed: Bool
}

enum RDPCertPrompt {
    /// 0 = reject, 1 = accept once, 2 = accept always. Main thread only.
    /// Headless probe only: answers without showing the alert.
    nonisolated(unsafe) static var probeAnswer: Int?

    /// FreeRDP hands over either a fingerprint or the whole PEM; show a SHA-256 of the certificate either way.
    static func fingerprint(_ raw: String) -> String {
        guard raw.contains("BEGIN CERTIFICATE") else { return raw }
        let b64 = raw.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: b64) else { return "(unreadable certificate)" }
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    @MainActor static func ask(_ c: RDPCertInfo) -> Int {
        if let a = probeAnswer { print("cert prompt: \(c.commonName) changed=\(c.changed) fp=\(c.fingerprint.prefix(40))"); return a }
        let a = NSAlert()
        a.alertStyle = c.changed ? .critical : .warning
        a.messageText = c.changed ? "The certificate for \(c.host) has CHANGED" : "Verify the certificate of \(c.host)"
        a.informativeText = """
        \(c.changed ? "This could mean someone is intercepting the connection, or the server was reinstalled.\n\n" : "The server's identity could not be verified automatically.\n\n")\
        Name: \(c.commonName)
        Subject: \(c.subject)
        Issuer: \(c.issuer)
        Fingerprint: \(Self.fingerprint(c.fingerprint))
        """
        if c.changed {
            // A changed certificate: Cancel is the default (Return), and it can't be trusted permanently from here.
            a.addButton(withTitle: "Cancel")
            a.addButton(withTitle: "Connect Once Anyway")
            return a.runModal() == .alertSecondButtonReturn ? 1 : 0
        }
        a.addButton(withTitle: "Accept Once")
        a.addButton(withTitle: "Always Accept")
        a.addButton(withTitle: "Cancel")
        switch a.runModal() {
        case .alertFirstButtonReturn: return 1
        case .alertSecondButtonReturn: return 2
        default: return 0
        }
    }
}

// MARK: - Surface view

@MainActor
final class RDPSurfaceView: NSView {
    weak var engine: FreeRDPEngine?
    var onViewResize: ((NSSize) -> Void)?
    private var dw = 0, dh = 0
    private var pressed: [UInt16: Int] = [:]      // key code -> scancode currently down
    private var scrollAccX = 0.0, scrollAccY = 0.0
    private var tracking: NSTrackingArea?
    private var buttonsDown: Set<Int> = []
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.drawsAsynchronously = true
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: geometry

    func setDesktopSize(_ w: Int, _ h: Int) {
        dw = w; dh = h
        needsDisplay = true
    }
    func clearDesktop() { dw = 0; dh = 0; needsDisplay = true }

    private func fitRect() -> (rect: NSRect, scale: CGFloat) {
        guard dw > 0, dh > 0 else { return (bounds, 1) }
        let s = min(bounds.width / CGFloat(dw), bounds.height / CGFloat(dh))
        let w = CGFloat(dw) * s, h = CGFloat(dh) * s
        return (NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h), s)
    }

    func invalidateDesktop(_ r: NSRect) {
        let (fr, s) = fitRect()
        let v = NSRect(x: fr.minX + r.minX * s - 1, y: fr.minY + r.minY * s - 1,
                       width: r.width * s + 2, height: r.height * s + 2)
        setNeedsDisplay(v)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onViewResize?(newSize)
    }

    // MARK: drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(dirtyRect)
        guard let h = engine?.handle else { return }
        td_rdp_lock(h)
        defer { td_rdp_unlock(h) }
        var w: Int32 = 0, ht: Int32 = 0, stride: Int32 = 0
        guard let p = td_rdp_buffer(h, &w, &ht, &stride), w > 0, ht > 0 else { return }
        guard let provider = CGDataProvider(dataInfo: nil, data: p, size: Int(stride) * Int(ht), releaseData: { _, _, _ in }),
              let img = CGImage(width: Int(w), height: Int(ht), bitsPerComponent: 8, bitsPerPixel: 32,
                                bytesPerRow: Int(stride), space: Self.colorSpace,
                                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return }
        let (fr, s) = fitRect()
        ctx.saveGState()
        ctx.clip(to: dirtyRect)
        ctx.interpolationQuality = abs(s - 1) < 0.001 ? .none : .medium
        ctx.translateBy(x: fr.minX, y: fr.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: fr.width, height: fr.height))
        ctx.restoreGState()
    }

    // MARK: mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t); tracking = t
    }

    private func desktopPoint(_ e: NSEvent) -> (Int, Int) {
        let p = convert(e.locationInWindow, from: nil)
        let (fr, s) = fitRect()
        let x = Int(((p.x - fr.minX) / s).rounded()), y = Int(((p.y - fr.minY) / s).rounded())
        return (min(max(0, x), max(0, dw - 1)), min(max(0, y), max(0, dh - 1)))
    }

    private func sendButton(_ e: NSEvent, button: Int, down: Bool) {
        let (x, y) = desktopPoint(e)
        let b: UInt16 = button == 0 ? 0x1000 : button == 1 ? 0x2000 : 0x4000
        engine?.mouse(b | (down ? 0x8000 : 0), x: x, y: y)
    }
    private func sendMove(_ e: NSEvent) { let (x, y) = desktopPoint(e); engine?.mouse(0x0800, x: x, y: y) }

    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); sendButton(e, button: 0, down: true) }
    override func mouseUp(with e: NSEvent) { sendButton(e, button: 0, down: false) }
    override func rightMouseDown(with e: NSEvent) { sendButton(e, button: 1, down: true) }
    override func rightMouseUp(with e: NSEvent) { sendButton(e, button: 1, down: false) }
    override func otherMouseDown(with e: NSEvent) { if e.buttonNumber == 2 { sendButton(e, button: 2, down: true) } }
    override func otherMouseUp(with e: NSEvent) { if e.buttonNumber == 2 { sendButton(e, button: 2, down: false) } }
    override func mouseMoved(with e: NSEvent) { sendMove(e) }
    override func mouseDragged(with e: NSEvent) { sendMove(e) }
    override func rightMouseDragged(with e: NSEvent) { sendMove(e) }
    override func otherMouseDragged(with e: NSEvent) { sendMove(e) }

    override func scrollWheel(with e: NSEvent) {
        let (x, y) = desktopPoint(e)
        let perNotch: Double = e.hasPreciseScrollingDeltas ? 12 : 1
        scrollAccY += Double(e.scrollingDeltaY) / perNotch
        scrollAccX -= Double(e.scrollingDeltaX) / perNotch   // RDP: positive = right
        func emit(_ acc: inout Double, horizontal: Bool) {
            let units = Int(acc * 120)
            guard abs(units) >= 24 else { return }
            let mag = min(abs(units), 255)
            var flags: UInt16 = horizontal ? 0x0400 : 0x0200
            if units < 0 { flags |= 0x0100; flags |= UInt16((0x100 - mag) & 0xFF) } else { flags |= UInt16(mag) }
            engine?.mouse(flags, x: x, y: y)
            acc -= Double(units < 0 ? -mag : mag) / 120
        }
        emit(&scrollAccY, horizontal: false)
        emit(&scrollAccX, horizontal: true)
    }

    // MARK: keyboard

    override func keyDown(with e: NSEvent) { handleKey(e, down: true) }
    override func keyUp(with e: NSEvent) { handleKey(e, down: false) }

    private func handleKey(_ e: NSEvent, down: Bool) {
        guard let engine, engine.isConnected else { return }
        let kc = e.keyCode
        if let sc = RDPKeyMap.table[kc] {
            if down { pressed[kc] = sc; engine.key(sc, down: true) }
            else if let sc = pressed.removeValue(forKey: kc) { engine.key(sc, down: false) }
        } else if let chars = e.characters, !chars.isEmpty {
            for u in chars.utf16 where u >= 0x20 {
                engine.unicode(u, down: true); engine.unicode(u, down: false)
            }
        }
    }

    override func flagsChanged(with e: NSEvent) {
        guard let engine, engine.isConnected else { return }
        let kc = e.keyCode
        if kc == RDPKeyMap.caps {
            engine.key(0x3A, down: true); engine.key(0x3A, down: false)
            return
        }
        guard let sc = RDPKeyMap.modifiers[kc] else { return }
        if let down = pressed[kc] { engine.key(down, down: false); pressed.removeValue(forKey: kc) }
        else { pressed[kc] = sc; engine.key(sc, down: true) }
    }

    /// Cmd shortcuts normally go to the menu bar. While connected we forward
    /// them to the remote PC as Ctrl+key, except for the app's own window/tab keys.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard let engine, engine.isConnected, window?.firstResponder === self else { return false }
        let f = e.modifierFlags
        guard f.contains(.command), !f.contains(.option) || !f.contains(.control) else { return false }
        let keep: Set<String> = ["q", "w", "t", "n", "h", "m", ",", "`", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "k", "d", "f"]
        let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
        if keep.contains(ch) && !(f.contains(.shift) && ["["].contains(ch)) { return false }
        if f.contains(.shift) && (ch == "b" || ch == "[" || ch == "]" || ch == "{" || ch == "}") { return false }
        if e.keyCode == 48 { return false }   // Cmd+Tab belongs to macOS
        guard let sc = RDPKeyMap.table[e.keyCode] else { return false }
        // AppKit does not deliver key-up for Cmd combos, so press and release here.
        engine.key(sc, down: true)
        engine.key(sc, down: false)
        return true
    }

    func releaseAllKeys() {
        guard let engine else { pressed.removeAll(); return }
        for (_, sc) in pressed { engine.key(sc, down: false) }
        pressed.removeAll()
    }

    override func resignFirstResponder() -> Bool { releaseAllKeys(); return super.resignFirstResponder() }
}
