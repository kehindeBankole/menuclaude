import AppKit
import WebKit

/// Hosts the web view plus a slim control strip.
///
/// The strip exists because a menu bar panel has no window chrome to hang
/// controls off, and a web view with no way to reload or escape to a real
/// browser is a dead end the first time something fails to load.
@MainActor
final class WebViewController: NSViewController {

    private(set) var webView: WKWebView!

    private var toolbar: ToolbarView!
    private var recordButton: NSButton!
    private var watchButton: NSButton!
    private var progressBar: NSView!
    private var progressWidth: NSLayoutConstraint!
    private var errorOverlay: ErrorOverlayView!

    private var progressObservation: NSKeyValueObservation?
    private var loadingObservation: NSKeyValueObservation?

    /// Open `window.open()` windows, almost always a sign-in flow.
    fileprivate var popups: [PopupWindow] = []

    /// The panel must not dismiss itself out from under an open sign-in window.
    var hasOpenPopups: Bool {
        popups.removeAll { $0.isClosed }
        return !popups.isEmpty
    }

    // MARK: - Lifecycle

    override func loadView() {
        view = NSView()
        view.wantsLayer = true

        buildWebView()
        buildToolbar()
        buildErrorOverlay()
        layout()
        observeLoading()

        loadHome()
    }

    // MARK: - Public API

    func loadHome() {
        errorOverlay.isHidden = true
        webView.load(URLRequest(url: Config.homeURL))
    }

    func reload() {
        errorOverlay.isHidden = true
        // A plain `reload()` on a failed provisional navigation has nothing to
        // reload, so fall back to the home URL.
        if webView.url == nil {
            loadHome()
        } else {
            webView.reload()
        }
    }

    func openInBrowser() {
        NSWorkspace.shared.open(webView.url ?? Config.homeURL)
    }

    /// Moves keyboard focus into the page so you can start typing the moment the
    /// panel appears.
    func focusWebView() {
        view.window?.makeFirstResponder(webView)
    }

    // MARK: - Delivering a transcript

    enum DeliveryResult {
        case sent
        /// Placed in the composer and left there on purpose, for you to edit and
        /// send yourself.
        case inserted
        /// Text is sitting in the composer but the send button couldn't be
        /// clicked. Nothing is lost — press Enter.
        case insertedNotSent(String)
        case failed(String)
    }

    /// Attaches images to the composer, then sends them with `text`.
    ///
    /// Images go via the pasteboard and `NSResponder.paste(_:)` — the same route
    /// as pressing ⌘V with a screenshot on the clipboard, which Claude already
    /// handles. Building a synthetic `DataTransfer` in JavaScript would be more
    /// direct but is exactly the kind of thing that breaks on a site update.
    func deliver(_ text: String, images: [Data], send: Bool = Config.autoSend) async -> DeliveryResult {
        guard !images.isEmpty else { return await deliver(text, send: send) }

        await focusComposer()

        for (index, png) in images.enumerated() {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setData(png, forType: .png)

            // `paste:` is a responder-chain action, not a WKWebView method, so
            // it has to be dispatched to the focused web view rather than called.
            view.window?.makeFirstResponder(webView)
            NSApp.sendAction(#selector(EditActions.paste(_:)), to: nil, from: nil)
            Diag.log("delivery: pasted image \(index + 1)/\(images.count)")

            // Each attachment has to upload before the next paste, and before the
            // send button will enable.
            try? await Task.sleep(for: .milliseconds(1200))
        }

        // Wait for uploads to settle. Needed even when we aren't sending: an
        // attachment still uploading can be dropped if you hit Enter too early.
        await waitForSendEnabled(timeout: Config.attachmentUploadTimeout)

        return await deliver(text, send: send)
    }

    private func focusComposer() async {
        let js = """
            (function () {
              const editor = document.querySelector('div.ProseMirror[contenteditable="true"]')
                || document.querySelector('div[contenteditable="true"]');
              if (editor) { editor.focus(); return 'ok'; }
              return 'no-composer';
            })();
            """
        _ = try? await webView.evaluateJavaScript(js)
    }

    /// Drops the caret after the inserted text and scrolls it into view, so the
    /// composer is immediately typeable rather than needing a click first.
    private func placeCaretAtEnd() async {
        let js = """
            (function () {
              const editor = document.querySelector('div.ProseMirror[contenteditable="true"]')
                || document.querySelector('div[contenteditable="true"]')
                || document.querySelector('form textarea');
              if (!editor) { return 'no-composer'; }
              editor.focus();
              if (editor.tagName === 'TEXTAREA') {
                editor.selectionStart = editor.selectionEnd = editor.value.length;
              } else {
                const range = document.createRange();
                range.selectNodeContents(editor);
                range.collapse(false);
                const selection = window.getSelection();
                selection.removeAllRanges();
                selection.addRange(range);
              }
              editor.scrollTop = editor.scrollHeight;
              return 'ok';
            })();
            """
        _ = try? await webView.evaluateJavaScript(js)
    }

    /// Polls until the send button is enabled, or the deadline passes.
    private func waitForSendEnabled(timeout: TimeInterval) async {
        let js = """
            (function () {
              const button = document.querySelector('button[aria-label="Send message"]')
                || document.querySelector('button[aria-label="Send Message"]')
                || Array.from(document.querySelectorAll('fieldset button, form button')).find(function (b) {
                     const label = (b.getAttribute('aria-label') || '').toLowerCase();
                     return label.startsWith('send');
                   });
              if (!button) { return 'no-button'; }
              return button.disabled ? 'disabled' : 'ready';
            })();
            """

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let state = (try? await webView.evaluateJavaScript(js)) as? String
            if state == "ready" { return }
            try? await Task.sleep(for: .milliseconds(400))
        }
        Diag.log("delivery: send button never became enabled within \(Int(timeout))s")
    }

