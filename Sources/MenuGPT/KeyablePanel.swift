import AppKit

/// An `NSPanel` that accepts key status.
///
/// Non-activating panels refuse to become key by default, which would make them
/// unable to accept typing — fatal for both a chat box and a password field.
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
