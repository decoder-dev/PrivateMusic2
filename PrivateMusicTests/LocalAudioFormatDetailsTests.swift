import XCTest
@testable import PrivateMusic

final class LocalAudioFormatDetailsTests: XCTestCase {
    func testPCMReportsActualSourceRateChannelsAndDepth() {
        let value = LocalAudioFormatDetails(formatID: 0x6C70636D, sampleRate: 48_000, channelCount: 2, bitsPerChannel: 24)
        XCTAssertEqual(value.codec, "PCM")
        XCTAssertEqual(value.sampleRateHz, 48_000)
        XCTAssertEqual(value.channels, 2)
        XCTAssertEqual(value.sourceBitDepth, 24)
    }

    func testCompressedFormatNeverClaimsPCMBits() {
        let value = LocalAudioFormatDetails(formatID: 0x61616320, sampleRate: 44_100, channelCount: 2, bitsPerChannel: 16)
        XCTAssertEqual(value.codec, "AAC")
        XCTAssertEqual(value.sampleRateHz, 44_100)
        XCTAssertEqual(value.channels, 2)
        XCTAssertNil(value.sourceBitDepth)
    }

    func testInvalidOrUnknownMetadataRemainsUnknown() {
        let value = LocalAudioFormatDetails(formatID: 0, sampleRate: .infinity, channelCount: 65, bitsPerChannel: 100)
        XCTAssertNil(value.codec)
        XCTAssertNil(value.sampleRateHz)
        XCTAssertNil(value.channels)
        XCTAssertNil(value.sourceBitDepth)
    }
}
