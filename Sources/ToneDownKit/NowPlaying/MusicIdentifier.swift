import AVFoundation
import Foundation
import ShazamKit

/// Names the song that is playing, with Shazam.
///
/// Only used when "Identify music with Shazam" is on. ToneDown turns a few
/// seconds of what is playing into a fingerprint on this Mac and sends the
/// fingerprint, not the audio, to Apple's Shazam service. With the name it
/// can look up the lyrics and follow them.
///
/// Shazam only answers apps whose App ID has the ShazamKit service enabled
/// in the developer account. Without it every match fails, which `identify`
/// reports once as `unavailable`.
public actor MusicIdentifier {
    public struct Song: Sendable, Equatable {
        public var title: String
        public var artist: String
        /// Position in the song at the start of the audio that was matched.
        public var offset: Double
        public var isExplicit: Bool
    }

    public enum Outcome: Sendable, Equatable {
        case song(Song)
        case noMatch
        /// The service refused: not set up for this app, or no network.
        case unavailable(String)
    }

    private static let log = Log("lookup")
    /// Set once the service has refused, so ToneDown stops asking.
    public private(set) var unavailableReason: String?

    public init() {}

    /// Matches a few seconds of mono audio at `rate` against Shazam's catalog.
    public func identify(_ samples: [Float], rate: Double) async -> Outcome {
        if let unavailableReason { return .unavailable(unavailableReason) }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return .noMatch
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let generator = SHSignatureGenerator()
        do {
            try generator.append(buffer, at: nil)
        } catch {
            return .noMatch
        }
        let signature = generator.signature()
        // A session per question: nothing about a match needs to be kept.
        switch await SHSession().result(from: signature) {
        case .match(let match):
            guard let item = match.mediaItems.first, let title = item.title else { return .noMatch }
            let song = Song(title: title, artist: item.artist ?? "", offset: item.matchOffset, isExplicit: item.explicitContent)
            Self.log.info("Shazam: \(song.title, privacy: .title) by \(song.artist, privacy: .title)")
            return .song(song)
        case .noMatch:
            return .noMatch
        case .error(let error, _):
            let reason = error.localizedDescription
            // A refusal won't change while the app runs; a network hiccup might.
            if (error as NSError).domain == SHError.errorDomain || reason.contains("ShazamKit") {
                unavailableReason = reason
            }
            Self.log.info("Shazam failed: \(reason, privacy: .public) (\(String(describing: error), privacy: .public))")
            return .unavailable(reason)
        }
    }
}
