import AVFoundation
import AppKit
import Foundation

/// Diagnostic mode: `MenuClaude.app/Contents/MacOS/MenuClaude --self-test [seconds]`
///
/// Runs the whole listening pipeline once and prints what happened — tap
/// creation, aggregate device, channel count, how much audio actually arrived,
/// peak level, and the transcript. The Core Audio path has a lot of ways to fail
/// quietly (a tap that yields silence looks identical to a room that is silent),
/// and this separates them without going through the UI.
///
/// It runs inside the real app bundle on purpose: permission prompts only work
/// for a signed bundle with the usage descriptions in its Info.plist.
@MainActor
final class SelfTestDelegate: NSObject, NSApplicationDelegate {

    private let duration: TimeInterval

    init(duration: TimeInterval) {
        self.duration = duration
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // stdout is block-buffered when redirected to a file or pipe, which makes
        // a long first run (the model download) look like a hang. Unbuffer it so
        // progress streams.
        setvbuf(stdout, nil, _IONBF, 0)
        Task { await run() }
    }

    private func run() async {
        print("MenuClaude self-test — capturing \(Int(duration))s of system audio + microphone")
        print("Play something audible (a video, some music) so there is signal to find.\n")

        guard await requestMicrophone() else {
            finish("microphone access was denied", ok: false)
            return
        }
        print("[ok]   microphone permission granted")

        let transcriber = Transcriber()
        let capture = AudioCapture()

        do {
            let session = try await transcriber.start(locale: Config.transcriptionLocale) { message in
                print("[..]   \(message)")
            }
            let format = session.audioFormat
            print("[ok]   transcriber ready — \(Int(format.sampleRate)) Hz, \(format.channelCount) ch")

            let meter = Meter()
            let channelMeter = ChannelMeter()
            capture.onChannelPeaks = { peaks in channelMeter.record(peaks) }
            try capture.start(outputFormat: format) { buffer in
                meter.record(buffer)
                session.sink(buffer)
            }
            print("[ok]   process tap + aggregate device created; engine running")
            print("[ok]   aggregate device input: \(capture.inputFormatDescription)")
            print("[..]   \(capture.diagnostics())")
            print("[..]   listening…")

            try await Task.sleep(for: .seconds(duration))
            capture.stop()

            let stats = meter.snapshot()
            print("[ok]   captured \(stats.buffers) buffers, \(stats.frames) frames "
                + "(\(String(format: "%.1f", stats.seconds(at: format.sampleRate)))s)")

            // Per-channel peaks are the decisive diagnostic: the aggregate device
            // presents the mic and the tap as separate channels, so this says
            // which source is dead rather than just "the mix was silent".
            let peaks = channelMeter.peaks()
            print("[ok]   per-channel peak: "
                + peaks.enumerated()
                    .map { "ch\($0.offset)=\(String(format: "%.5f", $0.element))" }
                    .joined(separator: "  "))

            if stats.peak < 0.0001 {
                print("[WARN] mixed peak \(String(format: "%.6f", stats.peak)) — silence.")
                if peaks.allSatisfy({ $0 < 0.0001 }) {
                    print("       Every channel is zero. If the tap is unauthorised it")
                    print("       returns silence rather than an error — check System Settings")
                    print("       → Privacy & Security → Audio Recording (and Microphone).")
                } else {
                    print("       Some channels carry signal, so the downmix is at fault.")
                }
            } else {
                print("[ok]   mixed peak \(String(format: "%.4f", stats.peak))")
            }

            print("[..]   transcribing…")
            let text = try await transcriber.finish()

            if text.isEmpty {
                print("[WARN] transcript was empty (no recognisable speech)")
            } else {
                print("[ok]   transcript (\(text.count) chars):\n")
                print(text)
                print("")
            }

            finish("pipeline completed", ok: true)
        } catch {
            capture.stop()
            await transcriber.cancel()
            finish(error.localizedDescription, ok: false)
        }
    }

    private func requestMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    private func finish(_ message: String, ok: Bool) {
        print(ok ? "\nSELF-TEST PASSED — \(message)" : "\nSELF-TEST FAILED — \(message)")
        exit(ok ? 0 : 1)
    }
}

/// Peak level per input channel of the raw aggregate-device stream.
private final class ChannelMeter: @unchecked Sendable {

    private let lock = NSLock()
    private var channelPeaks: [Float] = []

    func record(_ peaks: [Float]) {
        lock.lock()
        if channelPeaks.count < peaks.count {
            channelPeaks.append(
                contentsOf: [Float](repeating: 0, count: peaks.count - channelPeaks.count)
            )
        }
        for index in peaks.indices {
            channelPeaks[index] = max(channelPeaks[index], peaks[index])
        }
        lock.unlock()
    }

    func peaks() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return channelPeaks
    }
}

/// Tallies what came off the audio thread. Locked rather than actor-isolated so
/// the realtime callback never awaits.
private final class Meter: @unchecked Sendable {

    struct Stats {
        var buffers = 0
        var frames = 0
        var peak: Float = 0

        func seconds(at sampleRate: Double) -> Double {
            sampleRate > 0 ? Double(frames) / sampleRate : 0
        }
    }

    private let lock = NSLock()
    private var stats = Stats()

    func record(_ buffer: AVAudioPCMBuffer) {
        // The transcriber's preferred format is not necessarily float — reading
        // only floatChannelData reports every Int16 buffer as pure silence,
        // which is exactly the false alarm this test exists to avoid.
        let peak = Meter.peak(of: buffer)

        lock.lock()
        stats.buffers += 1
        stats.frames += Int(buffer.frameLength)
        stats.peak = max(stats.peak, peak)
        lock.unlock()
    }

    func snapshot() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        return stats
    }

    /// Peak amplitude normalised to 0...1, whatever the sample format.
    static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return 0 }

        var peak: Float = 0

        if let data = buffer.floatChannelData {
            for channel in 0..<channels {
                for frame in 0..<frames {
                    peak = max(peak, abs(data[channel][frame]))
                }
            }
        } else if let data = buffer.int16ChannelData {
            for channel in 0..<channels {
                for frame in 0..<frames {
                    peak = max(peak, abs(Float(data[channel][frame])) / 32768)
                }
            }
        } else if let data = buffer.int32ChannelData {
            for channel in 0..<channels {
                for frame in 0..<frames {
                    peak = max(peak, abs(Float(data[channel][frame])) / 2_147_483_648)
                }
            }
        }

        return peak
    }
}
