import Carbon.HIToolbox
import Foundation

/// Everything you're likely to want to tweak lives here.
enum Config {

    /// The page the panel loads.
    static let homeURL = URL(string: "https://claude.ai/new")!

    /// Global shortcut that toggles the panel. Defaults to ⌃⇧Space, so it never collides
    /// with MenuGPT's ⌘⇧Space (Carbon hotkeys are first-come-first-served).
    ///
    /// `keyCode` values are virtual key codes from `Carbon.HIToolbox`
    /// (`kVK_Space`, `kVK_ANSI_J`, …). Modifiers are Carbon masks:
    /// `cmdKey`, `shiftKey`, `optionKey`, `controlKey` — combine with `|`.
    static let hotKeyCode = UInt32(kVK_Space)
    static let hotKeyModifiers = UInt32(controlKey | shiftKey)

    /// Human-readable form of the shortcut above, shown in the right-click menu.
    static let hotKeyDisplayName = "⌃⇧Space"

    /// Starts and stops listening without opening the panel first. Defaults to
    /// ⌃⇧L (MenuGPT owns ⌘⇧L).
    static let recordHotKeyCode = UInt32(kVK_ANSI_L)
    static let recordHotKeyModifiers = UInt32(controlKey | shiftKey)
    static let recordHotKeyDisplayName = "⌃⇧L"

    // MARK: - Listening

    /// Language for on-device transcription. Falls back to en-US if the current
    /// locale has no installed model.
    static let transcriptionLocale = Locale.current

    /// Prepended to the transcript so the model knows it's reading captured
    /// audio rather than being spoken to directly. Without this the model tends
    /// to answer the transcript's contents as if you had asked them.
    static let transcriptPrefix = """
        Below is a transcript of audio captured on my Mac (system audio and my \
        microphone, mixed, so it may contain more than one speaker and may have \
        transcription errors). Read it and respond helpfully — summarise the key \
        points, then answer anything directed at me.

        ---

        """

    /// Panel size on first launch. Afterwards the last size you resized to is
    /// restored from `UserDefaults`.
    static let defaultPanelSize = CGSize(width: 460, height: 640)
    static let minPanelSize = CGSize(width: 360, height: 420)

    /// Gap between the menu bar and the top of the panel.
    static let panelTopGap: CGFloat = 6

    /// Height of the panel's own control strip above the web view.
    static let toolbarHeight: CGFloat = 34

    /// WKWebView's stock user agent omits the `Version/… Safari/…` suffix, which
    /// reads as an embedded browser to bot detection and to some SSO providers.
    /// Presenting a complete Safari UA keeps claude.ai rendering its normal
    /// desktop experience.
    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    /// Hosts that stay inside the panel. Anything else opens in the default
    /// browser, so tapping a help-doc link doesn't strand you inside a 460pt
    /// window with no back button.
    ///
    /// Auth hosts must be included or sign-in dead-ends.
    static let internalHostSuffixes = [
        "claude.ai",
        "claude.com",
        "anthropic.com",
        "claudeusercontent.com",
        "accounts.google.com",
        "google.com",
        "gstatic.com",
        "login.microsoftonline.com",
        "live.com",
        "appleid.apple.com",
        "cloudflare.com",
        "challenges.cloudflare.com"
    ]

    /// How long `finish()` waits for the results sequence to terminate before
    /// giving up and returning whatever was recognised. The sequence never
    /// terminates when no audio reached the analyzer, so this is a hard bound on
    /// how long "transcribing" can last.
    static let transcriptDrainTimeout: TimeInterval = 15

    /// How long to wait for the user to answer a permission prompt before
    /// giving up. Generous, because a real person has to read and click — but
    /// bounded, because the prompt sometimes never appears at all.
    static let permissionPromptTimeout: TimeInterval = 90

    // MARK: - Screen watching

    /// Global shortcut to start/stop watching the screen. Control-Option-D
    /// (MenuGPT owns ⌃⌥S) rather than a ⌘⇧ combination on purpose: a global hotkey steals the key
    /// from whatever app is frontmost, and ⌘⇧S is Save As almost everywhere.
    static let watchHotKeyCode = UInt32(kVK_ANSI_D)
    static let watchHotKeyModifiers = UInt32(controlKey | optionKey)
    static let watchHotKeyDisplayName = "⌃⌥D"

    /// How often a screenshot is taken while watching.
    static let screenCaptureInterval: TimeInterval = 2

    /// How many frames are sent at the end, spread evenly across the session.
    static let screenFramesToSend = 4

    /// How long to wait for pasted screenshots to finish uploading before
    /// submitting, since the send button stays disabled until they do.
    static let attachmentUploadTimeout: TimeInterval = 45

    /// Prepended to a screen-watch message, so the model knows these frames are
    /// a time sequence rather than unrelated pictures.
    static let screenPrefix = """
        Below are screenshots taken from my Mac's screen, in order, over the last \
        few moments. Tell me what is happening, and flag anything that looks wrong \
        or worth my attention.

        """

    /// Whether a finished transcript or screenshot set is submitted automatically.
    ///
    /// Off by default. Transcription makes mistakes and captured frames may show
    /// more than you meant to share — and a message sent to a chat can't be
    /// unsent. Landing the text in the composer with the cursor ready costs one
    /// keystroke and keeps the last word yours.
    static let autoSend = false

    // MARK: - UserDefaults keys

    enum Keys {
        static let panelWidth = "panelWidth"
        static let panelHeight = "panelHeight"
    }
}
