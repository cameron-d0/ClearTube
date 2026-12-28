import Foundation
import YouTubeKit

/// What we will actually play: either one file with picture and sound, or a
/// picture-only file plus a sound-only file that the player joins together.
struct StreamChoice {
    let video: YouTubeKit.Stream
    let audio: YouTubeKit.Stream?
    /// YouTube refuses these links until the opening ad would have finished.
    var availableAt: Date { max(video.availableAt, audio?.availableAt ?? .distantPast) }

    var summary: String {
        let res = video.videoResolution.map { "\($0)p" } ?? "?"
        return audio == nil ? "single file \(res)" : "picture \(res) + separate sound"
    }
}

enum StreamPicker {
    enum Failure: LocalizedError {
        case nothingPlayable(Int)
        var errorDescription: String? {
            switch self {
            case .nothingPlayable(let n):
                return "YouTube sent \(n) formats but none that Apple TV can play."
            }
        }
    }

    /// Picks the best format the Apple TV plays with its own hardware, capped at `maxHeight`.
    ///
    /// Policy: H.264 only, highest resolution wins, then higher bitrate. Sound is
    /// AAC in MP4 (Opus in WebM does not play in Apple's player).
    /// Returns the joined pair and, separately, a single-file fallback if one exists.
    static func pick(_ streams: [YouTubeKit.Stream], maxHeight: Int) throws -> (best: StreamChoice, fallback: StreamChoice?) {
        let playable = streams.filter { $0.isNativelyPlayable }

        // H.264 only: every Apple TV decodes it in hardware up to 1080p (the
        // Apple TV HD has no AV1, VP9 or high-resolution HEVC decoding).
        let pictureOnly = playable.filter {
            $0.includesVideoTrack && !$0.includesAudioTrack && $0.videoCodec == .avc1 &&
            $0.fileExtension == .mp4 && ($0.videoResolution ?? 0) <= maxHeight
        }
        let soundOnly = playable.filter {
            $0.includesAudioTrack && !$0.includesVideoTrack && $0.audioCodec == .mp4a
        }
        let single = playable.filter { $0.isProgressive && $0.fileExtension == .mp4 }

        // At the same resolution a 30 fps copy beats a 60 fps one (itags 298/299):
        // easier on the Apple TV HD's A8, and a resumed 1080p60 froze in E2 (11 Dec).
        func rank(_ s: YouTubeKit.Stream) -> (Int, Int, Int) {
            (s.videoResolution ?? 0, [298, 299].contains(s.itag.itag) ? 0 : 1, s.bitrate ?? 0)
        }
        let bestPicture = pictureOnly.max { rank($0) < rank($1) }
        let bestSound = soundOnly.max { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) }
        let bestSingle = single.max { rank($0) < rank($1) }.map { StreamChoice(video: $0, audio: nil) }

        if let p = bestPicture, let s = bestSound,
           (p.videoResolution ?? 0) > (bestSingle?.video.videoResolution ?? 0) {
            return (StreamChoice(video: p, audio: s), bestSingle)
        }
        if let bestSingle { return (bestSingle, nil) }
        throw Failure.nothingPlayable(streams.count)
    }

    /// Smaller H.264 pictures (480p, 720p) below the chosen one, smallest first, for
    /// a quick first frame that then steps up. Only copies released no later than it.
    static func lowerSteps(_ streams: [YouTubeKit.Stream], below best: YouTubeKit.Stream) -> [YouTubeKit.Stream] {
        let top = best.videoResolution ?? 0
        return [480, 720].filter { $0 < top }.compactMap { height in
            streams.filter {
                $0.isNativelyPlayable && $0.includesVideoTrack && !$0.includesAudioTrack && $0.videoCodec == .avc1 &&
                $0.fileExtension == .mp4 && $0.videoResolution == height && $0.availableAt <= best.availableAt
            }.max { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) }
        }
    }
}
