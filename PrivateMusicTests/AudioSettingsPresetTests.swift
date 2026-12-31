import XCTest
@testable import PrivateMusic

final class AudioSettingsPresetTests: XCTestCase {
    func testRoundTripOnlyContainsPortableSoundSettings() throws {
        let preset = try samplePreset()
        let data = try preset.encoded()
        XCTAssertEqual(try AudioSettingsPreset.decode(data), preset)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), [
            "format", "version", "equalizerEnabled", "equalizerGains", "equalizerPreamp",
            "loudnessNormalization", "dynamicRangeCompression", "spatialAudioEnabled", "spatialAudioIntensity"
        ])
        XCTAssertEqual(json["format"] as? String, AudioSettingsPreset.formatIdentifier)
        XCTAssertEqual(json["version"] as? Int, AudioSettingsPreset.currentVersion)
        XCTAssertLessThan(data.count, AudioSettingsPreset.maximumFileBytes)
    }

    func testRejectsWrongFormatAndFutureVersion() throws {
        let preset = try samplePreset()
        let wrongFormat = try replacing("format", with: "another-app", in: preset)
        XCTAssertThrowsError(try AudioSettingsPreset.decode(wrongFormat)) {
            XCTAssertEqual($0 as? AudioSettingsPreset.Failure, .invalidFormat)
        }
        let futureVersion = try replacing("version", with: 2, in: preset)
        XCTAssertThrowsError(try AudioSettingsPreset.decode(futureVersion)) {
            XCTAssertEqual($0 as? AudioSettingsPreset.Failure, .unsupportedVersion)
        }
    }

    func testRejectsMalformedMissingAndUnboundedValues() throws {
        let preset = try samplePreset()
        XCTAssertThrowsError(try AudioSettingsPreset.decode(Data("not JSON".utf8)))
        var missing = try XCTUnwrap(JSONSerialization.jsonObject(with: preset.encoded()) as? [String: Any])
        missing.removeValue(forKey: "equalizerEnabled")
        XCTAssertThrowsError(try AudioSettingsPreset.decode(JSONSerialization.data(withJSONObject: missing)))
        let wrongType = try replacing("equalizerEnabled", with: "true", in: preset)
        XCTAssertThrowsError(try AudioSettingsPreset.decode(wrongType))
        let cases: [(String, Any)] = [
            ("equalizerGains", [0, 0, 0]),
            ("equalizerGains", Array(repeating: 13, count: 10)),
            ("equalizerPreamp", 6.01),
            ("equalizerPreamp", -12.01),
            ("spatialAudioIntensity", 1.01),
            ("spatialAudioIntensity", -0.01)
        ]
        for (key, value) in cases {
            let data = try replacing(key, with: value, in: preset)
            XCTAssertThrowsError(try AudioSettingsPreset.decode(data)) {
                XCTAssertEqual($0 as? AudioSettingsPreset.Failure, .invalidValues, key)
            }
        }
        XCTAssertThrowsError(try AudioSettingsPreset(
            equalizerEnabled: true,
            equalizerGains: Array(repeating: .nan, count: 10),
            equalizerPreamp: 0,
            loudnessNormalization: false,
            dynamicRangeCompression: false,
            spatialAudioEnabled: false,
            spatialAudioIntensity: 0
        ))
    }

    func testOversizedDataAndFileRejectedBeforeParsing() throws {
        let data = Data(repeating: 0x20, count: AudioSettingsPreset.maximumFileBytes + 1)
        XCTAssertThrowsError(try AudioSettingsPreset.decode(data)) {
            XCTAssertEqual($0 as? AudioSettingsPreset.Failure, .fileTooLarge)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        XCTAssertThrowsError(try AudioSettingsPreset.read(from: url)) {
            XCTAssertEqual($0 as? AudioSettingsPreset.Failure, .fileTooLarge)
        }
        let preset = try samplePreset()
        try preset.encoded().write(to: url)
        XCTAssertEqual(try AudioSettingsPreset.read(from: url), preset)
    }

    private func replacing(_ key: String, with value: Any, in preset: AudioSettingsPreset) throws -> Data {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: preset.encoded()) as? [String: Any])
        json[key] = value
        return try JSONSerialization.data(withJSONObject: json)
    }

    private func samplePreset() throws -> AudioSettingsPreset {
        try AudioSettingsPreset(
            equalizerEnabled: true,
            equalizerGains: [-12, 12, 3.5, 0, 1, -2, 0, 0, 1.5, 2],
            equalizerPreamp: -3.5,
            loudnessNormalization: true,
            dynamicRangeCompression: true,
            spatialAudioEnabled: true,
            spatialAudioIntensity: 0.65
        )
    }
}
