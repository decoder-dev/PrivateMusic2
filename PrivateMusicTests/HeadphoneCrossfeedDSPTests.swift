import XCTest
@testable import PrivateMusic

final class HeadphoneCrossfeedDSPTests: XCTestCase {
    func testIntensityIsConservativeAndFinite() {
        XCTAssertEqual(HeadphoneCrossfeedDSP.mixAmount(intensity: 0), 0)
        XCTAssertEqual(HeadphoneCrossfeedDSP.mixAmount(intensity: 1), 0.12, accuracy: 0.000_001)
        XCTAssertEqual(HeadphoneCrossfeedDSP.mixAmount(intensity: 5), 0.12, accuracy: 0.000_001)
        for invalid in [-1, Double.nan, Double.infinity] {
            XCTAssertEqual(HeadphoneCrossfeedDSP.mixAmount(intensity: invalid), 0)
        }
        XCTAssertGreaterThan(HeadphoneCrossfeedDSP.mixAmount(intensity: HeadphoneCrossfeedDSP.defaultIntensity), 0)
    }

    func testSyntheticImpulseMixesOtherChannelWithoutChangingSum() {
        var samples: [Float] = [1, 0, 0, -1, 0.4, -0.2]
        process(&samples, intensity: 1)
        XCTAssertEqual(samples[0], 0.88, accuracy: 0.000_001)
        XCTAssertEqual(samples[1], 0.12, accuracy: 0.000_001)
        XCTAssertEqual(samples[2], -0.12, accuracy: 0.000_001)
        XCTAssertEqual(samples[3], -0.88, accuracy: 0.000_001)
        XCTAssertEqual(samples[4] + samples[5], 0.2, accuracy: 0.000_001)
    }

    func testMonoIsBitIdenticalAndZeroIntensityDoesNothing() {
        let mono: [Float] = [-1, -1, 0, 0, 0.37, 0.37, 1, 1]
        var samples = mono
        process(&samples, intensity: 1)
        XCTAssertEqual(samples, mono)
        let stereo: [Float] = [1, -1, -0.42, 0.8]
        samples = stereo
        process(&samples, intensity: 0)
        XCTAssertEqual(samples, stereo)
    }

    func testPlanarAndInterleavedAgreeAndBoundPeaks() {
        var left: [Float] = [1, -1, 0.4, -0.4, 0.1]
        var right: [Float] = [-1, 1, 0.4, 0.2, -0.9]
        var interleaved = Array(zip(left, right)).flatMap { [$0.0, $0.1] }
        let count = left.count
        left.withUnsafeMutableBufferPointer { leftBuffer in
            right.withUnsafeMutableBufferPointer { rightBuffer in
                HeadphoneCrossfeedDSP.processPlanar(
                    left: leftBuffer.baseAddress!, right: rightBuffer.baseAddress!, frameCount: count, intensity: 0.8
                )
            }
        }
        process(&interleaved, intensity: 0.8)
        XCTAssertEqual(interleaved, Array(zip(left, right)).flatMap { [$0.0, $0.1] })
        XCTAssertTrue(interleaved.allSatisfy { $0.isFinite && abs($0) <= 1 })
    }

    func testMalformedSampleIsNotSpreadToOtherChannel() {
        var samples: [Float] = [.nan, 0.55, -0.33, .infinity]
        process(&samples, intensity: 1)
        XCTAssertTrue(samples[0].isNaN)
        XCTAssertEqual(samples[1], 0.55)
        XCTAssertEqual(samples[2], -0.33)
        XCTAssertEqual(samples[3], .infinity)
    }

    func testPackedStereoOnlyAndSafeBufferSizeMath() {
        XCTAssertTrue(HeadphoneCrossfeedDSP.supportsStereoPCM(channelCount: 2, isNonInterleaved: true, frameStride: 1))
        XCTAssertTrue(HeadphoneCrossfeedDSP.supportsStereoPCM(channelCount: 2, isNonInterleaved: false, frameStride: 2))
        XCTAssertFalse(HeadphoneCrossfeedDSP.supportsStereoPCM(channelCount: 1, isNonInterleaved: false, frameStride: 1))
        XCTAssertFalse(HeadphoneCrossfeedDSP.supportsStereoPCM(channelCount: 6, isNonInterleaved: false, frameStride: 6))
        XCTAssertFalse(HeadphoneCrossfeedDSP.supportsStereoPCM(channelCount: 2, isNonInterleaved: false, frameStride: 4))
        XCTAssertEqual(HeadphoneCrossfeedDSP.requiredBytes(frameCount: 4, channelsInBuffer: 2), 32)
        XCTAssertEqual(HeadphoneCrossfeedDSP.requiredBytes(frameCount: 4, channelsInBuffer: 1), 16)
        XCTAssertNil(HeadphoneCrossfeedDSP.requiredBytes(frameCount: Int.max, channelsInBuffer: 2))
        XCTAssertNil(HeadphoneCrossfeedDSP.requiredBytes(frameCount: 4, channelsInBuffer: 6))
        XCTAssertNil(HeadphoneCrossfeedDSP.requiredBytes(frameCount: 0, channelsInBuffer: 1))
    }

    private func process(_ samples: inout [Float], intensity: Double) {
        let frameCount = samples.count / 2
        samples.withUnsafeMutableBufferPointer { buffer in
            HeadphoneCrossfeedDSP.processInterleaved(
                samples: buffer.baseAddress!, frameCount: frameCount, intensity: intensity
            )
        }
    }
}
