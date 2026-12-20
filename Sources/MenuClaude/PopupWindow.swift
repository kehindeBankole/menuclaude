import AppKit
import WebKit

/// A real popup window for `window.open()`.
///
/// OAuth is the reason this exists. "Continue with Google" opens a popup that
/// sends the credential back to the page that opened it via `postMessage` on
/// `window.opener`. Returning `nil` from `createWebViewWith` — or loading the
/// auth URL in the main web view instead — severs that link: sign-in completes,
/// has nobody to report back to, and leaves a blank page.
///
/// The one rule that makes it work: the new web view **must** be built with the
/// `WKWebViewConfiguration` WebKit handed us, not a fresh one. That object is
/// what carries the opener relationship and the shared cookie store.
@MainActor
final class PopupWindow: NSObject {

    let webView: WKWebView

    private let panel: KeyablePanel
    private var urlObservation: NSKeyValueObservation?

    private static let defaultSize = CGSize(width: 520, height: 680)
    private static let minSize = CGSize(width: 400, height: 520)

    init(configuration: WKWebViewConfiguration, features: WKWindowFeatures, parent: NSWindow?) {
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = Config.userAgent

        let size = PopupWindow.size(from: features)
        panel = KeyablePanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )

        super.init()

        panel.contentView = webView
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.minSize = PopupWindow.minSize

        // Sits above the main panel, which is already at `.statusBar`.
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        // Unlike the main panel, this one keeps its title bar. Someone about to
        // type a password should be able to see which host is asking.
        panel.title = webView.url?.host() ?? "Signing in…"
        urlObservation = webView.observe(\.url) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                self?.panel.title = webView.url?.host() ?? "Signing in…"
            }
        }

        center(over: parent, size: size)
    }

    func show() {
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(webView)
    }

    func close() {
        urlObservation = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }

    /// True once the user has closed the window themselves, so the owner can
    /// drop its reference.
    var isClosed: Bool { !panel.isVisible }

    var window: NSWindow { panel }

    // MARK: - Geometry

    private static func size(from features: WKWindowFeatures) -> CGSize {
        let width = features.width?.doubleValue ?? defaultSize.width
        let height = features.height?.doubleValue ?? defaultSize.height
        return CGSize(
            width: max(minSize.width, min(width, 900)),
            height: max(minSize.height, min(height, 900))
        )
    }

    private func center(over parent: NSWindow?, size: CGSize) {
        let screen = parent?.screen ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            panel.center()
            return
        }
        panel.setFrame(
            NSRect(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2,
                width: size.width,
                height: size.height
            ),
            display: false
        )
    }
}
