import AppKit
import Foundation

/// Drives one watch → select frames → deliver cycle.
///
/// Mirrors `RecordingController` and is deliberately independent of it: you can
/// watch the screen, listen, or do both at once, and neither can wedge the other.
@MainActor
final class ScreenWatchController {

    enum State: Equatable {
        case idle
        case preparing
        case watching(since: Date, frames: Int)
        case sending
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .idle, .failed: return false
            case .preparing, .watching, .sending: return true
            }
        }

        var isWatching: Bool {
            if case .watching = self { return true }
            return false
        }
    }

    private(set) var state: State = .idle {
        didSet {
            guard state != oldValue else { return }
            Diag.log("screen state → \(state)")
            onStateChange?(state)
        }
    }

    var onStateChange: ((State) -> Void)?

    /// Receives the selected frames as PNG data. Never called with an empty array.
    var onFrames: (([Data]) -> Void)?

    private var capture = ScreenCapture()
    private var startedAt: Date?
    private var frameTimer: Timer?

    // MARK: - Control

    func toggle() {
        switch state {
        case .idle, .failed:
            start()
        case .watching:
            stop()
        case .preparing, .sending:
            break
        }
    }

    func start() {
        guard !state.isBusy else { return }
        state = .preparing

        Task { [weak self] in
            guard let self else { return }
            do {
                // Fresh instance per session, for the same reason audio capture
                // gets one: stale Core Graphics/ScreenCaptureKit state after a
                // teardown is not worth debugging twice.
                self.capture = ScreenCapture()
                try await self.capture.start(interval: Config.screenCaptureInterval)

                let now = Date()
                self.startedAt = now
                self.state = .watching(since: now, frames: self.capture.frameCount)
                self.startFrameCountTimer()
            } catch {
                self.capture.reset()
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    func stop() {
        guard state.isWatching else { return }

        frameTimer?.invalidate()
        frameTimer = nil
        capture.stop()
        state = .sending

        let selected = capture.selectedFrames(limit: Config.screenFramesToSend)
        Diag.log("screen: stop — \(capture.frameCount) captured, sending \(selected.count)")
        capture.reset()

        guard !selected.isEmpty else {
            state = .failed("No screenshots were captured.")
            return
        }

        state = .idle
        onFrames?(selected)
    }

    func discard() {
        frameTimer?.invalidate()
        frameTimer = nil
        capture.reset()
        state = .idle
    }

    // MARK: - Live frame count

    /// Refreshes the menu bar so the frame count moves while watching — a static
    /// indicator gives no clue whether capture is actually still happening.
    private func startFrameCountTimer() {
        frameTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let startedAt = self.startedAt, self.state.isWatching else { return }
                self.state = .watching(since: startedAt, frames: self.capture.frameCount)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }
}
