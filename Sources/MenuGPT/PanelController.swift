import AppKit

/// Owns the floating panel and its show/hide behaviour.
///
/// The whole point of this app is that summoning it doesn't pull you out of
/// whatever you were doing. Three things make that work, and all three matter:
///
///  1. `.nonactivatingPanel` — the panel takes keyboard focus without activating
///     the app, so your editor stays the frontmost app and its window keeps its
///     active appearance.
///  2. `LSUIElement` in Info.plist — no Dock tile, no Cmd-Tab entry, nothing to
///     switch "to".
///  3. `.fullScreenAuxiliary` — the panel can appear over a full-screen app
///     instead of kicking you back to the desktop, which would be the most
///     jarring possible version of this.
@MainActor
final class PanelController {

    private let panel: Panel
    private let webViewController = WebViewController()

    private var clickAwayMonitor: Any?
    private var escapeMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var resizeObserver: NSObjectProtocol?

    /// Guards against the fade-out finishing after a new show() started.
    private var hideGeneration = 0

    var isVisible: Bool { panel.isVisible }

    init() {
        panel = Panel(
            contentRect: NSRect(origin: .zero, size: PanelController.savedSize()),
            styleMask: [.nonactivatingPanel, .titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        panel.contentViewController = webViewController

        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.worksWhenModal = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        panel.minSize = Config.minPanelSize

        // A visible title bar would waste 28pt and look nothing like a menu bar
        // popover, but `.titled` is what gives us system rounded corners and a
        // real window shadow — so keep the style and hide the chrome.
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.title = "ChatGPT"
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }

        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveSize() }
        }
    }

    // MARK: - Show / hide

    func toggle(relativeTo button: NSStatusBarButton?) {
        if isVisible {
            hide()
        } else {
            show(relativeTo: button)
        }
    }

    func show(relativeTo button: NSStatusBarButton?) {
        hideGeneration += 1

        position(relativeTo: button)

        panel.alphaValue = reduceMotion ? 1 : 0
        panel.makeKeyAndOrderFront(nil)
        webViewController.focusWebView()

        if !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                panel.animator().alphaValue = 1
            }
        }

        startDismissMonitors()
    }

    func hide() {
        guard isVisible else { return }

        stopDismissMonitors()
        saveSize()

        guard !reduceMotion else {
            panel.orderOut(nil)
            return
        }

        hideGeneration += 1
        let generation = hideGeneration

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.1
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.hideGeneration == generation else { return }
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
            }
        }
    }

    // MARK: - Menu actions

    func reload() {
        webViewController.reload()
    }

    func newChat() {
        webViewController.loadHome()
    }

    func openInBrowser() {
        webViewController.openInBrowser()
    }

    // MARK: - Recording passthrough

    var onRecordToggle: (() -> Void)? {
        get { webViewController.onRecordToggle }
        set { webViewController.onRecordToggle = newValue }
    }

    func updateRecordingState(_ state: RecordingController.State) {
        webViewController.updateRecordingState(state)
    }

    func deliver(_ text: String) async -> WebViewController.DeliveryResult {
        await webViewController.deliver(text)
    }

    func deliver(_ text: String, images: [Data]) async -> WebViewController.DeliveryResult {
        await webViewController.deliver(text, images: images)
    }

    var onWatchToggle: (() -> Void)? {
        get { webViewController.onWatchToggle }
        set { webViewController.onWatchToggle = newValue }
    }

    func updateWatchState(_ state: ScreenWatchController.State) {
        webViewController.updateWatchState(state)
    }

    // MARK: - Positioning

    /// Anchors the panel under the status item, centred on it and clamped to the
    /// screen so it never hangs off the right edge on a crowded menu bar.
    private func position(relativeTo button: NSStatusBarButton?) {
        let size = PanelController.savedSize()

        guard
            let button,
            let buttonWindow = button.window,
            let screen = buttonWindow.screen ?? NSScreen.main
        else {
            panel.setFrame(NSRect(origin: fallbackOrigin(for: size), size: size), display: false)
            return
        }

        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame

        var x = anchor.midX - size.width / 2
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)

        var y = anchor.minY - Config.panelTopGap - size.height
        var height = size.height
        if y < visible.minY + 8 {
            // Short screen: shrink rather than run off the bottom.
            height = max(Config.minPanelSize.height, anchor.minY - Config.panelTopGap - visible.minY - 8)
            y = anchor.minY - Config.panelTopGap - height
        }

        panel.setFrame(
            NSRect(x: x, y: y, width: size.width, height: height),
            display: false
        )
    }

    private func fallbackOrigin(for size: CGSize) -> CGPoint {
        let visible = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        return CGPoint(
            x: visible.midX - size.width / 2,
            y: visible.maxY - size.height - Config.panelTopGap
        )
    }

    // MARK: - Dismissal

    private func startDismissMonitors() {
        stopDismissMonitors()

        // Fires only for clicks that go to *other* apps, which is exactly the
        // click-away case. Mouse-only global monitors need no Accessibility
        // permission; keyboard ones would.
        clickAwayMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.webViewController.hasOpenPopups else { return }
                self.hide()
            }
        }

        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // `NSEvent` isn't Sendable, so the event can't cross an
            // `assumeIsolated` boundary — test it out here and only hop over for
            // the side effect.
            guard event.keyCode == 53 else { return event }  // Escape
            return MainActor.assumeIsolated { () -> Bool in
                // Escape inside a sign-in popup belongs to that popup.
                guard let self, !self.webViewController.hasOpenPopups else { return false }
                self.hide()
                return true
            } ? nil : event
        }

        // Catches keyboard-driven switches (Cmd-Tab, Spotlight) that never
        // produce a click.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Some windows take key status while genuinely belonging to us:
                // a file picker for ChatGPT's attach button, and OAuth popups.
                // Dismissing on those would pull the panel out from under a
                // flow the user is halfway through.
                guard NSApp.modalWindow == nil,
                      self.panel.attachedSheet == nil,
                      !self.webViewController.hasOpenPopups
                else { return }
                self.hide()
            }
        }
    }

    private func stopDismissMonitors() {
        if let clickAwayMonitor {
            NSEvent.removeMonitor(clickAwayMonitor)
            self.clickAwayMonitor = nil
        }
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
    }

    // MARK: - Size persistence

    private static func savedSize() -> CGSize {
        let defaults = UserDefaults.standard
        let width = defaults.double(forKey: Config.Keys.panelWidth)
        let height = defaults.double(forKey: Config.Keys.panelHeight)
        guard width >= Config.minPanelSize.width, height >= Config.minPanelSize.height else {
            return Config.defaultPanelSize
        }
        return CGSize(width: width, height: height)
    }

    private func saveSize() {
        let size = panel.frame.size
        UserDefaults.standard.set(size.width, forKey: Config.Keys.panelWidth)
        UserDefaults.standard.set(size.height, forKey: Config.Keys.panelHeight)
    }

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
}

// MARK: - Panel

/// `NSPanel` refuses key status by default for non-activating panels; we need it
/// so you can actually type into the page.
private final class Panel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
