import AppKit
import SwiftUI

/// Asks before a window with connected sessions is closed (red button, ⇧⌘W, Close Window),
/// the same way closing one tab or quitting does. SwiftUI owns the window's delegate, so this
/// sits in front of it: it answers `windowShouldClose(_:)` and forwards everything else.
struct WindowCloseGuard: NSViewRepresentable {
    let model: WindowModel

    func makeNSView(context: Context) -> NSView { GuardView(model: model) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class GuardView: NSView {
        weak var model: WindowModel?
        private var proxy: DelegateProxy?
        init(model: WindowModel) { self.model = model; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, proxy == nil || window.delegate !== proxy else { return }
            let p = DelegateProxy(inner: window.delegate, model: model)
            proxy = p
            window.delegate = p
        }
    }

    final class DelegateProxy: NSObject, NSWindowDelegate {
        weak var inner: NSWindowDelegate?
        weak var model: WindowModel?
        init(inner: NSWindowDelegate?, model: WindowModel?) { self.inner = inner; self.model = model }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if inner?.windowShouldClose?(sender) == false { return false }
            guard !AppDelegate.isTerminating, let model else { return true }
            return MainActor.assumeIsolated { WindowModel.confirmClosing(model.tabs, action: "Close this window") }
        }

        override func responds(to sel: Selector!) -> Bool {
            super.responds(to: sel) || (inner?.responds(to: sel) ?? false)
        }
        override func forwardingTarget(for sel: Selector!) -> Any? {
            (inner?.responds(to: sel) ?? false) ? inner : super.forwardingTarget(for: sel)
        }
    }
}
