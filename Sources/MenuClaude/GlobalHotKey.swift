import Carbon.HIToolbox
import Foundation

/// A process-wide keyboard shortcut, registered through Carbon's
/// `RegisterEventHotKey`.
///
/// Carbon is the right tool here despite its age: it is the only hotkey API that
/// works without the Accessibility permission. The modern alternative,
/// `CGEvent.tapCreate`, needs the user to grant Input Monitoring in System
/// Settings — a lot of friction for one shortcut, and it makes the app look like
/// a keylogger to anyone reading the permission prompt.
@MainActor
final class GlobalHotKey {

    /// Four-char code identifying our hotkeys ('MCLD').
    private static let signature = OSType(0x4D43_4C44)

    private static var handlers: [UInt32: () -> Void] = [:]
    private static var nextID: UInt32 = 1
    private static var sharedEventHandler: EventHandlerRef?

    private var hotKeyRef: EventHotKeyRef?
    private let id: UInt32

    /// Registers the shortcut. Returns `nil` if another app already owns it —
    /// Carbon hotkeys are first-come-first-served system wide.
    init?(keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
        Self.installSharedEventHandlerIfNeeded()

        id = Self.nextID
        Self.nextID += 1

        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            EventHotKeyID(signature: Self.signature, id: id),
            GetEventDispatcherTarget(),
            0,
            &ref
        )

        guard status == noErr, let ref else { return nil }

        hotKeyRef = ref
        Self.handlers[id] = handler
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        Self.handlers[id] = nil
    }

    // MARK: - Dispatch

    /// Called from the Carbon callback below, which runs on the main thread.
    fileprivate static func fire(id: UInt32) {
        handlers[id]?()
    }

    private static func installSharedEventHandlerIfNeeded() {
        guard sharedEventHandler == nil else { return }

        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        InstallEventHandler(
            GetEventDispatcherTarget(),
            menuClaudeHotKeyCallback,
            1,
            &spec,
            nil,
            &sharedEventHandler
        )
    }
}

/// Must be a free function so it can be bridged to a C function pointer.
private func menuClaudeHotKeyCallback(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr else { return status }

    // Carbon dispatches hotkey events on the main run loop, so main-actor state
    // is safe to touch here.
    MainActor.assumeIsolated {
        GlobalHotKey.fire(id: hotKeyID.id)
    }

    return noErr
}
