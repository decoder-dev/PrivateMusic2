import Foundation

/// Audio format metadata, not content. Unavailable fields stay nil; compressed
/// formats do not report the PCM decoder's sample depth as the source depth.
struct LocalAudioFormatDetails: Equatable, Sendable {
    let codec: String?
    let sampleRateHz: Int?
    let channels: Int?
    let sourceBitDepth: Int?

    init(formatID: UInt32, sampleRate: Double, channelCount: UInt32, bitsPerChannel: UInt32) {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: formatID >> $0) }
        let code = String(bytes: bytes, encoding: .ascii)
        codec = Self.codecLabel(code)
        sampleRateHz = sampleRate.isFinite && sampleRate >= 1 && sampleRate <= 1_000_000
            ? Int(sampleRate.rounded()) : nil
        channels = (1...64).contains(channelCount) ? Int(channelCount) : nil
        sourceBitDepth = code == "lpcm" && (1...64).contains(bitsPerChannel) ? Int(bitsPerChannel) : nil
    }

    private static func codecLabel(_ code: String?) -> String? {
        switch code {
        case "lpcm": return "PCM"
        case "aac ", "mp4a": return "AAC"
        case ".mp3": return "MP3"
        case "alac": return "ALAC"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "ac-3": return "AC-3"
        case "ec-3": return "E-AC-3"
        default: return nil
        }
    }
}
