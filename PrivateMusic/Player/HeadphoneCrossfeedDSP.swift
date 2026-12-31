/// Mild, allocation-free stereo crossfeed: a symmetric convex mix of the
/// other channel (up to 12%), without delay, EQ, or an external headphone
/// model. Mono stays unchanged and bounded input cannot be amplified.
enum HeadphoneCrossfeedDSP {
    static let defaultIntensity = 0.35
    static let maximumMix: Float = 0.12

    static func mixAmount(intensity: Double) -> Float {
        guard intensity.isFinite else { return 0 }
        return Float(min(max(intensity, 0), 1)) * maximumMix
    }

    static func supportsStereoPCM(channelCount: Int, isNonInterleaved: Bool, frameStride: Int) -> Bool {
        channelCount == 2 && frameStride == (isNonInterleaved ? 1 : 2)
    }

    static func canProcessFrameCount(_ count: Int) -> Bool {
        count > 0 && count <= Int(UInt32.max) / (MemoryLayout<Float>.size * 2)
    }

    static func requiredBytes(frameCount: Int, channelsInBuffer: Int) -> Int? {
        guard canProcessFrameCount(frameCount), channelsInBuffer == 1 || channelsInBuffer == 2 else { return nil }
        return frameCount * MemoryLayout<Float>.size * channelsInBuffer
    }

    @inline(__always)
    private static func blended(_ left: Float, _ right: Float, amount: Float, direct: Float) -> (Float, Float) {
        // Avoid spreading malformed values to the opposite channel, and keep
        // exactly mono samples unchanged (including at the maximum setting).
        guard left.isFinite, right.isFinite, left != right else { return (left, right) }
        return (direct * left + amount * right, direct * right + amount * left)
    }

    static func processPlanar(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int, intensity: Double
    ) {
        let amount = mixAmount(intensity: intensity)
        guard amount > 0, canProcessFrameCount(frameCount), left != right else { return }
        let direct = 1 - amount
        for index in 0..<frameCount {
            let (newLeft, newRight) = blended(left[index], right[index], amount: amount, direct: direct)
            left[index] = newLeft
            right[index] = newRight
        }
    }

    static func processInterleaved(
        samples: UnsafeMutablePointer<Float>, frameCount: Int, intensity: Double
    ) {
        let amount = mixAmount(intensity: intensity)
        guard amount > 0, canProcessFrameCount(frameCount) else { return }
        let direct = 1 - amount
        for index in 0..<frameCount {
            let offset = index * 2
            let (newLeft, newRight) = blended(samples[offset], samples[offset + 1], amount: amount, direct: direct)
            samples[offset] = newLeft
            samples[offset + 1] = newRight
        }
    }
}
