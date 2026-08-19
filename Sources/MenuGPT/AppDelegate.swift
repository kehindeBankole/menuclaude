import AppKit
import WebKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var panelController: PanelController!
    private var hotKey: GlobalHotKey?
    private var recordHotKey: GlobalHotKey?

    private let recorder = RecordingController()
    private let watcher = ScreenWatchController()
    private var watchHotKey: GlobalHotKey?
    private var elapsedTimer: Timer?

    /// Keeps the right-click menu alive past `popUp` — see `showContextMenu()`.
    private var contextMenu: NSMenu?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Belt and braces: Info.plist's LSUIElement already does this, but
        // setting it here means the binary also behaves correctly when run
        // directly out of .build during development.
        NSApp.setActivationPolicy(.accessory)

        MainMenu.install()

        panelController = PanelController()
        buildStatusItem()
        registerHotKeys()
        wireRecorder()
    }

    /// Lets other tools drive listening:
    ///
    ///     osascript -e 'do shell script "..."'   # or Shortcuts, Raycast, etc.
    ///
    /// Posting `com.kehinde.menugpt.toggleRecording` toggles it. Also the only
    /// way to exercise the record path without a keyboard or a mouse, which is
    /// how the context-menu bug above got caught.
    static let toggleRecordingNotification = Notification.Name("com.kehinde.menugpt.toggleRecording")
    static let toggleWatchingNotification = Notification.Name("com.kehinde.menugpt.toggleWatching")

    private func wireRecorder() {
        panelController.onRecordToggle = { [weak self] in self?.recorder.toggle() }

        recorder.onStateChange = { [weak self] state in
            self?.recordingStateChanged(state)
        }

        recorder.onTranscript = { [weak self] text in
            self?.send(transcript: text)
        }

        panelController.onWatchToggle = { [weak self] in self?.watcher.toggle() }

        watcher.onStateChange = { [weak self] state in
            guard let self else { return }
            self.panelController.updateWatchState(state)
            self.updateStatusItem(for: self.recorder.state)
            if case .failed(let message) = state { Diag.log("screen failed: \(message)") }
        }

        watcher.onFrames = { [weak self] frames in
            self?.send(frames: frames)
        }

        DistributedNotificationCenter.default().addObserver(
            forName: Self.toggleRecordingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recorder.toggle() }
        }

        DistributedNotificationCenter.default().addObserver(
            forName: Self.toggleWatchingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.watcher.toggle() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Quitting mid-recording must close the speech session, not just drop the
    /// process. An abandoned `SpeechAnalyzer` outlives the app and wedges the
    /// next launch's first recording.
    func applicationWillTerminate(_ notification: Notification) {
        Diag.log("app: terminating — tearing down any recording")
        recorder.discard()
        watcher.discard()
    }

    /// Fires when the already-running app is opened again — Spotlight, `open -a
    /// MenuGPT`, or double-clicking the bundle. Without this, launching it a
    /// second time appears to do nothing at all.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        panelController.show(relativeTo: statusItem.button)
        return false
    }

    // MARK: - Status item

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        guard let button = statusItem.button else { return }

        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        let image = NSImage(
            systemSymbolName: "bubble.left.and.bubble.right",
            accessibilityDescription: "ChatGPT"
        )?.withSymbolConfiguration(config)
        image?.isTemplate = true
        button.image = image

        button.toolTip = "ChatGPT (\(Config.hotKeyDisplayName))"
        button.target = self
        button.action = #selector(statusItemClicked)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let isSecondaryClick =
            event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true

        if isSecondaryClick {
            showContextMenu()
        } else {
            togglePanel()
        }
    }

    private func showContextMenu() {
        // Opening the menu shouldn't leave a stale panel floating behind it.
        panelController.hide()

        guard let button = statusItem.button else { return }

        // Held in a property, not a local. `popUp` returns as soon as the menu is
        // dismissed, but AppKit delivers the chosen item's action *after* that —
        // a locally-scoped menu is deallocated first, taking its items with it,
        // and the action is silently never sent. That made every item in this
        // menu a no-op.
        let menu = buildContextMenu()
        contextMenu = menu

        menu.popUp(
            positioning: nil,
            at: NSPoint(x: 0, y: button.bounds.height + 4),
            in: button
        )
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()

        let open = NSMenuItem(title: "Open ChatGPT", action: #selector(togglePanel), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        if hotKey == nil {
            let warning = NSMenuItem(
                title: "Shortcut \(Config.hotKeyDisplayName) unavailable — in use by another app",
                action: nil,
                keyEquivalent: ""
            )
            warning.isEnabled = false
            menu.addItem(warning)
        }

        menu.addItem(.separator())

        let listen = NSMenuItem(
            title: recorder.state.isRecording
                ? "Stop Listening and Send"
                : "Start Listening",
            action: #selector(toggleRecording),
            keyEquivalent: ""
        )
        listen.target = self
        menu.addItem(listen)

        let watch = NSMenuItem(
            title: watcher.state.isWatching ? "Stop Watching and Send" : "Watch My Screen",
            action: #selector(toggleWatching),
            keyEquivalent: ""
        )
        watch.target = self
        menu.addItem(watch)

        if case .failed(let message) = watcher.state {
            let error = NSMenuItem(title: message, action: nil, keyEquivalent: "")
            error.isEnabled = false
            menu.addItem(error)
        }

        if case .recording = recorder.state {
            let discard = NSMenuItem(
                title: "Discard Recording",
                action: #selector(discardRecording),
                keyEquivalent: ""
            )
            discard.target = self
            menu.addItem(discard)
        }

        if case .failed(let message) = recorder.state {
            let error = NSMenuItem(title: message, action: nil, keyEquivalent: "")
            error.isEnabled = false
            menu.addItem(error)
        }

        menu.addItem(.separator())

        for (title, action) in [
            ("New Chat", #selector(newChat)),
            ("Reload", #selector(reloadPage)),
            ("Open in Browser", #selector(openInBrowser))
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let clear = NSMenuItem(
            title: "Sign Out and Clear Data…",
            action: #selector(clearSessionData),
            keyEquivalent: ""
        )
        clear.target = self
        menu.addItem(clear)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit MenuGPT", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        return menu
    }

    // MARK: - Hot key

    private func registerHotKeys() {
        hotKey = GlobalHotKey(
            keyCode: Config.hotKeyCode,
            modifiers: Config.hotKeyModifiers
        ) { [weak self] in
            self?.togglePanel()
        }

        watchHotKey = GlobalHotKey(
            keyCode: Config.watchHotKeyCode,
            modifiers: Config.watchHotKeyModifiers
        ) { [weak self] in
            self?.watcher.toggle()
        }

        recordHotKey = GlobalHotKey(
            keyCode: Config.recordHotKeyCode,
            modifiers: Config.recordHotKeyModifiers
        ) { [weak self] in
            self?.recorder.toggle()
        }

        // Not fatal — the menu bar icon still works, and the context menu
        // explains why a shortcut is dead.
        if hotKey == nil {
            NSLog("MenuGPT: could not register \(Config.hotKeyDisplayName); another app owns it.")
        }
        if recordHotKey == nil {
            NSLog("MenuGPT: could not register \(Config.recordHotKeyDisplayName); another app owns it.")
        }
    }

    // MARK: - Recording

    private func recordingStateChanged(_ state: RecordingController.State) {
        // Logged unconditionally: when listening "does nothing", the first thing
        // worth knowing is whether the state machine moved at all.
        Diag.log("state → \(state)")

        panelController.updateRecordingState(state)
        updateStatusItem(for: state)

        elapsedTimer?.invalidate()
        elapsedTimer = nil

        switch state {
        case .recording:
            // A recording indicator that doesn't move reads as a stuck icon, so
            // tick the elapsed time once a second.
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateStatusItem(for: self.recorder.state)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            elapsedTimer = timer

        case .failed(let message):
            NSLog("MenuGPT recording failed: \(message)")
            // Clear the error badge after a beat so the icon returns to normal.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard let self, case .failed = self.recorder.state else { return }
                self.updateStatusItem(for: .idle)
            }

        case .idle, .preparing, .transcribing:
            break
        }
    }

    /// Recording is visible from across the room: the icon turns into a filled
    /// red waveform and the menu bar shows a running timer. Anything quieter
    /// would be the wrong default for a thing that listens to your microphone.
    private func updateStatusItem(for state: RecordingController.State) {
        guard let button = statusItem.button else { return }

        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)

        switch state {
        case .idle:
            // Watching is shown here rather than in its own status item: two
            // icons for one app clutters the menu bar, and the two modes are
            // rarely on at once.
            if case .watching(let since, let frames) = watcher.state {
                button.image = NSImage(
                    systemSymbolName: "rectangle.dashed.badge.record",
                    accessibilityDescription: "Watching screen"
                )?.withSymbolConfiguration(config)
                button.image?.isTemplate = false
                button.contentTintColor = .systemRed
                button.title = " \(Self.elapsed(since: since)) · \(frames)"
            } else {
                button.image = NSImage(
                    systemSymbolName: "bubble.left.and.bubble.right",
                    accessibilityDescription: "ChatGPT"
                )?.withSymbolConfiguration(config)
                button.image?.isTemplate = true
                button.contentTintColor = nil
                button.title = ""
            }

        case .preparing(let message):
            button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: message)?
                .withSymbolConfiguration(config)
            button.image?.isTemplate = true
            button.contentTintColor = .secondaryLabelColor
            button.title = ""

        case .recording(let since):
            button.image = NSImage(
                systemSymbolName: "waveform.circle.fill",
                accessibilityDescription: "Listening"
            )?.withSymbolConfiguration(config)
            button.image?.isTemplate = false
            button.contentTintColor = .systemRed
            button.title = " " + Self.elapsed(since: since)

        case .transcribing:
            button.image = NSImage(
                systemSymbolName: "waveform.badge.magnifyingglass",
                accessibilityDescription: "Transcribing"
            )?.withSymbolConfiguration(config)
            button.image?.isTemplate = true
            button.contentTintColor = .secondaryLabelColor
            button.title = ""

        case .failed:
            button.image = NSImage(
                systemSymbolName: "exclamationmark.triangle.fill",
                accessibilityDescription: "Recording failed"
            )?.withSymbolConfiguration(config)
            button.image?.isTemplate = false
            button.contentTintColor = .systemOrange
            button.title = ""
        }

        statusItem.length = (state.isRecording || watcher.state.isWatching)
            ? NSStatusItem.variableLength
            : NSStatusItem.squareLength
    }

    private static func elapsed(since start: Date) -> String {
        let total = Int(Date().timeIntervalSince(start))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Delivers a finished transcript into the chat.
    private func send(transcript: String) {
        panelController.show(relativeTo: statusItem.button)

        Task { [weak self] in
            guard let self else { return }
            let body = Config.transcriptPrefix + transcript

            switch await self.panelController.deliver(body) {
            case .sent:
                Diag.log("delivery: sent")

            case .inserted:
                // Sitting in the composer, cursor ready. Deliberate — see
                // Config.autoSend.
                Diag.log("delivery: transcript ready to edit (auto-send off)")

            case .insertedNotSent(let reason):
                // The text is safely in the composer; the user just has to press
                // Enter. Worth saying so rather than looking like nothing
                // happened.
                Diag.log("delivery: inserted but NOT sent — \(reason)")

            case .failed(let message):
                self.reportDeliveryFailure(message, transcript: transcript)
            }
        }
    }

    /// If the transcript can't reach the composer at all, it must not evaporate —
    /// it may be the only record of a meeting. Put it on the clipboard and say so.
    private func reportDeliveryFailure(_ message: String, transcript: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcript, forType: .string)

        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Couldn't put the transcript into ChatGPT"
        alert.informativeText = message + "\n\nThe transcript has been copied to your clipboard instead."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: - Actions

    @objc private func togglePanel() {
        panelController.toggle(relativeTo: statusItem.button)
    }

    @objc func hidePanel() {
        panelController.hide()
    }

    @objc func newChat() {
        if !panelController.isVisible {
            panelController.show(relativeTo: statusItem.button)
        }
        panelController.newChat()
    }

    @objc func reloadPage() {
        panelController.reload()
    }

    @objc func openInBrowser() {
        panelController.openInBrowser()
    }

    @objc private func toggleRecording() {
        recorder.toggle()
    }

    @objc private func discardRecording() {
        recorder.discard()
    }

    @objc private func toggleWatching() {
        watcher.toggle()
    }

    /// Delivers captured screenshots into the chat.
    private func send(frames: [Data]) {
        panelController.show(relativeTo: statusItem.button)

        Task { [weak self] in
            guard let self else { return }
            switch await self.panelController.deliver(Config.screenPrefix, images: frames) {
            case .sent:
                Diag.log("delivery: screenshots sent")

            case .inserted:
                Diag.log("delivery: screenshots attached, prompt ready to edit (auto-send off)")
            case .insertedNotSent(let reason):
                Diag.log("delivery: screenshots attached but not sent — \(reason)")
            case .failed(let message):
                Diag.log("delivery: screenshots failed — \(message)")
                self.watcher.discard()
                NSApp.activate()
                let alert = NSAlert()
                alert.messageText = "Couldn't attach the screenshots"
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    @objc private func quit() {
        recorder.discard()
        watcher.discard()
        watchHotKey?.unregister()
        hotKey?.unregister()
        recordHotKey?.unregister()
        NSApp.terminate(nil)
    }

    /// Escape hatch for the two failure modes most likely to strand you: a stuck
    /// Cloudflare challenge, and a session the site won't let you sign out of
    /// from inside a web view.
    @objc private func clearSessionData() {
        NSApp.activate()

        let alert = NSAlert()
        alert.messageText = "Sign out and clear data?"
        alert.informativeText =
            "Removes cookies, caches and local storage for ChatGPT. "
            + "You'll need to sign in again next time you open the panel."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task {
            let store = WKWebsiteDataStore.default()
            let types = WKWebsiteDataStore.allWebsiteDataTypes()
            let records = await store.dataRecords(ofTypes: types)
            await store.removeData(ofTypes: types, for: records)
            panelController.newChat()
        }
    }
}
