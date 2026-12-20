import AppKit

// No @main / NSApplicationMain: this app has no storyboard and no nib, so the
// entry point is explicit.
let application = NSApplication.shared

if let index = CommandLine.arguments.firstIndex(of: "--self-test") {
    // Diagnostic path — see SelfTest.swift.
    let seconds = CommandLine.arguments.count > index + 1
        ? Double(CommandLine.arguments[index + 1]) ?? 8
        : 8
    let selfTest = SelfTestDelegate(duration: seconds)
    application.delegate = selfTest
    application.run()
} else {
    let appDelegate = AppDelegate()
    application.delegate = appDelegate
    application.run()
}
