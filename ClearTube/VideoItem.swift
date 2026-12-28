import Foundation

/// One video as shown in a list. Thumbnails come straight from YouTube's image
/// server by ID, so they keep working even if page layouts change.
struct VideoItem: Identifiable, Hashable, Codable {
    let id: String
    let title: String
    let channel: String
    var channelID: String? = nil
    var duration: String? = nil
    var published: Date? = nil
    /// Set only for a video handed over from the official YouTube app.
    var startAt: Double? = nil
    var fromYouTubeApp: Bool? = nil
    /// The feed's own picture (16:9, sharp) and its "views · age" line, when known.
    var picture: URL? = nil
    var detail: String? = nil
    /// A Short: plays in the vertical Shorts player.
    var isShort: Bool? = nil
    /// gapL: live right now (a red LIVE badge in place of the length).
    var isLive: Bool? = nil

    /// The same video without the hand-over details, for history and lists.
    var plain: VideoItem {
        var copy = self
        copy.startAt = nil
        copy.fromYouTubeApp = nil
        return copy
    }

    /// Old 4:3 picture with black bands; only a last resort.
    var thumbnail: URL {
        URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")!
    }

    /// Sharp 16:9 pictures, best first: the feed's own, then YouTube's 1280x720
    /// and 320x180 versions (every video has the last; not all have the first).
    var pictures: [URL] {
        var list: [URL] = []
        if let picture { list.append(picture) }
        list.append(URL(string: "https://i.ytimg.com/vi/\(id)/hq720.jpg")!)
        list.append(URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg")!)
        return list
    }
}

/// A channel you follow. Stored on the Apple TV only; no Google account involved.
struct Channel: Identifiable, Hashable, Codable {
    let id: String          // the UC… channel ID
    let name: String
    var avatar: URL? = nil
}
