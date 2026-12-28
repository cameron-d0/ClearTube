import Foundation

/// Search through YouTube's own internal API (the one youtube.com uses), signed out.
/// Results are found by walking the whole reply for video entries rather than
/// following a fixed path, so a layout shuffle on YouTube's side rarely breaks it.
enum YouTubeSearch {
    enum Failure: LocalizedError {
        case http(Int)
        var errorDescription: String? {
            switch self {
            case .http(let code): return "YouTube search answered with HTTP \(code)."
            }
        }
    }

    static let webClientVersion = "2.20260708.00.00"
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    /// gap11: Shorts come back separately, for their own row and the vertical player.
    struct Results {
        var channels: [Channel] = []; var videos: [VideoItem] = []; var shorts: [VideoItem] = []
        /// gapS: the token for the next page of results, if YouTube offered one.
        var more: String? = nil
    }

    /// One search returns both: channels (for subscribing) and videos.
    static func search(_ query: String) async throws -> Results {
        async let videos = request(query, params: nil)
        async let channels = request(query, params: "EgIQAg%3D%3D")   // YouTube's "channels only" filter
        let v = try await videos
        let c = try? await channels
        let all = parse(v)
        // gapS: the whole first page of channels (20, checked 14 Dec 2026), not 6.
        return Results(channels: Array(parseChannels(c ?? [String: Any]()).prefix(20)),
                       videos: all.filter { $0.isShort != true }, shorts: all.filter { $0.isShort == true },
                       more: continuation(v))
    }

    /// gapS: the next page of a search, from the token of the page before.
    /// (checked 14 Dec 2026: each page holds about 20 videos, 25 Shorts and one next token.)
    static func more(_ token: String) async throws -> Results {
        let json = try await request(nil, params: nil, continuation: token)
        let all = parse(json)
        return Results(videos: all.filter { $0.isShort != true }, shorts: all.filter { $0.isShort == true },
                       more: continuation(json))
    }

    /// gapS: continuationItemRenderer.continuationEndpoint.continuationCommand.token.
    /// A search page holds exactly one (checked 14 Dec 2026, three pages deep).
    static func continuation(_ json: Any) -> String? {
        var token: String?
        walk(json) { dict in
            guard let r = dict["continuationItemRenderer"] as? [String: Any],
                  let cmd = (r["continuationEndpoint"] as? [String: Any])?["continuationCommand"] as? [String: Any],
                  let t = cmd["token"] as? String, !t.isEmpty else { return }
            token = t
        }
        return token
    }

