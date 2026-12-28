import Foundation
#if os(tvOS)
import UIKit
#endif

/// Links like cleartube://watch?v=VIDEO_ID&t=SECONDS. The helper on the Mac
/// sends one when the official YouTube app starts a video (or an ad), so the
/// video plays here, without ads, from the same point.
enum Handoff {
    static func video(from url: URL) -> VideoItem? {
        guard url.scheme?.lowercased() == "cleartube",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var query: [String: String] = [:]
        for item in parts.queryItems ?? [] where query[item.name] == nil {
            query[item.name] = item.value
        }
        guard let id = query["v"],
              id.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil else { return nil }
        let start = query["t"].flatMap(Double.init).map { max(0, $0) }
        return VideoItem(id: id, title: query["title"] ?? "From the YouTube app", channel: "",
                         startAt: start, fromYouTubeApp: true)
    }

    /// After a handed-over video, go back to the YouTube app so browsing carries on there.
    @MainActor static func returnToYouTube() {
        #if os(tvOS)
        if let url = URL(string: "youtube://") { UIApplication.shared.open(url) }
        #endif
    }
}
