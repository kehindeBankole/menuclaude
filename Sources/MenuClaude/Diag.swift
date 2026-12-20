import Foundation

/// Appends timestamped lines to `/tmp/menuclaude.log`.
///
/// `NSLog` from this app doesn't reliably surface in the unified log, which is
/// exactly when you need it: the listening pipeline spans an audio thread, an
/// actor and a web view, and "nothing happened" is the least informative possible
/// symptom. A plain file you can `tail -f` beats fighting `log stream`.
enum Diag {

    static let path = "/tmp/menuclaude.log"

    private static let lock = NSLock()
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    static func log(_ message: String) {
        let line = "\(formatter.string(from: Date()))  \(message)\n"

        lock.lock()
        defer { lock.unlock() }

        guard let data = line.data(using: .utf8) else { return }

        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}