    private static func request(_ query: String?, params: String?, continuation: String? = nil) async throws -> Any {
        var request = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/search?prettyPrint=false")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        let region = Locale.current.region?.identifier ?? "US"
        var body: [String: Any] = [
            "context": ["client": ["clientName": "WEB", "clientVersion": webClientVersion, "hl": language, "gl": region]],
        ]
        if let query { body["query"] = query }
        if let continuation { body["continuation"] = continuation }
        if let params { body["params"] = params.removingPercentEncoding }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure.http(status) }
        return try JSONSerialization.jsonObject(with: data)
    }

    /// Channel entries (`channelRenderer`) in a search reply.
    static func parseChannels(_ json: Any) -> [Channel] {
        var out: [Channel] = []
        var seen = Set<String>()
        walk(json) { dict in
            guard let r = dict["channelRenderer"] as? [String: Any],
                  let id = r["channelId"] as? String, !seen.contains(id) else { return }
            seen.insert(id)
            var avatar: URL?
            if let thumbs = (r["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]],
               var s = thumbs.last?["url"] as? String {
                if s.hasPrefix("//") { s = "https:" + s }
                avatar = URL(string: s)
            }
            out.append(Channel(id: id, name: text(r["title"]) ?? "Channel", avatar: avatar))
        }
        return out
    }

    /// Pulls video entries out of a search or browse reply. Handles both the older
    /// `videoRenderer` shape and the newer `lockupViewModel` shape.
    static func parse(_ json: Any) -> [VideoItem] {
        var items: [VideoItem] = []
        var seen = Set<String>()

        walk(json) { dict in
            if let r = dict["videoRenderer"] as? [String: Any],
               let id = r["videoId"] as? String, !seen.contains(id) {
                seen.insert(id)
                var item = VideoItem(
                    id: id,
                    title: text(r["title"]) ?? "Untitled",
                    channel: text(r["ownerText"]) ?? text(r["longBylineText"]) ?? "",
                    channelID: browseID(r["ownerText"]),
                    duration: text(r["lengthText"]))
                // gap11: a Short listed as a plain video links to /shorts/ or a reel endpoint.
                let nav = r["navigationEndpoint"] as? [String: Any]
                let url = ((nav?["commandMetadata"] as? [String: Any])?["webCommandMetadata"] as? [String: Any])?["url"] as? String
                if nav?["reelWatchEndpoint"] != nil || url?.hasPrefix("/shorts/") == true { item.isShort = true }
                // gapL: live now: badge BADGE_STYLE_TYPE_LIVE_NOW (checked 14 Dec 2026; no lengthText then),
                // or a LIVE time overlay.
                let badges = (r["badges"] as? [[String: Any]] ?? []).compactMap { ($0["metadataBadgeRenderer"] as? [String: Any])?["style"] as? String }
                let overlays = (r["thumbnailOverlays"] as? [[String: Any]] ?? []).compactMap { ($0["thumbnailOverlayTimeStatusRenderer"] as? [String: Any])?["style"] as? String }
                if badges.contains("BADGE_STYLE_TYPE_LIVE_NOW") || overlays.contains("LIVE") { item.isLive = true }
                items.append(item)
            } else if let r = dict["lockupViewModel"] as? [String: Any],
                      r["contentType"] as? String == "LOCKUP_CONTENT_TYPE_VIDEO",
                      let id = r["contentId"] as? String, !seen.contains(id) {
                seen.insert(id)
                let meta = (r["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
                let title = (meta?["title"] as? [String: Any])?["content"] as? String
                var channel = ""
                if let rows = ((meta?["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any])?["metadataRows"] as? [[String: Any]],
                   let parts = rows.first?["metadataParts"] as? [[String: Any]],
                   let first = (parts.first?["text"] as? [String: Any])?["content"] as? String {
                    channel = first
                }
                items.append(VideoItem(id: id, title: title ?? "Untitled", channel: channel, duration: nil))
            } else if let r = dict["shortsLockupViewModel"] as? [String: Any],
                      let id = shortID(r), !seen.contains(id) {
                // gap11: the Shorts shelf in search replies (checked 14 Dec 2026: 25 per reply).
                seen.insert(id)
                let meta = r["overlayMetadata"] as? [String: Any]
                let title = (meta?["primaryText"] as? [String: Any])?["content"] as? String
                let detail = ((meta?["secondRow"] as? [String: Any])?["metadataParts"] as? [[String: Any]])?
                    .compactMap { ($0["text"] as? [String: Any])?["content"] as? String }.joined(separator: " · ")
                var item = VideoItem(id: id, title: title ?? "Short", channel: "")
                item.detail = detail
                item.isShort = true
                items.append(item)
            } else if let r = dict["reelItemRenderer"] as? [String: Any],
                      let id = r["videoId"] as? String, id.count == 11, !seen.contains(id) {
                seen.insert(id)   // gap11: the older Shorts shape
                var item = VideoItem(id: id, title: text(r["headline"]) ?? "Short", channel: "")
                item.isShort = true
                items.append(item)
            }
        }
        return items
    }

    /// gap11: a Shorts lockup's video ID: onTap's reelWatchEndpoint, else its entityId
    /// ("shorts-shelf-item-<id>").
    private static func shortID(_ r: [String: Any]) -> String? {
        let tap = (r["onTap"] as? [String: Any])?["innertubeCommand"] as? [String: Any]
        if let id = (tap?["reelWatchEndpoint"] as? [String: Any])?["videoId"] as? String, id.count == 11 { return id }
        if let e = r["entityId"] as? String, e.hasPrefix("shorts-shelf-item-") {
            let id = String(e.dropFirst("shorts-shelf-item-".count))
            if id.count == 11 { return id }
        }
        return nil
    }

    /// Accepts a pasted or typed YouTube link and returns its video ID.
    static func videoID(fromLink input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed.contains("://") ? trimmed : "https://\(trimmed)"),
              let host = comps.host, host.contains("youtu") else { return nil }
        if let v = comps.queryItems?.first(where: { $0.name == "v" })?.value { return v }
        let parts = comps.path.split(separator: "/").map(String.init)
        if host.contains("youtu.be") { return parts.first }
        if let i = parts.firstIndex(where: { ["shorts", "live", "embed"].contains($0) }), i + 1 < parts.count {
            return parts[i + 1]
        }
        return nil
    }

    private static func walk(_ node: Any, _ visit: ([String: Any]) -> Void) {
        if let dict = node as? [String: Any] {
            visit(dict)
            for value in dict.values { walk(value, visit) }
        } else if let array = node as? [Any] {
            for value in array { walk(value, visit) }
        }
    }

    /// The channel ID behind a byline link (runs[0].navigationEndpoint.browseEndpoint.browseId).
    private static func browseID(_ node: Any?) -> String? {
        guard let runs = (node as? [String: Any])?["runs"] as? [[String: Any]],
              let nav = runs.first?["navigationEndpoint"] as? [String: Any],
              let browse = nav["browseEndpoint"] as? [String: Any] else { return nil }
        return browse["browseId"] as? String
    }

    private static func text(_ node: Any?) -> String? {
        guard let dict = node as? [String: Any] else { return nil }
        if let s = dict["simpleText"] as? String { return s }
        if let runs = dict["runs"] as? [[String: Any]] {
            return runs.compactMap { $0["text"] as? String }.joined()
        }
        return dict["content"] as? String
    }
}
