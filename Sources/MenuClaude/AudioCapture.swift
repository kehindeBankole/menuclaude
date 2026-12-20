import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Captures system output and the microphone as a single mixed mono stream.
///
/// The interesting problem is that these are two independent clocks. A meeting
/// app's output runs off one device, your mic off another, and they drift apart
/// over the length of a call — enough to smear a long transcript if you naively
/// interleave the two.
///
/// Rather than resample and align by hand, this hands the problem to Core Audio:
/// a private *aggregate device* containing both a process tap (system audio) and
/// the default input (mic), with drift compensation enabled. Core Audio keeps
/// them locked and we read one already-synchronised stream out the other side.
///
/// Reading is done with a device IOProc rather than `AVAudioEngine`. That is not
/// a style preference — it's required. An aggregate device presents the mic and
/// the tap as *separate streams*, and `AVAudioEngine.inputNode` only ever exposes
/// the first one. Going through the engine captured a single source and silently
/// dropped the other, which for this feature is worse than failing outright. The
/// IOProc receives every stream in one `AudioBufferList`.
///
/// The tap is created with `monoGlobalTapButExcludeProcesses` and excludes this
/// process, so the panel can never record its own audio back.
final class AudioCapture: @unchecked Sendable {

    enum CaptureError: LocalizedError {
        case noInputDevice
        case tapFailed(OSStatus)
        case aggregateFailed(OSStatus)
        case ioProcFailed(OSStatus)
        case startFailed(OSStatus)
        case noInputStream

        var errorDescription: String? {
            switch self {
            case .noInputDevice:
                return "No microphone is available."
            case .tapFailed(let status):
                return "Couldn't tap system audio (\(status)). "
                    + "Check System Settings → Privacy & Security → Audio Recording."
            case .aggregateFailed(let status):
                return "Couldn't combine the microphone and system audio (\(status))."
            case .ioProcFailed(let status):
                return "Couldn't attach to the capture device (\(status))."
            case .startFailed(let status):
                return "Couldn't start the capture device (\(status))."
            case .noInputStream:
                return "The capture device reported no input channels."
            }
        }
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    /// The device the IOProc is attached to: the aggregate when system audio is
    /// included, otherwise the microphone on its own.
    private var captureDeviceID = AudioObjectID(kAudioObjectUnknown)

    /// True when this session includes system audio.
    private(set) var includesSystemAudio = true
    private var ioProcID: AudioDeviceIOProcID?
    private var mixer: Mixer?
    private var isRunning = false
    private var tapUID = ""

    /// Diagnostics only (`--self-test`): per-channel peak levels of the raw
    /// device stream. A silent mix is ambiguous until you can tell the mic
    /// channel from the tap channel.
    var onChannelPeaks: (@Sendable ([Float]) -> Void)?

    /// What the aggregate device actually presented, once started.
    private(set) var inputFormatDescription = "not started"

    // MARK: - Lifecycle

    /// - Parameters:
    ///   - outputFormat: the format the transcriber wants; buffers are converted
    ///     to it before they're handed over.
    ///   - onBuffer: called on the realtime audio thread. Keep it cheap.
    /// - Parameter includeSystemAudio: when false, records the microphone alone.
    ///   System audio needs the "Screen & System Audio Recording" permission on
    ///   macOS 15+; without it the tap yields nothing, and mic-only is far better
    ///   than no recording at all.
    func start(
        outputFormat: AVAudioFormat,
        includeSystemAudio: Bool = true,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        guard !isRunning else { return }
        self.includesSystemAudio = includeSystemAudio

        do {
            let (micID, micUID) = try defaultInputDevice()

            if includeSystemAudio {
                try createProcessTap()
                try createAggregateDevice(micUID: micUID)
                captureDeviceID = aggregateID
            } else {
                captureDeviceID = micID
            }

            let sampleRate = nominalSampleRate(of: captureDeviceID)
            let channels = inputChannelCount(of: captureDeviceID)
            guard channels > 0, sampleRate > 0 else { throw CaptureError.noInputStream }

            inputFormatDescription = "\(Int(sampleRate)) Hz, \(channels) ch"
                + (includeSystemAudio ? " (mic + system)" : " (mic only)")

            let mixer = Mixer(
                sampleRate: sampleRate,
                outputFormat: outputFormat,
                sink: onBuffer,
                peaks: onChannelPeaks
            )
            self.mixer = mixer

            var procID: AudioDeviceIOProcID?
            let createStatus = AudioDeviceCreateIOProcIDWithBlock(
                &procID,
                captureDeviceID,
                nil
            ) { _, inputData, _, _, _ in
                mixer.process(inputData)
            }
            guard createStatus == noErr, let procID else {
                throw CaptureError.ioProcFailed(createStatus)
            }
            ioProcID = procID

            let startStatus = AudioDeviceStart(captureDeviceID, procID)
            guard startStatus == noErr else { throw CaptureError.startFailed(startStatus) }

            isRunning = true
        } catch {
            teardown()
            throw error
        }
    }

