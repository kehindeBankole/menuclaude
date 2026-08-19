import AVFoundation
import Foundation
import Speech

/// On-device speech-to-text via macOS 26's `SpeechAnalyzer`.
///
/// Deliberately not `SFSpeechRecognizer`: that caps utterances at about a minute
/// and historically round-tripped to Apple's servers. `SpeechAnalyzer` runs
/// entirely on device with no length limit, which is what a meeting-length
/// recording needs — and it means the audio never leaves the machine until you
/// choose to send the transcript.
actor Transcriber {

    enum TranscriberError: LocalizedError {
        case unavailable
        case noCompatibleAudioFormat

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return "On-device speech recognition isn't available on this Mac."
            case .noCompatibleAudioFormat:
                return "Couldn't find an audio format the transcriber accepts."
            }
        }
    }

    struct Session {
        /// The format `AudioCapture` must deliver buffers in.
        let audioFormat: AVAudioFormat
        /// Thread-safe; safe to call from the realtime audio thread.
        let sink: @Sendable (AVAudioPCMBuffer) -> Void
    }

    /// Accumulates results as they arrive, so a transcript is still recoverable
    /// if the results sequence never terminates.
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var text = AttributedString()
        private var count = 0
        private var finished = false

        func append(_ fragment: AttributedString) {
            lock.lock(); text += fragment; count += 1; lock.unlock()
        }

        func markFinished() {
            lock.lock(); finished = true; lock.unlock()
        }

        var isFinished: Bool {
            lock.lock(); defer { lock.unlock() }; return finished
        }

        var snapshot: (text: String, count: Int) {
            lock.lock(); defer { lock.unlock() }
            return (String(text.characters), count)
        }
    }

    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var collector: Task<Void, Never>?
    private var collected = Collected()

    /// Prepares the model and starts analysis.
    ///
    /// - Parameter onStatus: progress messages worth surfacing, notably the
    ///   first-run model download, which is large enough that silence would look
    ///   like a hang.
    func start(
        locale: Locale,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> Session {
        Diag.log("start: isAvailable=\(SpeechTranscriber.isAvailable)")
        guard SpeechTranscriber.isAvailable else { throw TranscriberError.unavailable }

        let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
            ?? Locale(identifier: "en-US")

        Diag.log("start: locale resolved -> \(resolved.identifier)")
        let transcriber = SpeechTranscriber(locale: resolved, preset: .transcription)

        // First run downloads the language model. Later runs no-op.
        Diag.log("start: querying asset installation request")
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            onStatus("Preparing speech model…")
            try await request.downloadAndInstall()
        }

        Diag.log("start: model ready, choosing audio format")
        guard
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        else {
            throw TranscriberError.noCompatibleAudioFormat
        }

        Diag.log("start: creating analyzer")
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()

        // The `.transcription` preset reports only finalised results, so every
        // result can simply be appended — no volatile passes to reconcile.
        // Detached on purpose. A plain `Task {}` created inside an actor method
        // inherits that actor's isolation, so this loop would need the Transcriber
        // actor to make progress — while `finish()` is sitting on the same actor
        // waiting for the loop to end. That deadlocks: transcription hangs
        // forever and the menu bar stays stuck on "transcribing".
        collected = Collected()
        let collected = self.collected

        collector = Task.detached {
            do {
                for try await result in transcriber.results {
                    collected.append(result.text)
                }
                collected.markFinished()
                Diag.log("transcriber: results stream ended cleanly")
            } catch {
                collected.markFinished()
                Diag.log("transcriber: results stream ended with error — \(error.localizedDescription)")
            }
        }

        try await analyzer.start(inputSequence: stream)
        Diag.log("transcriber: analyzer started")

        self.analyzer = analyzer
        self.continuation = continuation

        return Session(audioFormat: format) { buffer in
            continuation.yield(AnalyzerInput(buffer: buffer))
        }
    }

    /// Closes the input, drains pending results and returns the transcript.
    func finish() async throws -> String {
        Diag.log("transcriber: finish() — closing input")
        continuation?.finish()
        continuation = nil

        try await analyzer?.finalizeAndFinishThroughEndOfInput()
        Diag.log("transcriber: analyzer finalized")

        // Never block on the results sequence indefinitely.
        //
        // When no audio reaches the analyzer, `finalize` returns immediately and
        // the results sequence simply never terminates — awaiting it wedged the
        // app in "transcribing" with no error and no way back. Results are
        // accumulated as they arrive, so polling for completion with a deadline
        // gives up gracefully and still returns whatever was recognised.
        let deadline = Date().addingTimeInterval(Config.transcriptDrainTimeout)
        while !collected.isFinished, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }

        let (text, count) = collected.snapshot
        Diag.log(
            "transcriber: collected \(text.count) chars from \(count) result(s); "
            + "stream \(collected.isFinished ? "ended" : "TIMED OUT")"
        )

        collector?.cancel()

        // On timeout the analyzer is still holding an open session. Releasing the
        // reference alone doesn't close it, and a session left open poisons the
        // *next* recording — that's how one hang turned into every subsequent
        // attempt hanging before it even reached the microphone.
        if !collected.isFinished {
            await analyzer?.cancelAndFinishNow()
            Diag.log("transcriber: analyzer force-finished after timeout")
        }

        analyzer = nil
        collector = nil

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Tears everything down without waiting for a transcript.
    func cancel() async {
        continuation?.finish()
        continuation = nil

        await analyzer?.cancelAndFinishNow()
        collector?.cancel()

        analyzer = nil
        collector = nil
    }
}
