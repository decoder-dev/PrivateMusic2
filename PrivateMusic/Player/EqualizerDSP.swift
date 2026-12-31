import AudioToolbox
import AVFoundation
import MediaToolbox

final class EqualizerDSP: @unchecked Sendable {
    static let frequencies: [Double] = [
        31, 62, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000
    ]

    private struct Coefficients {
        var b0: Float
        var b1: Float
        var b2: Float
        var a1: Float
        var a2: Float

        var cCoeffs: PMBiquadCoeffs {
            PMBiquadCoeffs(b0: b0, b1: b1, b2: b2, a1: a1, a2: a2)
        }

        init(b0: Float, b1: Float, b2: Float, a1: Float, a2: Float) {
            self.b0 = b0
            self.b1 = b1
            self.b2 = b2
            self.a1 = a1
            self.a2 = a2
        }

        init(_ native: PMBiquadCoeffs) {
            self.init(b0: native.b0, b1: native.b1, b2: native.b2, a1: native.a1, a2: native.a2)
        }
    }

    private struct BuiltCoefficients {
        let equalizer: [Coefficients]
        let preamp: Float
        let loudnessGain: Float
        let compressorThreshold: Float
        let compressorRatio: Float
        let compressorMakeupGain: Float
        let boomCut: Coefficients?
        let sideHighPass: Coefficients
    }

    private struct CoefficientConfiguration {
        let gains: [Double]
        let preampDB: Double
        let loudnessNormEnabled: Bool
        let outputProfile: PlaybackOutputToneProfile
        let sampleRate: Double
    }