    func stop() {
        teardown()
    }

    deinit {
        teardown()
    }

    private func teardown() {
        if let ioProcID, captureDeviceID != AudioObjectID(kAudioObjectUnknown) {
            if isRunning {
                AudioDeviceStop(captureDeviceID, ioProcID)
            }
            AudioDeviceDestroyIOProcID(captureDeviceID, ioProcID)
            self.ioProcID = nil
        }
        captureDeviceID = AudioObjectID(kAudioObjectUnknown)
        isRunning = false
        mixer = nil

        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: - Diagnostics

    /// Asks Core Audio what it actually built, rather than what we asked for.
    func diagnostics() -> String {
        var lines: [String] = []

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format) == noErr {
            lines.append("tap format: \(Int(format.mSampleRate)) Hz, \(format.mChannelsPerFrame) ch")
        } else {
            lines.append("tap format: unavailable (tap may not be usable)")
        }

        lines.append("aggregate input channels: \(inputChannelCount(of: aggregateID))")
        lines.append("aggregate sample rate: \(Int(nominalSampleRate(of: aggregateID))) Hz")

        return lines.joined(separator: "\n       ")
    }

    // MARK: - Core Audio plumbing

    private func createProcessTap() throws {
        // Excluding our own process is what stops a feedback loop if the page
        // happens to be playing audio while we record.
        let excluded = currentProcessAudioObjectID().map { [$0] } ?? []

        let description = CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
        description.name = "MenuClaude System Audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        tapUID = description.uuid.uuidString

        var id = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &id)
        guard status == noErr, id != AudioObjectID(kAudioObjectUnknown) else {
            throw CaptureError.tapFailed(status)
        }
        tapID = id
    }

    private func createAggregateDevice(micUID: String) throws {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MenuClaude Capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            // Private keeps it out of Sound settings and Audio MIDI Setup — it
            // exists only while recording.
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            // The mic is real hardware with a real clock, so it drives; the tap
            // follows and gets drift-corrected against it.
            kAudioAggregateDeviceMainSubDeviceKey: micUID,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: micUID, kAudioSubDeviceDriftCompensationKey: 1]
            ],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: 1]
            ]
        ]

        var id = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &id)
        guard status == noErr, id != AudioObjectID(kAudioObjectUnknown) else {
            throw CaptureError.aggregateFailed(status)
        }
        aggregateID = id
    }

    // MARK: - Device queries

    private func nominalSampleRate(of device: AudioObjectID) -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr else {
            return 0
        }
        return rate
    }

    private func inputChannelCount(of device: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )

        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }

        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }

        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else {
            return 0
        }

        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func defaultInputDevice() throws -> (id: AudioObjectID, uid: String) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        )
        guard status == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else {
            throw CaptureError.noInputDevice
        }

        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid = "" as CFString
        size = UInt32(MemoryLayout<CFString>.size)
        status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { throw CaptureError.noInputDevice }

        return (deviceID, uid as String)
    }

    private func currentProcessAudioObjectID() -> AudioObjectID? {
        var pid = getpid()
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &objectID
        )

        // Fails when we have no audio object yet, which just means there's
        // nothing of ours to exclude.
        guard status == noErr, objectID != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return objectID
    }
}

