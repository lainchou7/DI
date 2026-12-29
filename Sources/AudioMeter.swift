import Accelerate
import QuartzCore
import os
import AppKit
import CoreAudio
import Foundation

/// Live band levels for the island's waveform.
///
/// Deliberately its own observable object rather than a field on AppState: this
/// updates ~30 times a second, and anything the island's shell observes at that rate
/// restarts its spring mid-morph. Only `MiniWaveform` watches this.
@MainActor
final class AudioLevels: ObservableObject {
    static let shared = AudioLevels()
    /// Never published to. A waveform that is mounted but hidden watches this instead of
    /// `shared`, so music playing under a folded-away island does not redraw bars nobody
    /// can see thirty times a second.
    static let silent = AudioLevels()

    /// One normalised 0…1 level per bar, low frequencies first.
    @Published private(set) var bars: [CGFloat] = Array(repeating: 0.3, count: 6)
    /// True while the meter is actually receiving audio, so the view can fall back to
    /// its idle look instead of showing four dead bars.
    @Published private(set) var isLive = false

    fileprivate func publish(_ values: [CGFloat]) {
        bars = values
        isLive = true
    }

    fileprivate func wentQuiet() {
        isLive = false
        bars = Array(repeating: 0.3, count: 6)
    }
}

/// Taps the current music app's output through Core Audio Process Tap and turns it into
/// band levels. The tap contains only that process, so unrelated video never enters the
/// waveform mix.
final class AudioMeter: NSObject, @unchecked Sendable {
    private var tapID: AudioObjectID?
    private var aggregateDeviceID: AudioObjectID?
    private var ioProcID: AudioDeviceIOProcID?
    private let lifecycleQueue = DispatchQueue(label: "com.lainchou.di.audiometer.lifecycle")
    private let sampleQueue = DispatchQueue(label: "com.lainchou.di.audiometer.samples")
    private let targetRevision = OSAllocatedUnfairLock(initialState: 0)
    private var targetBundleID: String?
    private var sampleRate: Float = 48_000

    /// Six bands, spaced roughly logarithmically the way hearing is: the bars then move
    /// independently and read as a spectrum rather than one level drawn six times.
    private let bandEdges: [(Float, Float)] = [
        (40, 160), (160, 400), (400, 1_000),
        (1_000, 2_500), (2_500, 6_000), (6_000, 14_000),
    ]

    private var fftSetup: vDSP.FFT<DSPSplitComplex>?
    private static let fftSize = 1_024
    private var window: [Float] = []
    /// Reused on `sampleQueue`; a new FFT window must not allocate its scratch storage.
    private var windowed = [Float](repeating: 0, count: AudioMeter.fftSize)
    private var realIn = [Float](repeating: 0, count: AudioMeter.fftSize / 2)
    private var imagIn = [Float](repeating: 0, count: AudioMeter.fftSize / 2)
    private var realOut = [Float](repeating: 0, count: AudioMeter.fftSize / 2)
    private var imagOut = [Float](repeating: 0, count: AudioMeter.fftSize / 2)
    private var magnitudes = [Float](repeating: 0, count: AudioMeter.fftSize / 2)
    /// Fast attack, slow decay — the shape that reads as "responding to music" rather
    /// than flickering.
    private var smoothed: [Float] = Array(repeating: 0, count: 6)
    /// Samples waiting for a full FFT window.
    private var pending: [Float] = []
    private var lastPublish: CFTimeInterval = 0
    /// When the tapped process last produced anything audible, and which tap is up to
    /// answer at all. The IO callback writes it and the main thread reads it, so it gets
    /// its own lock rather than riding on `sampleQueue` — a `sync` onto the queue that
    /// carries the audio callback is not something to do from the main thread every
    /// couple of seconds.
    private let signal = OSAllocatedUnfairLock(
        initialState: (last: CFAbsoluteTime(0), bundleID: Optional<String>.none))
    /// Latest level per band, and the adaptive top of the scale they are drawn against.
    private var bandDB: [Float] = Array(repeating: -60, count: 6)
    private var globalCeiling: Float = -20