    /// Types `text` into Claude's composer and submits it.
    ///
    /// This drives someone else's DOM, so it is the most fragile part of the app
    /// by a wide margin — if Claude restructures its composer, this is what
    /// breaks. It's built to fail soft: insertion and submission are separate
    /// steps, so a failure to *send* still leaves the text in the box for you to
    /// submit by hand.
    func deliver(_ text: String, send: Bool = Config.autoSend) async -> DeliveryResult {
        let payload = Self.javaScriptLiteral(text)

        // ProseMirror (Claude's composer, like ChatGPT's) tracks its own document model.
        // Assigning textContent updates the DOM but leaves that model empty, so
        // the send button stays disabled. execCommand emits the real
        // beforeinput/input events the editor is listening for.
        let insert = """
            (function (text) {
              const editor = document.querySelector('div.ProseMirror[contenteditable="true"]')
                || document.querySelector('div[contenteditable="true"]')
                || document.querySelector('form textarea');
              if (!editor) { return 'no-composer'; }
              editor.focus();
              if (editor.tagName === 'TEXTAREA') {
                const setter = Object.getOwnPropertyDescriptor(
                  HTMLTextAreaElement.prototype, 'value').set;
                setter.call(editor, text);
                editor.dispatchEvent(new Event('input', { bubbles: true }));
                return 'ok';
              }
              const range = document.createRange();
              range.selectNodeContents(editor);
              const selection = window.getSelection();
              selection.removeAllRanges();
              selection.addRange(range);
              return document.execCommand('insertText', false, text)
                ? 'ok' : 'insert-rejected';
            })(\(payload));
            """

        do {
            let outcome = try await webView.evaluateJavaScript(insert) as? String ?? "unknown"
            guard outcome == "ok" else {
                return .failed("Couldn't reach Claude's composer (\(outcome)).")
            }
        } catch {
            return .failed(error.localizedDescription)
        }

        // React needs a beat to notice the input and enable the send button.
        try? await Task.sleep(for: .milliseconds(400))

        guard send else {
            await placeCaretAtEnd()
            focusWebView()
            return .inserted
        }

        let sendScript = """
            (function () {
              const button = document.querySelector('button[aria-label="Send message"]')
                || document.querySelector('button[aria-label="Send Message"]')
                || Array.from(document.querySelectorAll('fieldset button, form button')).find(function (b) {
                     const label = (b.getAttribute('aria-label') || '').toLowerCase();
                     return label.startsWith('send');
                   });
              if (!button) { return 'no-button'; }
              if (button.disabled) { return 'disabled'; }
              button.click();
              return 'sent';
            })();
            """

        do {
            let outcome = try await webView.evaluateJavaScript(sendScript) as? String ?? "unknown"
            return outcome == "sent" ? .sent : .insertedNotSent(outcome)
        } catch {
            return .insertedNotSent(error.localizedDescription)
        }
    }

    /// Escapes a Swift string into a JavaScript string literal, quotes included.
    /// Transcripts contain newlines and quotes, so naive interpolation would
    /// produce a syntax error at best.
    private static func javaScriptLiteral(_ text: String) -> String {
        guard
            let data = try? JSONSerialization.data(withJSONObject: [text]),
            let array = String(data: data, encoding: .utf8)
        else { return "\"\"" }
        return String(array.dropFirst().dropLast())
    }

