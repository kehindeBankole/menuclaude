import AVFoundation
import AppKit
import Foundation

/// Drives one record → transcribe → deliver cycle.
///
/// Owned by `AppDelegate` rather than the panel, deliberately: recording has to
/// survive the panel being dismissed. You start a recording, put the panel away,
/// carry on with the meeting, and hit stop later.
@MainActor
final class RecordingController {

    enum State: Equatable {
        case idle
        /// Permission prompts and the first-run model download live here.
        case preparing(String)
        case recording(since: Date)
        case transcribing
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .idle, .failed: return false
            case .preparing, .recording, .transcribing: return true
            }
        }

        var isRecording: Bool {
            if case .recording = self { return true }
            return false
        }
    }

    private(set) var state: State = .idle {
        didSet {
            guard state != oldValue else { return }
            onStateChange?(state)
        }
    }

    /// Fires on every state transition — the menu bar icon rides on this.
    var onStateChange: ((State) -> Void)?

    /// Receives the finished transcript. Never called with empty text.
    var onTranscript: ((String) -> Void)?

    /// Counts what actually reached the analyzer. "Nothing was transcribed" has
    /// two very different causes — no audio captured, or audio captured with no
    /// speech in it — and only this tells them apart.
    private final class BufferCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var buffers = 0
        private var frames = 0

        func record(_ buffer: AVAudioPCMBuffer) {
            lock.lock()
            buffers += 1
            frames += Int(buffer.frameLength)
            lock.unlock()
        }

        var summary: String {
            lock.lock(); defer { lock.unlock() }
            return "\(buffers) buffers / \(frames) frames"
        }

        var isEmpty: Bool {
            lock.lock(); defer { lock.unlock() }
            return buffers == 0
        }
    }

    /// Rebuilt for every recording, never reused.
    ///
    /// Tearing down a process tap and aggregate device and immediately building
    /// new ones on the same object yields a device that reports the right format
    /// and then delivers zero buffers — the first recording works, every one
    /// after it silently captures nothing. A fresh instance per recording avoids
    /// the stale Core Audio state entirely.
    private var capture = AudioCapture()
    private var transcriber: Transcriber?
    private var startTask: Task<Void, Never>?
    private var counter: BufferCounter?

    // MARK: - Control

    func toggle() {
        switch state {
        case .idle, .failed:
            start()
        case .recording:
            stop()
        case .preparing, .transcribing:
            // Mid-transition; ignore rather than tangle the state machine.
            break
        }
    }

    func start() {
        guard !state.isBusy else { return }

        systemAudioUnavailable = false
        state = .preparing("Starting…")
        startTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.beginCapture()
            } catch {
                self.capture.stop()
                self.transcriber = nil
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    func stop() {
        guard state.isRecording, let transcriber else { return }

        Diag.log("recorder: stop() — captured \(counter?.summary ?? "no counter")")
        let capturedNothing = counter?.isEmpty ?? false
        capture.stop()
        state = .transcribing

        Task { [weak self] in
            guard let self else { return }
            do {
                let text = try await transcriber.finish()
                Diag.log("recorder: transcript \(text.count) chars")
                self.transcriber = nil

                guard !text.isEmpty else {
                    // Distinguish the two causes — they need different fixes.
                    self.state = .failed(
                        capturedNothing
                            ? "No audio was captured. Check System Settings → Privacy & Security → Audio Recording."
                            : "Nothing was said, or the audio was silent."
                    )
                    return
                }

                self.state = .idle
                self.onTranscript?(text)
            } catch {
                self.transcriber = nil
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    /// Abandons a recording without transcribing it.
    func discard() {
        startTask?.cancel()
        capture.stop()

        if let transcriber {
            self.transcriber = nil
            Task { await transcriber.cancel() }
        }

        state = .idle
    }

    // MARK: - Start sequence

    private func beginCapture() async throws {
        Diag.log("begin: checking microphone access (status=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue))")
        guard await requestMicrophoneAccess() else {
            state = .failed("Microphone access not granted. Open System Settings → Privacy & Security → Microphone and enable MenuClaude.")
            return
        }

        Diag.log("begin: microphone ok, creating transcriber")
        let transcriber = Transcriber()
        self.transcriber = transcriber

        let session = try await transcriber.start(locale: Config.transcriptionLocale) { message in
            Task { @MainActor [weak self] in
                guard let self, self.state.isBusy, !self.state.isRecording else { return }
                self.state = .preparing(message)
            }
        }

        try Task.checkCancellation()

        // The sink hops straight from the audio thread into the analyzer's
        // stream — no main-actor round trip in the realtime path.
        let counter = BufferCounter()
        self.counter = counter

        capture = AudioCapture()
        try capture.start(outputFormat: session.audioFormat, includeSystemAudio: true) { buffer in
            counter.record(buffer)
            session.sink(buffer)
        }

        Diag.log("recorder: capture started — \(capture.inputFormatDescription)")
        state = .recording(since: Date())

        // Confirm audio is genuinely flowing before letting the user walk away.
        // A dead tap reports a perfectly healthy device, so without this you can
        // record an hour-long meeting and discover at the end that every buffer
        // was missing. Better to fail in the first second.
        try? await Task.sleep(for: .milliseconds(1500))

        guard state.isRecording else { return }

        if counter.isEmpty {
            // System audio needs "Screen & System Audio Recording" permission,
            // and without it the aggregate device starts cleanly and then
            // delivers nothing at all — the microphone goes down with it. Losing
            // the other half of a conversation is bad; losing the recording
            // entirely is worse, so drop the tap and keep the mic.
            Diag.log("recorder: no audio after 1.5s — retrying microphone-only")
            capture.stop()

            capture = AudioCapture()
            do {
                try capture.start(outputFormat: session.audioFormat, includeSystemAudio: false) { buffer in
                    counter.record(buffer)
                    session.sink(buffer)
                }
            } catch {
                try? await failAndTearDown(error.localizedDescription)
                return
            }

            Diag.log("recorder: fallback capture — \(capture.inputFormatDescription)")
            try? await Task.sleep(for: .milliseconds(1500))

            guard state.isRecording else { return }
            if counter.isEmpty {
                try? await failAndTearDown(
                    "No audio is reaching the recorder, from the microphone or the system."
                )
                return
            }

            systemAudioUnavailable = true
        }
    }

    /// Thread-safe one-shot result box for the completion-handler API below.
    private final class PermissionResult: @unchecked Sendable {
        private let lock = NSLock()
        private var granted: Bool?

        func set(_ value: Bool) { lock.lock(); granted = value; lock.unlock() }
        var value: Bool? { lock.lock(); defer { lock.unlock() }; return granted }
    }

    /// Asks for microphone access, surviving the two ways this goes wrong for a
    /// menu bar app.
    ///
    /// An `LSUIElement` app is never frontmost and owns no windows, so the TCC
    /// prompt can fail to surface — and when it doesn't surface,
    /// `requestAccess(for:)` simply never calls back. The app then sits in
    /// "Starting…" forever with no error and no prompt. Activating first makes
    /// the alert appear; the deadline makes a missing alert recoverable instead
    /// of fatal.
    ///
    /// Note that running the binary straight from a terminal hides this bug
    /// completely: the shell is then the responsible process and the app borrows
    /// whatever permission the terminal already has.
    /// True when the last recording fell back to microphone-only.
    private(set) var systemAudioUnavailable = false

    private func failAndTearDown(_ message: String) async throws {
        capture.stop()
        let dead = transcriber
        transcriber = nil
        if let dead { await dead.cancel() }
        state = .failed(message)
    }

    private func requestMicrophoneAccess() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .authorized { return true }
        guard status == .notDetermined else { return false }

        Diag.log("begin: requesting microphone permission (activating for prompt)")
        NSApp.activate()

        let result = PermissionResult()
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            result.set(granted)
        }

        let deadline = Date().addingTimeInterval(Config.permissionPromptTimeout)
        while result.value == nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }

        Diag.log("begin: microphone permission result = \(String(describing: result.value))")
        return result.value ?? false
    }
}
