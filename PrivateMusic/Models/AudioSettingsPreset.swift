import Foundation

/// Portable PrivateMusic sound settings, deliberately unrelated to account,
/// track, output-route, playback quality or playback timing preferences.
/// The format belongs to PrivateMusic, not to another music application.
struct AudioSettingsPreset: Codable, Equatable, Sendable {
    static let formatIdentifier = "privatemusic.audio-settings"
    static let currentVersion = 2
    static let maximumFileBytes = 16_384

    enum Failure: Error, Equatable {
        case fileTooLarge
        case invalidFormat
        case unsupportedVersion
        case invalidValues
    }

    let format: String
    let version: Int
    let equalizerEnabled: Bool
    let equalizerGains: [Double]
    let equalizerPreamp: Double
    let loudnessNormalization: Bool
    let dynamicRangeCompression: Bool
    let spatialAudioEnabled: Bool
    let spatialAudioIntensity: Double
    let crossfeedEnabled: Bool
    let crossfeedIntensity: Double

    init(
        equalizerEnabled: Bool,
        equalizerGains: [Double],
        equalizerPreamp: Double,
        loudnessNormalization: Bool,
        dynamicRangeCompression: Bool,
        spatialAudioEnabled: Bool,
        spatialAudioIntensity: Double,
        crossfeedEnabled: Bool = false,
        crossfeedIntensity: Double = HeadphoneCrossfeedDSP.defaultIntensity
    ) throws {
        format = Self.formatIdentifier
        version = Self.currentVersion
        self.equalizerEnabled = equalizerEnabled
        self.equalizerGains = equalizerGains
        self.equalizerPreamp = equalizerPreamp
        self.loudnessNormalization = loudnessNormalization
        self.dynamicRangeCompression = dynamicRangeCompression
        self.spatialAudioEnabled = spatialAudioEnabled
        self.spatialAudioIntensity = spatialAudioIntensity
        self.crossfeedEnabled = crossfeedEnabled
        self.crossfeedIntensity = crossfeedIntensity
        try validate()
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decodedFormat = try values.decode(String.self, forKey: .format)
        let decodedVersion = try values.decode(Int.self, forKey: .version)
        guard decodedFormat == Self.formatIdentifier else { throw Failure.invalidFormat }
        guard decodedVersion == 1 || decodedVersion == Self.currentVersion else { throw Failure.unsupportedVersion }
        format = decodedFormat
        // Migrate to the current representation in memory and on next export.
        // Version-one files never implicitly enable a newly added effect.
        version = Self.currentVersion
        equalizerEnabled = try values.decode(Bool.self, forKey: .equalizerEnabled)
        equalizerGains = try values.decode([Double].self, forKey: .equalizerGains)
        equalizerPreamp = try values.decode(Double.self, forKey: .equalizerPreamp)
        loudnessNormalization = try values.decode(Bool.self, forKey: .loudnessNormalization)
        dynamicRangeCompression = try values.decode(Bool.self, forKey: .dynamicRangeCompression)
        spatialAudioEnabled = try values.decode(Bool.self, forKey: .spatialAudioEnabled)
        spatialAudioIntensity = try values.decode(Double.self, forKey: .spatialAudioIntensity)
        if decodedVersion == 1 {
            crossfeedEnabled = false
            crossfeedIntensity = HeadphoneCrossfeedDSP.defaultIntensity
        } else {
            crossfeedEnabled = try values.decode(Bool.self, forKey: .crossfeedEnabled)
            crossfeedIntensity = try values.decode(Double.self, forKey: .crossfeedIntensity)
        }
        try validate()
    }

    private enum CodingKeys: String, CodingKey {
        case format, version, equalizerEnabled, equalizerGains, equalizerPreamp
        case loudnessNormalization, dynamicRangeCompression, spatialAudioEnabled, spatialAudioIntensity
        case crossfeedEnabled, crossfeedIntensity
    }

    private func validate() throws {
        guard format == Self.formatIdentifier else { throw Failure.invalidFormat }
        guard version == Self.currentVersion else { throw Failure.unsupportedVersion }
        guard equalizerGains.count == 10,
              equalizerGains.allSatisfy({ $0.isFinite && (-12...12).contains($0) }),
              equalizerPreamp.isFinite, (-12...6).contains(equalizerPreamp),
              spatialAudioIntensity.isFinite, (0...1).contains(spatialAudioIntensity),
              crossfeedIntensity.isFinite, (0...1).contains(crossfeedIntensity),
              !(spatialAudioEnabled && crossfeedEnabled) else {
            throw Failure.invalidValues
        }
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumFileBytes else { throw Failure.fileTooLarge }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// Read at most the accepted byte limit plus one, even if a provider's
    /// reported file size is unavailable or changes after the picker closes.
    /// Callers own security-scoped access to the selected URL.
    static func read(from url: URL) throws -> Self {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= maximumFileBytes {
            try Task.checkCancellation()
            let remaining = maximumFileBytes + 1 - data.count
            guard let chunk = try handle.read(upToCount: min(remaining, 4096)), !chunk.isEmpty else {
                return try decode(data)
            }
            data.append(chunk)
        }
        throw Failure.fileTooLarge
    }
}
