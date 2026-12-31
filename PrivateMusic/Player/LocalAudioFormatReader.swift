import AVFoundation
import Foundation

enum LocalAudioFormatReader {
    /// A metadata-only read of an existing local regular file. Do not fetch a
    /// stream, traverse an HLS bundle, or use decoded PCM as source metadata.
    static func read(from url: URL) -> LocalAudioFormatDetails? {
        guard !Task.isCancelled, url.isFileURL,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let file = try? AVAudioFile(forReading: url) else { return nil }
        let source = file.fileFormat.streamDescription.pointee
        guard !Task.isCancelled else { return nil }
        return LocalAudioFormatDetails(formatID: source.mFormatID, sampleRate: source.mSampleRate,
                                       channelCount: source.mChannelsPerFrame, bitsPerChannel: source.mBitsPerChannel)
    }
}