// MARK: - Mixer

/// Folds every input stream the device delivers into one mono buffer at the
/// transcriber's sample rate.
///
/// Runs on the realtime audio thread, so it preallocates its scratch buffers and
/// never allocates in the steady state.
private final class Mixer: @unchecked Sendable {

    private let monoFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter?
    private let sink: @Sendable (AVAudioPCMBuffer) -> Void
    private let peaks: (@Sendable ([Float]) -> Void)?

    private let scratch: AVAudioPCMBuffer
    private let scratchCapacity: AVAudioFrameCount = 16384

    init(
        sampleRate: Double,
        outputFormat: AVAudioFormat,
        sink: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        peaks: (@Sendable ([Float]) -> Void)?
    ) {
        self.outputFormat = outputFormat
        self.sink = sink
        self.peaks = peaks

        monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )!

        scratch = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: scratchCapacity)!

        converter = monoFormat.sampleRate == outputFormat.sampleRate
            && monoFormat.commonFormat == outputFormat.commonFormat
            && outputFormat.channelCount == 1
            ? nil
            : AVAudioConverter(from: monoFormat, to: outputFormat)
    }

    /// `inputData` holds one `AudioBuffer` per stream — for us, one for the mic
    /// and one for the tap. Both must be summed; reading only the first is the
    /// bug that made `AVAudioEngine` unusable here.
    func process(_ inputData: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: inputData)
        )
        guard buffers.count > 0 else { return }

        // Every stream in an aggregate device runs at the same rate and block
        // size, so frame count comes from the first non-empty buffer.
        var frames = 0
        for buffer in buffers where buffer.mNumberChannels > 0 {
            let count = Int(buffer.mDataByteSize)
                / (MemoryLayout<Float>.size * Int(buffer.mNumberChannels))
            frames = max(frames, count)
        }
        guard frames > 0, frames <= Int(scratchCapacity) else { return }

        guard let destination = scratch.floatChannelData?[0] else { return }
        destination.update(repeating: 0, count: frames)

        var contributions = 0
        var channelPeaks: [Float] = peaks == nil ? [] : []

        for buffer in buffers {
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0, let raw = buffer.mData else { continue }

            let samples = raw.assumingMemoryBound(to: Float.self)
            let available = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            let usable = min(available, frames)

            for channel in 0..<channels {
                var peak: Float = 0
                for frame in 0..<usable {
                    // Core Audio hands us interleaved samples within a buffer.
                    let value = samples[frame * channels + channel]
                    destination[frame] += value
                    if peaks != nil { peak = max(peak, abs(value)) }
                }
                if peaks != nil { channelPeaks.append(peak) }
                contributions += 1
            }
        }

        guard contributions > 0 else { return }

        // Average rather than sum so two loud sources don't clip each other.
        // Speech models care about content, not level.
        let scale = 1 / Float(contributions)
        for frame in 0..<frames {
            destination[frame] *= scale
        }

        scratch.frameLength = AVAudioFrameCount(frames)

        if let peaks, !channelPeaks.isEmpty {
            peaks(channelPeaks)
        }

        emit(scratch)
    }

    private func emit(_ mono: AVAudioPCMBuffer) {
        guard let converter else {
            sink(mono)
            return
        }

        let ratio = outputFormat.sampleRate / monoFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(mono.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return
        }

        // The conversion block is @Sendable, so the one-shot input state lives in
        // a reference the closure can safely capture rather than in local vars.
        let provider = SingleBufferProvider(mono)
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            provider.next(status)
        }

        guard error == nil, output.frameLength > 0 else { return }
        sink(output)
    }

    /// Hands `AVAudioConverter` exactly one buffer, then reports "no data".
    private final class SingleBufferProvider: @unchecked Sendable {
        private var buffer: AVAudioPCMBuffer?

        init(_ buffer: AVAudioPCMBuffer) {
            self.buffer = buffer
        }

        func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
            guard let pending = buffer else {
                status.pointee = .noDataNow
                return nil
            }
            buffer = nil
            status.pointee = .haveData
            return pending
        }
    }
}
