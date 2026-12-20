import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Periodic screenshots of the main display.
///
/// Deliberately screenshots on a timer rather than an `SCStream` video capture:
/// Claude reads images, not video, so a stream would mean decoding frames back
/// out again for no gain. `SCScreenshotManager` gives one clean image per call
/// with no stream lifecycle to manage.
///
/// Frames are downscaled and PNG-encoded the moment they're taken, and
/// near-identical ones are dropped — a session where nothing moves shouldn't
/// cost anything, and a long one shouldn't grow without bound.
@MainActor
final class ScreenCapture {

    enum CaptureError: LocalizedError {
        case permissionDenied
        case noDisplay
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                return "Screen Recording permission is needed. Enable MenuClaude in System Settings → "
                    + "Privacy & Security → Screen & System Audio Recording, then quit and reopen MenuClaude."
            case .noDisplay:
                return "No display was available to capture."
            case .failed(let message):
                return "Screen capture failed: \(message)"
            }
        }
    }

    private struct Frame {
        let png: Data
        let signature: [UInt8]
    }

    /// Longest edge of a stored frame. Big enough that UI text stays readable,
    /// small enough that a long session fits comfortably in memory.
    private static let maxDimension = 1600

    /// Hard cap on retained frames. On reaching it the set is halved, which keeps
    /// coverage even across the whole session instead of dropping the tail.
    private static let maxRetainedFrames = 48

    private var timer: Timer?
    private var filter: SCContentFilter?
    private var configuration: SCStreamConfiguration?
    private var frames: [Frame] = []
    private var capturing = false

    var frameCount: Int { frames.count }

    // MARK: - Permission

    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Triggers the system prompt. Returns false when permission still isn't
    /// granted — including the very common case where the user has just allowed
    /// it but macOS won't honour it until the app restarts.
    @discardableResult
    static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    // MARK: - Lifecycle

    func start(interval: TimeInterval) async throws {
        guard !capturing else { return }
        guard Self.hasPermission else {
            Self.requestPermission()
            throw CaptureError.permissionDenied
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
        } catch {
            throw CaptureError.failed(error.localizedDescription)
        }

        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID })
            ?? content.displays.first
        else {
            throw CaptureError.noDisplay
        }

        // Exclude ourselves, or every frame contains the panel that is about to
        // ask Claude about the frame.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == ownPID }

        let filter = SCContentFilter(
            display: display,
            excludingApplications: ownApps,
            exceptingWindows: []
        )

        let configuration = SCStreamConfiguration()
        let scale = min(
            1.0,
            Double(Self.maxDimension) / Double(max(display.width, display.height))
        )
        configuration.width = Int(Double(display.width) * scale)
        configuration.height = Int(Double(display.height) * scale)
        configuration.showsCursor = true
        configuration.captureResolution = .best

        self.filter = filter
        self.configuration = configuration
        frames = []
        capturing = true

        // One immediately, so a short session still yields something.
        await captureFrame()

        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.captureFrame() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        Diag.log("screen: capturing \(configuration.width)x\(configuration.height) every \(interval)s")
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        capturing = false
        filter = nil
        configuration = nil
    }

    func reset() {
        stop()
        frames = []
    }

    // MARK: - Capture

    private func captureFrame() async {
        guard capturing, let filter, let configuration else { return }

        do {
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
            store(image)
        } catch {
            Diag.log("screen: capture failed — \(error.localizedDescription)")
        }
    }

    private func store(_ image: CGImage) {
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { return }

        let signature = Self.signature(of: image)

        // Skip frames that look the same as the last kept one — sitting on a
        // static screen shouldn't fill the buffer with duplicates.
        if let last = frames.last, Self.distance(last.signature, signature) < 6 {
            return
        }

        frames.append(Frame(png: png, signature: signature))

        if frames.count > Self.maxRetainedFrames {
            frames = stride(from: 0, to: frames.count, by: 2).map { frames[$0] }
            Diag.log("screen: halved retained frames to \(frames.count)")
        }
    }

    // MARK: - Selection

    /// Up to `limit` frames spread evenly across the session.
    func selectedFrames(limit: Int) -> [Data] {
        guard !frames.isEmpty else { return [] }
        guard frames.count > limit else { return frames.map(\.png) }

        // Always include the last frame — where things ended up is usually the
        // most informative single image.
        var indices: [Int] = []
        let step = Double(frames.count - 1) / Double(limit - 1)
        for position in 0..<limit {
            indices.append(Int((Double(position) * step).rounded()))
        }

        var seen = Set<Int>()
        return indices.compactMap { index in
            guard seen.insert(index).inserted else { return nil }
            return frames[index].png
        }
    }

    // MARK: - Similarity

    /// A 16×16 greyscale thumbnail — enough to tell "the screen changed" from
    /// "the clock ticked" without any real image processing.
    private static func signature(of image: CGImage) -> [UInt8] {
        let side = 16
        var bytes = [UInt8](repeating: 0, count: side * side)

        bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: side,
                height: side,
                bitsPerComponent: 8,
                bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return }
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }

        return bytes
    }

    private static func distance(_ lhs: [UInt8], _ rhs: [UInt8]) -> Int {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return Int.max }
        var total = 0
        for index in lhs.indices {
            total += abs(Int(lhs[index]) - Int(rhs[index]))
        }
        return total / lhs.count
    }
}