    // MARK: - Screen watch button

    var onWatchToggle: (() -> Void)?

    func updateWatchState(_ state: ScreenWatchController.State) {
        let symbol: String
        let tooltip: String

        switch state {
        case .idle, .failed:
            symbol = "rectangle.dashed.badge.record"
            tooltip = "Watch my screen (\(Config.watchHotKeyDisplayName))"
        case .preparing:
            symbol = "rectangle.dashed"
            tooltip = "Starting…"
        case .watching(_, let frames):
            symbol = "stop.circle.fill"
            tooltip = "Stop watching and send (\(frames) frame\(frames == 1 ? "" : "s"))"
        case .sending:
            symbol = "photo.badge.arrow.down"
            tooltip = "Sending screenshots…"
        }

        watchButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        watchButton.contentTintColor = state.isWatching ? .systemRed : nil
        watchButton.toolTip = tooltip
        watchButton.setAccessibilityLabel(tooltip)
    }

    // MARK: - Recording button

    var onRecordToggle: (() -> Void)?

    func updateRecordingState(_ state: RecordingController.State) {
        let symbol: String
        let tooltip: String

        switch state {
        case .idle, .failed:
            symbol = "waveform"
            tooltip = "Start listening (\(Config.recordHotKeyDisplayName))"
        case .preparing:
            symbol = "waveform.badge.exclamationmark"
            tooltip = "Starting…"
        case .recording:
            symbol = "stop.circle.fill"
            tooltip = "Stop listening and send to Claude"
        case .transcribing:
            symbol = "waveform.badge.magnifyingglass"
            tooltip = "Transcribing…"
        }

        recordButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        recordButton.contentTintColor = state.isRecording ? .systemRed : nil
        recordButton.toolTip = tooltip
        recordButton.setAccessibilityLabel(tooltip)
    }

    // MARK: - Construction

    private func buildWebView() {
        let config = WKWebViewConfiguration()

        // `.default()` is the persistent store — cookies and local storage land
        // in the app's container and survive relaunch, so you sign in once.
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = Config.userAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Matches the page's own background so there's no white flash on the
        // first frame after the panel fades in.
        webView.underPageBackgroundColor = .textBackgroundColor
        // Right-click → Inspect Element. The only way to see what a site is
        // actually doing when a login flow fails silently.
        webView.isInspectable = true
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
    }

    private func buildToolbar() {
        toolbar = ToolbarView()
        toolbar.material = .headerView
        toolbar.blendingMode = .withinWindow
        toolbar.state = .active
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toolbar)

