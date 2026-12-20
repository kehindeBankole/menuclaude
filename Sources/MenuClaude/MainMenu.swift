import AppKit

/// Builds the app's main menu.
///
/// This looks pointless for an `LSUIElement` app — the menu bar is never drawn.
/// It isn't. `NSApplication` resolves key equivalents by walking the main menu,
/// so without an Edit menu here, ⌘C / ⌘V / ⌘A / ⌘Z simply do nothing inside the
/// web view. Pasting into Claude is table stakes, so the menu has to exist even
/// though nobody will ever see it.
@MainActor
enum MainMenu {

    static func install() {
        let mainMenu = NSMenu()
        mainMenu.addItem(appMenuItem())
        mainMenu.addItem(editMenuItem())
        mainMenu.addItem(chatMenuItem())
        NSApp.mainMenu = mainMenu
    }

    private static func appMenuItem() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu()
        menu.addItem(
            withTitle: "Quit MenuClaude",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        item.submenu = menu
        return item
    }

    private static func editMenuItem() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "Edit")

        menu.addItem(withTitle: "Undo", action: #selector(EditActions.undo(_:)), keyEquivalent: "z")
        menu.addItem(withTitle: "Redo", action: #selector(EditActions.redo(_:)), keyEquivalent: "Z")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Cut", action: #selector(EditActions.cut(_:)), keyEquivalent: "x")
        menu.addItem(withTitle: "Copy", action: #selector(EditActions.copy(_:)), keyEquivalent: "c")
        menu.addItem(withTitle: "Paste", action: #selector(EditActions.paste(_:)), keyEquivalent: "v")

        let pasteMatch = NSMenuItem(
            title: "Paste and Match Style",
            action: #selector(EditActions.pasteAsPlainText(_:)),
            keyEquivalent: "V"
        )
        pasteMatch.keyEquivalentModifierMask = [.command, .option, .shift]
        menu.addItem(pasteMatch)

        menu.addItem(.separator())
        menu.addItem(
            withTitle: "Select All",
            action: #selector(EditActions.selectAll(_:)),
            keyEquivalent: "a"
        )

        item.submenu = menu
        return item
    }

    /// Nil targets so these travel the responder chain and land on `AppDelegate`.
    private static func chatMenuItem() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "Chat")

        menu.addItem(withTitle: "New Chat", action: #selector(AppDelegate.newChat), keyEquivalent: "n")
        menu.addItem(withTitle: "Reload", action: #selector(AppDelegate.reloadPage), keyEquivalent: "r")
        menu.addItem(.separator())
        menu.addItem(
            withTitle: "Open in Browser",
            action: #selector(AppDelegate.openInBrowser),
            keyEquivalent: "B"
        )
        menu.addItem(.separator())
        menu.addItem(withTitle: "Close", action: #selector(AppDelegate.hidePanel), keyEquivalent: "w")

        item.submenu = menu
        return item
    }
}

/// Nothing implements this. It exists so `#selector` can name the standard
/// editing actions without a target: they dispatch by selector down the
/// responder chain, and `WKWebView` picks them up. Used by the Edit menu here
/// and by the image paste in `WebViewController`.
///
/// The alternative, `Selector(("copy:"))`, produces a compiler warning, and
/// `#selector(NSText.copy(_:))` collides with `NSObject.copy()`. `undo:` and
/// `redo:` aren't declared in any public header at all, so a stand-in protocol
/// is the only way to name all seven consistently.
@objc protocol EditActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
    func cut(_ sender: Any?)
    func copy(_ sender: Any?)
    func paste(_ sender: Any?)
    func pasteAsPlainText(_ sender: Any?)
    func selectAll(_ sender: Any?)
}