    private let lock = NSLock()
    private var coefficientRevision = 0
    private var enabled = false
    private var gains = [Double](repeating: 0, count: 10)
    private var preampDB = 0.0
    private var coefficients = [Coefficients]()
    private var preamp: Float = 1
    private var states = [Float]()
    private var sampleRate = 44_100.0
    private var channelCount = 2
    private var isNonInterleaved = false
    private var frameStride = 2
    private var supportsProcessing = false
    private var supportsCrossfeedProcessing = false
    private var loudnessNormEnabled = false
    private var drcEnabled = false
    private var spatialAudioEnabled = false
    private var spatialAudioIntensity = SpatialAudioDSP.defaultIntensity
    private var headphoneCrossfeedEnabled = false
    private var headphoneCrossfeedIntensity = HeadphoneCrossfeedDSP.defaultIntensity
    private var headphoneCrossfeedAllowed = false
    private var loudnessGain: Float = 1.0
    private var compressorThreshold: Float = 0.5
    private var compressorRatio: Float = 4.0
    private var compressorMakeupGain: Float = 1.0
    private var envelope: Float = 0
    private var outputProfile: PlaybackOutputToneProfile = .intimate
    private var boomCutCoefficients: Coefficients?
    private var boomCutStates = [Float](repeating: 0, count: 8)
    private var sideHighPassCoefficients: Coefficients?
    private var sideHighPassState = [Float](repeating: 0, count: 4)

    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    /// Test seam: number of non-flat peaking sections currently installed.
    var activeBandCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return coefficients.count
    }

    var requiresAudioTap: Bool {
        lock.lock()
        defer { lock.unlock() }
        // Route-tone clarity alone must not install the realtime tap: speaker /
        // Bluetooth / car profiles would otherwise burn CPU and block AirPlay
        // handoff even when every user effect is off. Clarity still rides
        // along when EQ / loudness / DRC / spatial already require a tap.
        return hasActiveEqualizerProcessing || isSpatialAudioActive || isCrossfeedRequested
    }

    /// Flat EQ with zero preamp and no loudness/DRC is a no-op — skip the
    /// realtime tap so CarKit / AirPlay external handoff stays available and
    /// the device does not burn CPU on identity biquads.
    private var hasActiveEqualizerProcessing: Bool {
        guard enabled else { return false }
        if loudnessNormEnabled || drcEnabled { return true }
        if abs(preampDB) > 0.000_1 { return true }
        return gains.contains { abs($0) > 0.000_1 }
    }

    /// Access only while holding `lock`.
    private var hasUserSelectedProcessing: Bool {
        hasActiveEqualizerProcessing || isSpatialAudioActive || isCrossfeedRequested
    }

    func setOutputProfile(_ profile: PlaybackOutputToneProfile, allowsHeadphoneCrossfeed: Bool = false) {
        lock.lock()
        headphoneCrossfeedAllowed = allowsHeadphoneCrossfeed
        let changed = outputProfile != profile
        outputProfile = profile
        guard changed else {
            lock.unlock()
            return
        }
        coefficientRevision &+= 1
        let revision = coefficientRevision
        let configuration = coefficientConfiguration
        lock.unlock()

        let built = Self.buildCoefficients(configuration)
        lock.lock()
        if coefficientRevision == revision {
            apply(built)
            boomCutStates = [Float](repeating: 0, count: 8)
            sideHighPassState = [Float](repeating: 0, count: 4)
        }
        lock.unlock()
    }

    func update(
        enabled: Bool,
        gains: [Double],
        preamp: Double,
        loudnessNorm: Bool = false,
        dynamicRangeCompression: Bool = false,
        spatialAudio: Bool = false,
        spatialIntensity: Double = SpatialAudioDSP.defaultIntensity,
        crossfeed: Bool = false,
        crossfeedIntensity: Double = HeadphoneCrossfeedDSP.defaultIntensity
    ) {
        lock.lock()
        let normalizedGains = gains.count == Self.frequencies.count
            ? gains
            : self.gains
        let normalizedPreamp = min(max(preamp, -12), 6)
        let rebuildRequired =
            self.gains != normalizedGains
            || preampDB != normalizedPreamp
            || loudnessNormEnabled != loudnessNorm
            || drcEnabled != dynamicRangeCompression
        self.enabled = enabled
        self.gains = normalizedGains
        preampDB = normalizedPreamp
        loudnessNormEnabled = loudnessNorm
        drcEnabled = dynamicRangeCompression
        spatialAudioEnabled = spatialAudio
        spatialAudioIntensity = min(max(spatialIntensity, 0), 1)
        headphoneCrossfeedEnabled = crossfeed
        headphoneCrossfeedIntensity = crossfeedIntensity
        guard rebuildRequired else {
            lock.unlock()
            return
        }
        coefficientRevision &+= 1
        let revision = coefficientRevision
        let configuration = coefficientConfiguration
        lock.unlock()

        let built = Self.buildCoefficients(configuration)
        lock.lock()
        if coefficientRevision == revision {
            apply(built)
        }
        lock.unlock()
    }

    func makeTap() -> MTAudioProcessingTap? {
        guard requiresAudioTap else { return nil }
        let retained = Unmanaged.passRetained(self)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: retained.toOpaque(),
            init: equalizerTapInit,
            finalize: equalizerTapFinalize,
            prepare: equalizerTapPrepare,
            unprepare: equalizerTapUnprepare,
            process: equalizerTapProcess
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tap
        )
        guard status == noErr, let tap else {
            retained.release()
            return nil
        }
        return tap
    }

    fileprivate func prepare(
        processingFormat: UnsafePointer<AudioStreamBasicDescription>
    ) {
        let format = processingFormat.pointee
        lock.lock()
        sampleRate = format.mSampleRate
        channelCount = max(Int(format.mChannelsPerFrame), 1)
        isNonInterleaved =
            (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        frameStride = max(
            Int(format.mBytesPerFrame) / MemoryLayout<Float>.size,
            1
        )
        supportsProcessing =
            format.mFormatID == kAudioFormatLinearPCM
            && format.mBitsPerChannel == 32
            && (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && (isNonInterleaved || frameStride >= channelCount)
        supportsCrossfeedProcessing = supportsProcessing
            && (format.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0
            && format.mBytesPerFrame == UInt32(MemoryLayout<Float>.size * (isNonInterleaved ? 1 : 2))
            && HeadphoneCrossfeedDSP.supportsStereoPCM(
                channelCount: channelCount, isNonInterleaved: isNonInterleaved, frameStride: frameStride
            )
        states = [Float](
            repeating: 0,
            count: channelCount * Self.frequencies.count * 4
        )
        boomCutStates = [Float](repeating: 0, count: max(channelCount, 2) * 4)
        sideHighPassState = [Float](repeating: 0, count: 4)
        coefficientRevision &+= 1
        rebuildCoefficients()
        lock.unlock()
    }

    fileprivate func unprepare() {
        lock.lock()
        states.removeAll(keepingCapacity: false)
        boomCutStates = [Float](repeating: 0, count: 8)
        sideHighPassState = [Float](repeating: 0, count: 4)
        supportsProcessing = false
        supportsCrossfeedProcessing = false
        lock.unlock()
    }

    fileprivate func process(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let equalizerActive = hasActiveEqualizerProcessing
        let spatialAudioActive = isSpatialAudioActive
        let crossfeedActive = isCrossfeedRequested && supportsCrossfeedProcessing
        let clarityActive = hasUserSelectedProcessing
            && outputProfile.needsClarityProcessing
        guard supportsProcessing,
              equalizerActive || spatialAudioActive || crossfeedActive || clarityActive else {
            return
        }

        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        if (equalizerActive || spatialAudioActive || clarityActive),
           isNearlySilent(buffers: buffers, frameCount: frameCount),
           !hasSignificantFilterState {
            return
        }
        if equalizerActive, !coefficients.isEmpty {
            processEqualizer(
                buffers: buffers,
                frameCount: frameCount
            )
        }
        if clarityActive {
            processBoomCut(
                buffers: buffers,
                frameCount: frameCount
            )
        }
        if spatialAudioActive {
            processSpatialAudio(
                buffers: buffers,
                frameCount: frameCount
            )
        } else if crossfeedActive {
            processHeadphoneCrossfeed(buffers: buffers, frameCount: frameCount)
        }
    }

    private var hasSignificantFilterState: Bool {
        for value in states where abs(value) > 0.000_5 {
            return true
        }
        for value in boomCutStates where abs(value) > 0.000_5 {
            return true
        }
        for value in sideHighPassState where abs(value) > 0.000_5 {
            return true
        }
        return abs(envelope) > 0.000_5
    }

    private func isNearlySilent(
        buffers: UnsafeMutableAudioBufferListPointer,
        frameCount: Int
    ) -> Bool {
        let threshold: Float = 0.000_5
        for buffer in buffers {
            guard let rawData = buffer.mData else { continue }
            let samples = rawData.assumingMemoryBound(to: Float.self)
            let count = Int32(
                frameCount * max(Int(buffer.mNumberChannels), 1)
            )
            if pm_buffer_peak_magnitude(samples, count) > threshold {
                return false
            }
        }
        return true
    }

    private func processEqualizer(
        buffers: UnsafeMutableAudioBufferListPointer,
        frameCount: Int
    ) {
        // Sample-rate hot path lives in the Rust native core (native/pm-native/src/dsp.rs) (`pm_eq_process_channel`).
        coefficients.withUnsafeBufferPointer { coefficientsBuffer in
            states.withUnsafeMutableBufferPointer { statesBuffer in
                guard let statesBase = statesBuffer.baseAddress else { return }
                let bandCount = coefficientsBuffer.count
                var localEnvelope = envelope
                // Read the settings once: the C hot path runs per channel,
                // and a declared closure would otherwise capture `self`.
                let nonInterleaved = isNonInterleaved
                let interleavedStride = frameStride
                let channels = channelCount
                let gain = preamp
                let compression = drcEnabled
                let threshold = compressorThreshold
                let ratio = compressorRatio
                let makeupGain = compressorMakeupGain
                let loudnessNormalization = loudnessNormEnabled
                let loudness = loudnessGain

                let runChannels: (UnsafePointer<PMBiquadCoeffs>?) -> Void = { bandsPointer in
                    for bufferIndex in buffers.indices {
                        guard let rawData = buffers[bufferIndex].mData else {
                            continue
                        }
                        let samples = rawData.assumingMemoryBound(to: Float.self)
                        let channelsInBuffer = max(
                            Int(buffers[bufferIndex].mNumberChannels),
                            1
                        )
                        if nonInterleaved, channelsInBuffer != 1 {
                            continue
                        }
                        let stride = nonInterleaved ? 1 : interleavedStride

                        for localChannel in 0..<channelsInBuffer {
                            let channel = nonInterleaved
                                ? min(bufferIndex, channels - 1)
                                : min(localChannel, channels - 1)
                            let channelState: UnsafeMutablePointer<Float>? =
                                bandCount > 0
                                ? statesBase + channel * bandCount * 4
                                : nil
                            pm_eq_process_channel(
                                samples + localChannel,
                                Int32(frameCount),
                                Int32(stride),
                                bandsPointer,
                                Int32(bandCount),
                                channelState,
                                gain,
                                compression,
                                threshold,
                                ratio,
                                makeupGain,
                                &localEnvelope,
                                loudnessNormalization,
                                loudness
                            )
                        }
                    }
                }

                if bandCount == 0 {
                    runChannels(nil)
                } else if let base = coefficientsBuffer.baseAddress {
                    base.withMemoryRebound(
                        to: PMBiquadCoeffs.self,
                        capacity: bandCount
                    ) { rebound in
                        runChannels(rebound)
                    }
                }
                envelope = localEnvelope
            }
        }
    }

    private func processBoomCut(
        buffers: UnsafeMutableAudioBufferListPointer,
        frameCount: Int
    ) {
        guard let coefficient = boomCutCoefficients else { return }
        // Per-channel loop lives in the Rust native core (native/pm-native/src/dsp.rs): the Swift version paid a
        // coefficient copy and a call for every frame.
        var coeffs = coefficient.cCoeffs
        boomCutStates.withUnsafeMutableBufferPointer { statesBuffer in
            guard let statesBase = statesBuffer.baseAddress else { return }
            for bufferIndex in buffers.indices {
                guard let rawData = buffers[bufferIndex].mData else {
                    continue
                }
                let samples = rawData.assumingMemoryBound(to: Float.self)
                let channelsInBuffer = max(
                    Int(buffers[bufferIndex].mNumberChannels),
                    1
                )
                if isNonInterleaved, channelsInBuffer != 1 {
                    continue
                }
                let stride = isNonInterleaved ? 1 : frameStride

                for localChannel in 0..<channelsInBuffer {
                    let channel = isNonInterleaved
                        ? min(bufferIndex, channelCount - 1)
                        : min(localChannel, channelCount - 1)
                    let stateIndex =
                        min(channel, statesBuffer.count / 4 - 1) * 4
                    let state = statesBase + stateIndex
                    pm_biquad_process_channel(
                        samples + localChannel,
                        Int32(frameCount),
                        Int32(stride),
                        &coeffs,
                        state,
                        true
                    )
                }
            }
        }
    }

    private func processSpatialAudio(
        buffers: UnsafeMutableAudioBufferListPointer,
        frameCount: Int
    ) {
        guard channelCount >= 2 else { return }
        let intensity = SpatialAudioDSP.effectiveIntensity(
            userIntensity: spatialAudioIntensity,
            profile: outputProfile
        )
        guard intensity > 0.000_1 else { return }

        // Widen + side high-pass run per frame in the Rust native core (native/pm-native/src/dsp.rs)
        // (`pm_spatial_process_*`) so the tap does not cross into Swift, copy
        // coefficients and build a tuple for every sample.
        let sideHighPass = sideHighPassCoefficients
        var sideCoeffs = sideHighPass?.cCoeffs
            ?? PMBiquadCoeffs(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)
        let filtersSide = sideHighPass != nil
        sideHighPassState.withUnsafeMutableBufferPointer { stateBuffer in
            guard let sideState = stateBuffer.baseAddress else { return }
            let widenIntensity = Float(intensity)

            if isNonInterleaved {
                guard buffers.count >= 2,
                      buffers[0].mNumberChannels == 1,
                      buffers[1].mNumberChannels == 1,
                      let leftData = buffers[0].mData,
                      let rightData = buffers[1].mData else {
                    return
                }
                let left = leftData.assumingMemoryBound(to: Float.self)
                let right = rightData.assumingMemoryBound(to: Float.self)
                pm_spatial_process_planar(
                    left,
                    right,
                    Int32(frameCount),
                    widenIntensity,
                    &sideCoeffs,
                    filtersSide,
                    sideState
                )
                return
            }

            guard let buffer = buffers.first,
                  buffer.mNumberChannels >= 2,
                  let rawData = buffer.mData else {
                return
            }
            let samples = rawData.assumingMemoryBound(to: Float.self)
            pm_spatial_process_interleaved(
                samples,
                Int32(frameCount),
                Int32(frameStride),
                widenIntensity,
                &sideCoeffs,
                filtersSide,
                sideState
            )
        }
    }

    private func processHeadphoneCrossfeed(
        buffers: UnsafeMutableAudioBufferListPointer,
        frameCount: Int
    ) {
        // Only packed Float32 stereo. Validate the entire available data range
        // before passing pointers to the allocation-free DSP hot path.
        if isNonInterleaved {
            guard buffers.count == 2,
                  buffers[0].mNumberChannels == 1, buffers[1].mNumberChannels == 1,
                  let bytes = HeadphoneCrossfeedDSP.requiredBytes(frameCount: frameCount, channelsInBuffer: 1),
                  Int(buffers[0].mDataByteSize) >= bytes, Int(buffers[1].mDataByteSize) >= bytes,
                  let left = buffers[0].mData, let right = buffers[1].mData else { return }
            HeadphoneCrossfeedDSP.processPlanar(
                left: left.assumingMemoryBound(to: Float.self),
                right: right.assumingMemoryBound(to: Float.self),
                frameCount: frameCount, intensity: headphoneCrossfeedIntensity
            )
        } else {
            guard buffers.count == 1, let buffer = buffers.first, buffer.mNumberChannels == 2,
                  let bytes = HeadphoneCrossfeedDSP.requiredBytes(frameCount: frameCount, channelsInBuffer: 2),
                  Int(buffer.mDataByteSize) >= bytes,
                  let data = buffer.mData else { return }
            HeadphoneCrossfeedDSP.processInterleaved(
                samples: data.assumingMemoryBound(to: Float.self),
                frameCount: frameCount, intensity: headphoneCrossfeedIntensity
            )
        }
    }

    /// The tap must be requested before it knows the PCM format. The actual
    /// buffer processing still checks exact stereo and valid buffer sizes.
    private var isCrossfeedRequested: Bool {
        headphoneCrossfeedEnabled && headphoneCrossfeedAllowed && !spatialAudioEnabled
            && HeadphoneCrossfeedDSP.mixAmount(intensity: headphoneCrossfeedIntensity) > 0.000_1
    }

    private var isSpatialAudioActive: Bool {
        spatialAudioEnabled && spatialAudioIntensity > 0.000_1
    }

    /// Access only while holding `lock`.
    private var coefficientConfiguration: CoefficientConfiguration {
        CoefficientConfiguration(
            gains: gains,
            preampDB: preampDB,
            loudnessNormEnabled: loudnessNormEnabled,
            outputProfile: outputProfile,
            sampleRate: sampleRate
        )
    }

    private func rebuildCoefficients() {
        apply(Self.buildCoefficients(coefficientConfiguration))
    }

    private static func buildCoefficients(
        _ configuration: CoefficientConfiguration
    ) -> BuiltCoefficients {
        let headroom = max(configuration.gains.max() ?? 0, 0)
        let preamp = Float(
            pow(10, (configuration.preampDB - headroom) / 20)
        )
        // Skip identity peaking filters: a single bass bump must not pay for
        // nine flat bands on every audio sample.
        let equalizer = zip(Self.frequencies, configuration.gains).compactMap {
            frequency, gain -> Coefficients? in
            guard abs(gain) > 0.000_1 else { return nil }
            return Self.peakingCoefficients(
                frequency: frequency,
                gain: gain,
                sampleRate: configuration.sampleRate
            )
        }
        // Target: -14 LUFS (Spotify/streaming standard)
        // Simple gain offset assuming typical VK stream at ~-10 LUFS
        let loudnessGain = configuration.loudnessNormEnabled
            ? Float(pow(10, -4.0 / 20))
            : 1.0
        let boomCut: Coefficients?
        if configuration.outputProfile.needsClarityProcessing {
            boomCut = Self.lowShelfCoefficients(
                frequency: 140,
                gain: configuration.outputProfile.boomCutDB,
                sampleRate: configuration.sampleRate
            )
        } else {
            boomCut = nil
        }
        return BuiltCoefficients(
            equalizer: equalizer,
            preamp: preamp,
            loudnessGain: loudnessGain,
            compressorThreshold: 0.6,
            compressorRatio: 3.0,
            compressorMakeupGain: configuration.loudnessNormEnabled ? 1.5 : 1.2,
            boomCut: boomCut,
            sideHighPass: Self.highPassCoefficients(
                frequency: SpatialAudioDSP.sideHighPassFrequency,
                sampleRate: configuration.sampleRate
            )
        )
    }

    /// Access only while holding `lock`.
    private func apply(_ built: BuiltCoefficients) {
        coefficients = built.equalizer
        preamp = built.preamp
        loudnessGain = built.loudnessGain
        compressorThreshold = built.compressorThreshold
        compressorRatio = built.compressorRatio
        compressorMakeupGain = built.compressorMakeupGain
        boomCutCoefficients = built.boomCut
        sideHighPassCoefficients = built.sideHighPass
        envelope = 0
    }

    /// Filter design lives in Rust (`native/pm-native/src/dsp.rs`), checked bit
    /// for bit against the Swift formulas it replaced.
    private static func peakingCoefficients(
        frequency: Double,
        gain: Double,
        sampleRate: Double
    ) -> Coefficients {
        Coefficients(pm_eq_peaking_coefficients(frequency, gain, sampleRate))
    }

    private static func lowShelfCoefficients(
        frequency: Double,
        gain: Double,
        sampleRate: Double
    ) -> Coefficients {
        Coefficients(pm_eq_low_shelf_coefficients(frequency, gain, sampleRate))
    }

    private static func highPassCoefficients(
        frequency: Double,
        sampleRate: Double
    ) -> Coefficients {
        Coefficients(pm_eq_high_pass_coefficients(frequency, sampleRate))
    }
}

private let equalizerTapInit: MTAudioProcessingTapInitCallback = {
    _, clientInfo, tapStorageOut in
    tapStorageOut.pointee = clientInfo
}

private let equalizerTapFinalize: MTAudioProcessingTapFinalizeCallback = {
    tap in
    Unmanaged<EqualizerDSP>
        .fromOpaque(MTAudioProcessingTapGetStorage(tap))
        .release()
}

private let equalizerTapPrepare: MTAudioProcessingTapPrepareCallback = {
    tap, _, processingFormat in
    let processor = Unmanaged<EqualizerDSP>
        .fromOpaque(MTAudioProcessingTapGetStorage(tap))
        .takeUnretainedValue()
    processor.prepare(processingFormat: processingFormat)
}

private let equalizerTapUnprepare: MTAudioProcessingTapUnprepareCallback = {
    tap in
    let processor = Unmanaged<EqualizerDSP>
        .fromOpaque(MTAudioProcessingTapGetStorage(tap))
        .takeUnretainedValue()
    processor.unprepare()
}

private let equalizerTapProcess: MTAudioProcessingTapProcessCallback = {
    tap,
    numberFrames,
    flags,
    bufferList,
    numberFramesOut,
    flagsOut in
    let status = MTAudioProcessingTapGetSourceAudio(
        tap,
        numberFrames,
        bufferList,
        flagsOut,
        nil,
        numberFramesOut
    )
    guard status == noErr else {
        numberFramesOut.pointee = 0
        return
    }
    flagsOut.pointee = flagsOut.pointee | flags
    let processor = Unmanaged<EqualizerDSP>
        .fromOpaque(MTAudioProcessingTapGetStorage(tap))
        .takeUnretainedValue()
    processor.process(
        bufferList: bufferList,
        frameCount: numberFramesOut.pointee
    )
}