    override init() {
        super.init()
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized,
                             count: Self.fftSize, isHalfWindow: false)
        let log2n = vDSP_Length(log2(Float(Self.fftSize)))
        fftSetup = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self)
    }

    private enum MeterError: Error, CustomStringConvertible {
        case appNotRunning(String)
        case processObjectUnavailable(pid_t)
        case audioObject(OSStatus, String)
        case unsupportedFormat

        var description: String {
            switch self {
            case .appNotRunning(let bundleID): return "music app is not running: \(bundleID)"
            case .processObjectUnavailable(let pid): return "no Core Audio process object for pid \(pid)"
            case .audioObject(let status, let operation):
                return "\(operation) failed with OSStatus \(status)"
            case .unsupportedFormat: return "process tap format is not 32-bit float PCM"
            }
        }
    }

    /// Serialize Core Audio setup and teardown off the main thread. A media session
    /// update can supersede a target before the hardware call has had time to run.
    @MainActor
    func setTarget(_ bundleID: String?, completion: @escaping @MainActor (Bool) -> Void) {
        let revision = targetRevision.withLock { value in
            value &+= 1
            return value
        }
        lifecycleQueue.async {
            guard self.targetRevision.withLock({ $0 == revision }) else { return }
            if self.targetBundleID != bundleID {
                self.stop()
            }
            guard self.targetRevision.withLock({ $0 == revision }) else { return }
            let started = bundleID.map { self.targetBundleID == $0 || self.start(for: $0) } ?? false
            DispatchQueue.main.async {
                guard self.targetRevision.withLock({ $0 == revision }) else { return }
                completion(started)
            }
        }
    }

    /// Only the confirmed music app's process feeds the meter.
    private func start(for bundleID: String) -> Bool {
        guard !bundleID.isEmpty else { return false }
        do {
            let processID = try Self.processID(for: bundleID)
            let processObjectID = try Self.processObjectID(for: processID)
            let description = CATapDescription(
                stereoMixdownOfProcesses: [processObjectID])
            description.name = "DI Music Meter"
            description.isPrivate = true
            description.muteBehavior = .unmuted

            var createdTapID = AudioObjectID(kAudioObjectUnknown)
            try Self.check(
                AudioHardwareCreateProcessTap(description, &createdTapID),
                operation: "create process tap")
            tapID = createdTapID

            let tapList: [[String: Any]] = [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]]
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: "DI Music Meter",
                kAudioAggregateDeviceUIDKey:
                    "com.lainchou.di.music-meter.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: tapList,
                kAudioAggregateDeviceTapAutoStartKey: false,
            ]

            var createdAggregateID = AudioObjectID(kAudioObjectUnknown)
            try Self.check(
                AudioHardwareCreateAggregateDevice(
                    aggregateDescription as CFDictionary, &createdAggregateID),
                operation: "create aggregate device")
            aggregateDeviceID = createdAggregateID

            let format = try Self.tapFormat(for: createdTapID)
            guard format.mFormatID == kAudioFormatLinearPCM,
                format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                format.mBitsPerChannel == 32
            else { throw MeterError.unsupportedFormat }
            sampleRate = Float(format.mSampleRate > 0 ? format.mSampleRate : 48_000)

            var createdIOProcID: AudioDeviceIOProcID?
            try Self.check(
                AudioDeviceCreateIOProcIDWithBlock(
                    &createdIOProcID, createdAggregateID, sampleQueue
                ) { [weak self] _, input, _, _, _ in
                    guard let self else { return }
                    self.consume(input, format: format)
                },
                operation: "create aggregate IO proc")
            guard let createdIOProcID else {
                throw MeterError.audioObject(
                    -1, "create aggregate IO proc returned no proc")
            }
            ioProcID = createdIOProcID

            try Self.check(
                AudioDeviceStart(createdAggregateID, createdIOProcID),
                operation: "start aggregate device")

            targetBundleID = bundleID
            signal.withLock { $0 = (CFAbsoluteTimeGetCurrent(), bundleID) }
            if DIAppEnvironment.isDevelopment {
                NSLog("DI: audio meter process tap scoped to \(bundleID), pid=\(processID)")
            }
            return true
        } catch {
            if DIAppEnvironment.isDevelopment {
                NSLog("DI: audio meter process tap failed: \(error)")
            }
            stop()
            return false
        }
    }

    private func stop() {
        let aggregateID = aggregateDeviceID
        let procID = ioProcID
        let currentTapID = tapID
        let stoppedBundleID = targetBundleID
        aggregateDeviceID = nil
        ioProcID = nil
        tapID = nil
        targetBundleID = nil
        signal.withLock { $0.bundleID = nil }

        if let aggregateID {
            if let procID {
                _ = AudioDeviceStop(aggregateID, procID)
                _ = AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            _ = AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if let currentTapID {
            _ = AudioHardwareDestroyProcessTap(currentTapID)
        }
        sampleQueue.sync { resetAnalysis() }
        DispatchQueue.main.async { AudioLevels.shared.wentQuiet() }
        if let stoppedBundleID, DIAppEnvironment.isDevelopment {
            NSLog("DI: audio meter process tap stopped for %{public}@", stoppedBundleID)
        }
    }

    /// How long the tapped process has been silent, or nil when no tap is running.
    ///
    /// The island's only app-scoped evidence that a player is still going once MediaRemote
    /// has stopped describing it. A process that has paused delivers silent buffers, or
    /// none at all. Either way, the last audible sample time stays unchanged.
    func quietSeconds(for bundleID: String) -> TimeInterval? {
        signal.withLock { $0.bundleID == bundleID ? CFAbsoluteTimeGetCurrent() - $0.last : nil }
    }

    private func resetAnalysis() {
        smoothed = Array(repeating: 0, count: 6)
        pending.removeAll(keepingCapacity: true)
        bandDB = Array(repeating: -60, count: 6)
        globalCeiling = -20
        lastPublish = 0
    }

    private func consume(
        _ input: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription
    ) {
        // Buffers arrive at ~960 frames, short of the FFT window, so samples are
        // accumulated until there is a full window rather than dropped.
        guard let samples = Self.monoSamples(from: input, format: format) else { return }
        // -60 dBFS: far below anything audible even at a low app volume, and far above
        // the exact zeros a stopped player delivers.
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        if peak > 1e-3 { signal.withLock { $0.last = CFAbsoluteTimeGetCurrent() } }
        pending.append(contentsOf: samples)
        var consumed = 0
        pending.withUnsafeBufferPointer { buffer in
            while buffer.count - consumed >= Self.fftSize {
                let frame = UnsafeBufferPointer(
                    start: buffer.baseAddress!.advanced(by: consumed), count: Self.fftSize)
                analyse(frame)
                // Slide a quarter window so the bars converge quickly without waiting
                // for a completely new FFT window on every update.
                consumed += Self.fftSize / 4
            }
        }
        // Compact once per callback, after every borrowed window has been released.
        if consumed > 0 { pending.removeFirst(consumed) }
    }

    private static func check(_ status: OSStatus, operation: String) throws {
        guard status == noErr else { throw MeterError.audioObject(status, operation) }
    }

    private static func processID(for bundleID: String) throws -> pid_t {
        guard let application = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !$0.isTerminated })
        else { throw MeterError.appNotRunning(bundleID) }
        return application.processIdentifier
    }

    private static func processObjectID(for processID: pid_t) throws -> AudioObjectID {
        var pid = processID
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = withUnsafePointer(to: &pid) { qualifier in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<pid_t>.size), qualifier, &size, &objectID)
        }
        guard status == noErr, objectID != AudioObjectID(kAudioObjectUnknown)
        else { throw MeterError.processObjectUnavailable(processID) }
        return objectID
    }

    private static func tapFormat(for tapID: AudioObjectID)
        throws -> AudioStreamBasicDescription
    {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        try check(
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format),
            operation: "read process tap format")
        return format
    }

    // MARK: - analysis

    private func analyse(_ input: UnsafeBufferPointer<Float>) {
        guard let fftSetup else { return }
        vDSP.multiply(input, window, result: &windowed)

        let half = Self.fftSize / 2

        windowed.withUnsafeBufferPointer { pointer in
            pointer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                complex in
                realIn.withUnsafeMutableBufferPointer { realPtr in
                    imagIn.withUnsafeMutableBufferPointer { imagPtr in
                        var split = DSPSplitComplex(
                            realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                        vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(half))
                    }
                }
            }
        }

        realIn.withUnsafeMutableBufferPointer { realInPtr in
            imagIn.withUnsafeMutableBufferPointer { imagInPtr in
                realOut.withUnsafeMutableBufferPointer { realOutPtr in
                    imagOut.withUnsafeMutableBufferPointer { imagOutPtr in
                        let input = DSPSplitComplex(
                            realp: realInPtr.baseAddress!, imagp: imagInPtr.baseAddress!)
                        var output = DSPSplitComplex(
                            realp: realOutPtr.baseAddress!, imagp: imagOutPtr.baseAddress!)
                        fftSetup.forward(input: input, output: &output)
                        vDSP_zvabs(&output, 1, &magnitudes, 1, vDSP_Length(half))
                    }
                }
            }
        }

        let binWidth = sampleRate / Float(Self.fftSize)
        for (index, band) in bandEdges.enumerated() {
            let lowBin = max(1, Int(band.0 / binWidth))
            let highBin = min(half - 1, Int(band.1 / binWidth))
            guard lowBin < highBin else {
                bandDB[index] = -60
                continue
            }
            let slice = magnitudes[lowBin...highBin]
            let mean = slice.reduce(0, +) / Float(slice.count)
            // dB, then mapped onto the range these magnitudes actually occupy — measured
            // on this machine at roughly -30…+12 dB for ordinary listening, with headroom
            // above so louder system volume does not simply peg every bar.
            // Music's energy falls away with frequency, so without a tilt the top bars
            // would sit on the floor for every track. These offsets lift each band by
            // roughly what the spectrum loses across it.
            let tilt: [Float] = [0, 3, 7, 12, 18, 23]
            bandDB[index] = 20 * log10(max(mean, 1e-7)) + tilt[index]
        }

        // Absolute dB cannot drive the bars: any fixed calibration pins them all at high
        // system volume and flattens them at low. So the loudest band right now defines
        // the top of the scale, and every bar is drawn by how far it sits BELOW that —
        // which is the spectrum's shape, and shape is what reads as music.
        let loudest = bandDB.max() ?? -60
        globalCeiling = loudest > globalCeiling
            ? globalCeiling + (loudest - globalCeiling) * 0.30   // catch a swell at once
            : globalCeiling - 0.015                              // release over seconds
        let span: Float = 30  // dB from the loudest band down to a bar's floor

        for index in bandEdges.indices {
            let db = bandDB[index]
            var norm = (db - (globalCeiling - span)) / span
            norm = min(1, max(0, norm))
            // Silence reads as silence whatever the adaptive scale says.
            if db < -50 { norm = 0 }
            // Headroom at the top so only genuine peaks touch it.
            norm *= 0.94
            // Bass carries so much energy that its bar would sit pinned at full height;
            // trimming it keeps all six readable as a moving spectrum.
            norm *= [0.86, 0.94, 1.0, 1.05, 1.15, 1.3][index]
            norm = min(1, norm)

            // Quick to rise, unhurried to fall — a bar that snaps down looks nervous.
            let previous = smoothed[index]
            smoothed[index] = norm > previous
                ? previous + (norm - previous) * 0.7    // attack: land on the beat
                : previous + (norm - previous) * 0.055  // decay: fall gracefully
        }

        // Analysis runs far faster than the display; publishing every pass would wake
        // SwiftUI ~190 times a second for nothing.
        let now = CACurrentMediaTime()
        guard now - lastPublish >= 1.0 / 60 else { return }
        lastPublish = now
        let snapshot = smoothed.map { CGFloat(max(0.10, $0)) }
        DispatchQueue.main.async { AudioLevels.shared.publish(snapshot) }
    }

    /// Averages the tap's interleaved or non-interleaved float channels into mono.
    private static func monoSamples(
        from input: UnsafePointer<AudioBufferList>,
        format: AudioStreamBasicDescription
    ) -> [Float]? {
        guard format.mBitsPerChannel == 32,
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: input))
        let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        var mixed: [Float] = []
        var channels = 0

        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            let samples = UnsafeBufferPointer(
                start: data.assumingMemoryBound(to: Float.self), count: count)
            let bufferChannels = max(1, Int(buffer.mNumberChannels))

            if nonInterleaved || bufferChannels == 1 {
                if mixed.count < count { mixed.append(contentsOf: repeatElement(0, count: count - mixed.count)) }
                for index in 0..<min(mixed.count, count) { mixed[index] += samples[index] }
                channels += bufferChannels
                continue
            }

            let frames = count / bufferChannels
            if mixed.count < frames { mixed.append(contentsOf: repeatElement(0, count: frames - mixed.count)) }
            for frame in 0..<frames {
                let start = frame * bufferChannels
                for channel in 0..<bufferChannels { mixed[frame] += samples[start + channel] }
            }
            channels += bufferChannels
        }

        guard channels > 0, !mixed.isEmpty else { return nil }
        var divisor = Float(channels)
        vDSP_vsdiv(mixed, 1, &divisor, &mixed, 1, vDSP_Length(mixed.count))
        return mixed
    }
}