        let newChat = iconButton("plus.bubble", tooltip: "New chat", action: #selector(newChatClicked))
        let reloadButton = iconButton("arrow.clockwise", tooltip: "Reload", action: #selector(reloadClicked))
        let browserButton = iconButton(
            "arrow.up.forward.app",
            tooltip: "Open in browser",
            action: #selector(openInBrowserClicked)
        )

        recordButton = iconButton(
            "waveform",
            tooltip: "Start listening (\(Config.recordHotKeyDisplayName))",
            action: #selector(recordClicked)
        )

        watchButton = iconButton(
            "rectangle.dashed.badge.record",
            tooltip: "Watch my screen (\(Config.watchHotKeyDisplayName))",
            action: #selector(watchClicked)
        )

        let leading = NSStackView(views: [newChat, reloadButton, recordButton, watchButton])
        leading.spacing = 2
        leading.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(leading)

        browserButton.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(browserButton)

        progressBar = NSView()
        progressBar.wantsLayer = true
        progressBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        progressBar.alphaValue = 0
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(progressBar)

        progressWidth = progressBar.widthAnchor.constraint(equalToConstant: 0)

        NSLayoutConstraint.activate([
            leading.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 8),
            leading.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            browserButton.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -8),
            browserButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            progressBar.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            progressBar.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 2),
            progressWidth
        ])
    }

    private func buildErrorOverlay() {
        errorOverlay = ErrorOverlayView { [weak self] in self?.reload() }
        errorOverlay.translatesAutoresizingMaskIntoConstraints = false
        errorOverlay.isHidden = true
        view.addSubview(errorOverlay)
    }

    private func layout() {
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: view.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: Config.toolbarHeight),

            webView.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            errorOverlay.topAnchor.constraint(equalTo: webView.topAnchor),
            errorOverlay.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            errorOverlay.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            errorOverlay.bottomAnchor.constraint(equalTo: webView.bottomAnchor)
        ])
    }

    private func iconButton(_ symbol: String, tooltip: String, action: Selector) -> NSButton {
        let button = NSButton()
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.imageScaling = .scaleProportionallyDown
        button.bezelStyle = .accessoryBar
        button.isBordered = false
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.setAccessibilityLabel(tooltip)
        return button
    }

    // MARK: - Loading progress

    private func observeLoading() {
        progressObservation = webView.observe(\.estimatedProgress) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                self?.updateProgress(webView.estimatedProgress, isLoading: webView.isLoading)
            }
        }
        loadingObservation = webView.observe(\.isLoading) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                self?.updateProgress(webView.estimatedProgress, isLoading: webView.isLoading)
            }
        }
    }

    private func updateProgress(_ progress: Double, isLoading: Bool) {
        progressWidth.constant = toolbar.bounds.width * progress
        let shouldShow = isLoading && progress < 1
        if progressBar.alphaValue != (shouldShow ? 1 : 0) {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                progressBar.animator().alphaValue = shouldShow ? 1 : 0
            }
        }
        if !isLoading {
            progressWidth.constant = 0
        }
    }

    // MARK: - Actions

    @objc private func newChatClicked() {
        loadHome()
    }

    @objc private func reloadClicked() {
        reload()
    }

    @objc private func openInBrowserClicked() {
        openInBrowser()
    }

    @objc private func recordClicked() {
        onRecordToggle?()
    }

    @objc private func watchClicked() {
        onWatchToggle?()
    }

    // MARK: - Link routing

    private func isInternal(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else {
            // about:, blob:, data: and friends belong to the page.
            return true
        }
        return Config.internalHostSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

// MARK: - WKNavigationDelegate

extension WebViewController: WKNavigationDelegate {

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }

        // Only intercept deliberate link clicks. Redirects, form posts and
        // subresource loads stay in the page — intercepting those would break
        // sign-in flows that bounce through several hosts.
        if navigationAction.navigationType == .linkActivated, !isInternal(url) {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }

        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        // Popups share this delegate; only the main web view owns the overlay.
        guard webView === self.webView else { return }
        show(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        show(error)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        errorOverlay.isHidden = true
    }

    private func show(_ error: Error) {
        // A cancelled load is usually us redirecting a link to the browser, or
        // the page superseding its own request. Not worth an error screen.
        let nsError = error as NSError
        guard !(nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) else { return }

        errorOverlay.message = error.localizedDescription
        errorOverlay.isHidden = false
    }
}

// MARK: - WKUIDelegate

extension WebViewController: WKUIDelegate {

    /// `target="_blank"` links have no window to open into. Keep in-scope URLs in
    /// the panel and send everything else to the browser.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // A popup to somewhere unrelated is a link dressed up as a window; send
        // it to the real browser.
        if let url = navigationAction.request.url, !isInternal(url) {
            NSWorkspace.shared.open(url)
            return nil
        }

        let popup = PopupWindow(
            configuration: configuration,
            features: windowFeatures,
            parent: view.window
        )
        popup.webView.navigationDelegate = self
        popup.webView.uiDelegate = self
        popups.append(popup)

        // WebKit loads the request into the returned web view itself — don't
        // call load() here or the request fires twice.
        popup.show()
        return popup.webView
    }

    /// Sent when the popup calls `window.close()`, which is how OAuth flows
    /// signal they're finished.
    func webViewDidClose(_ webView: WKWebView) {
        closePopup(hosting: webView)
    }

    private func closePopup(hosting webView: WKWebView) {
        guard let index = popups.firstIndex(where: { $0.webView === webView }) else { return }
        popups[index].close()
        popups.remove(at: index)
    }
}

// MARK: - Subviews

/// Drags anywhere on the strip move the panel. Buttons still get their clicks —
/// they hit-test first.
private final class ToolbarView: NSVisualEffectView {
    override var mouseDownCanMoveWindow: Bool { true }
}

private final class ErrorOverlayView: NSView {

    var message: String = "" {
        didSet { detailLabel.stringValue = message }
    }

    private let detailLabel = NSTextField(labelWithString: "")
    private let retry: () -> Void

    init(retry: @escaping () -> Void) {
        self.retry = retry
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        let title = NSTextField(labelWithString: "Couldn’t load Claude")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.alignment = .center

        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .center
        detailLabel.maximumNumberOfLines = 4
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.preferredMaxLayoutWidth = 280

        let button = NSButton(title: "Try Again", target: self, action: #selector(retryClicked))
        button.bezelStyle = .rounded
        button.keyEquivalent = "\r"

        let stack = NSStackView(views: [title, detailLabel, button])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func retryClicked() {
        retry()
    }
}
