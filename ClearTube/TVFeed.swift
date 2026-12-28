import Foundation

/// Your signed-in feeds, read through YouTube's TV interface (the same requests
/// YouTube's own TV apps make). Like search, replies are walked for known item
/// shapes instead of following one fixed path, so layout shuffles rarely break it.
enum TVFeed {
    /// What a row can hold.
    enum Tile: Identifiable, Hashable {
        case video(VideoItem)
        case playlist(id: String, title: String, thumbnail: URL?, subtitle: String)
        case channel(Channel)

        var id: String {
            switch self {
            case .video(let v): return "v:" + v.id
            case .playlist(let id, _, _, _): return "p:" + id
            case .channel(let c): return "c:" + c.id
            }
        }
    }

    struct Shelf: Identifiable, Hashable {
        let id: Int
        let title: String
        var tiles: [Tile]
        /// More items for this row, fetched when you reach its end.
        var continuation: String? = nil
    }

    /// Sponsored items and promos are dropped wherever they appear.
    static let adKeys: Set<String> = ["adSlotRenderer", "inFeedAdLayoutRenderer", "promotedVideoRenderer",
                                      "promotedSparklesWebRenderer", "statementBannerRenderer", "adSlotAndLayoutViewModel",
                                      "bannerPromoRenderer", "brandVideoShelfRenderer", "brandVideoSingletonRenderer"]

    struct Page {
        var shelves: [Shelf]
        var continuation: String?
        /// Your subscribed channels, when the page lists them (Subscriptions does).
        var channels: [ChannelTab] = []
        /// gapC v2: on a channel's page (a UC browse), your subscribed state from the same
        /// reply; nil when the reply doesn't say.
        var subscribed: Bool? = nil
    }

    /// One channel in Subscriptions' channel list: opens that channel's videos.
    struct ChannelTab: Identifiable, Hashable {
        var id: String { params }
        let name: String
        let avatar: URL?
        let browseID: String
        let params: String
        var asChannel: Channel { Channel(id: params, name: name, avatar: avatar) }
    }

    /// Well-known pages.
    static let home = "default"            // the TV home screen (falls back to FEwhat_to_watch)
    static let subscriptions = "FEsubscriptions"
    static let history = "FEhistory"
    static let watchLater = "VLWL"
    static let liked = "VLLL"
    static let playlists = "FEplaylist_aggregation"

    static func browse(_ browseID: String, params: String? = nil, token: String?) async throws -> Page {   // gapC2: nil = signed out
        var query: [String: Any] = ["browseId": browseID]
        if let params { query["params"] = params }
        var page = try await request(query, token: token)
        if browseID == home, page.shelves.isEmpty {
            page = try await request(["browseId": "FEwhat_to_watch"], token: token)
        }
        return page
    }

    static func more(_ continuation: String, token: String?) async throws -> Page {
        try await request(["continuation": continuation], token: token)
    }

    /// Videos YouTube suggests after this one ("up next"), for your account.
    static func upNext(after videoID: String, token: String) async throws -> [VideoItem] {
        // fix62: a YouTube request like any other: Pace sees it and spaces it.
        guard await Pace.waitForTurn("upnext") else { throw CancellationError() }
        let (status, json) = try await TVAuth.post("https://www.youtube.com/youtubei/v1/next?prettyPrint=false",
                                                   body(["videoId": videoID]), token: token)
        guard status == 200 else { throw TVAuth.Failure.http(status, "") }
        return parse(json).shelves.flatMap(\.tiles).compactMap {
            if case .video(let v) = $0, v.id != videoID { return v } else { return nil }
        }
    }

    static func body(_ extra: [String: Any]) -> [String: Any] {
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        let region = Locale.current.region?.identifier ?? "US"
        var b: [String: Any] = ["context": ["client": [
            "clientName": "TVHTML5", "clientVersion": TVAuth.clientVersion, "hl": language, "gl": region,
            "userAgent": TVAuth.userAgent,
            "tvAppInfo": ["appQuality": "TV_APP_QUALITY_FULL_ANIMATION", "zylonLeftNav": true],
        ]]]
        for (k, v) in extra { b[k] = v }
        return b
    }

    private static func request(_ extra: [String: Any], token: String?) async throws -> Page {
        let (status, json) = try await TVAuth.post("https://www.youtube.com/youtubei/v1/browse?prettyPrint=false",
                                                   body(extra), token: token)
        guard status == 200 else { throw TVAuth.Failure.http(status, (json["error"] as? [String: Any])?["message"] as? String ?? "") }
        AutoTest.log("feed: \(extra["browseId"] ?? "more") -> \(parse(json).shelves.map { "\($0.title):\($0.tiles.count)" })")
        if CommandLine.arguments.contains("-dumpfeeds"),
           let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
           let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
            let name = "feed-\((extra["browseId"] as? String) ?? "more-\(Int(Date().timeIntervalSince1970))").json"
            try? data.write(to: dir.appendingPathComponent(name))
            AutoTest.log("feed: saved \(dir.appendingPathComponent(name).path)")
        }
        var page = parse(json)
        if let id = extra["browseId"] as? String, id.hasPrefix("UC") {
            page.subscribed = AccountActions.subscribedState(in: json, channelID: id)
            // gapR: a channel's Shorts tiles carry no channel (checked 14 Dec 2026); on its own
            // page it's this one, so "right for more" in the Shorts player can offer it.
            let name = Comments.findAll(json, key: "channelHeaderRenderer").lazy
                .compactMap { text(($0 as? [String: Any])?["title"]) }.first
            for s in page.shelves.indices {
                page.shelves[s].tiles = page.shelves[s].tiles.map { t in
                    guard case .video(var v) = t, v.channelID == nil else { return t }
                    v.channelID = id
                    if v.channel.isEmpty, let name { v = VideoItem(id: v.id, title: v.title, channel: name, channelID: id,
                                                                  duration: v.duration, published: v.published,
                                                                  startAt: v.startAt, fromYouTubeApp: v.fromYouTubeApp,
                                                                  picture: v.picture, detail: v.detail, isShort: v.isShort,
                                                                  isLive: v.isLive) }
                    return .video(v)
                }
            }
        }
        return page
    }

    // MARK: Parsing

    /// Rows become shelves; loose items (a grid, a playlist) become one untitled shelf.
    static func parse(_ json: Any) -> Page {
        var shelves: [Shelf] = []
        var loose: [Tile] = []
        var seen = Set<String>()
        var continuation: String?

        func collect(_ node: Any, into tiles: inout [Tile], seen local: inout Set<String>, next: inout String?) {
            if let d = node as? [String: Any] {
                if next == nil, let c = continuationToken(d) { next = c }
                if let t = tile(d) {
                    if !local.contains(t.id) { local.insert(t.id); tiles.append(t) }
                    return
                }
                for (k, v) in d where !adKeys.contains(k) { collect(v, into: &tiles, seen: &local, next: &next) }
            } else if let a = node as? [Any] {
                for v in a { collect(v, into: &tiles, seen: &local, next: &next) }
            }
        }

        func walk(_ node: Any) {
            if let d = node as? [String: Any] {
                if continuation == nil, let c = continuationToken(d) { continuation = c }
                for key in ["shelfRenderer", "richShelfRenderer", "reelShelfRenderer", "gridShelfViewModel"] {
                    if let shelf = d[key] as? [String: Any] {
                        var tiles: [Tile] = []
                        var local = Set<String>()
                        var next: String?
                        collect(shelf, into: &tiles, seen: &local, next: &next)
                        if !tiles.isEmpty {
                            shelves.append(Shelf(id: shelves.count, title: shelfTitle(shelf) ?? "", tiles: tiles, continuation: next))
                        }
                        return
                    }
                }
                if let t = tile(d) {
                    if !seen.contains(t.id) { seen.insert(t.id); loose.append(t) }
                    return
                }
                for (k, v) in d where !adKeys.contains(k) { walk(v) }
            } else if let a = node as? [Any] {
                for v in a { walk(v) }
            }
        }

        walk(json)
        if !loose.isEmpty { shelves.append(Shelf(id: shelves.count, title: "", tiles: loose)) }
        // Rows without a heading continue the same list (Subscriptions sends its
        // feed as many three-item rows), so they become one grid.
        var merged: [Shelf] = []
        var shown = Set<String>()
        for var s in shelves {
            if s.title.isEmpty { s.tiles = s.tiles.filter { !shown.contains($0.id) } }   // no repeats in the feed grid
            if s.tiles.isEmpty { continue }
            shown.formUnion(s.tiles.map(\.id))
            if s.title.isEmpty, let k = merged.firstIndex(where: { $0.title.isEmpty }) {
                // all untitled rows join the first one, even across a titled row like Shorts
                let have = Set(merged[k].tiles.map(\.id))
                merged[k].tiles += s.tiles.filter { !have.contains($0.id) }
                merged[k].continuation = s.continuation ?? merged[k].continuation
            } else {
                merged.append(Shelf(id: merged.count, title: s.title, tiles: s.tiles, continuation: s.continuation))
            }
        }
        return Page(shelves: merged, continuation: continuation, channels: channels(in: json))
    }

    /// Channel tabs: a `tabRenderer` with a picture and a browse link (browseId + params).
    private static func channels(in json: Any) -> [ChannelTab] {
        var out: [ChannelTab] = []
        var seen = Set<String>()
        func walk(_ n: Any) {
            if let d = n as? [String: Any] {
                if let tab = d["tabRenderer"] as? [String: Any] {
                    let endpoint = (tab["endpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any]
                    if let avatar = thumbnail(tab["thumbnail"]), let id = endpoint?["browseId"] as? String,
                       let params = endpoint?["params"] as? String, !seen.contains(params) {
                        seen.insert(params)
                        let label = ((tab["accessibility"] as? [String: Any])?["accessibilityData"] as? [String: Any])?["label"] as? String
                        let name = (tab["title"] as? String) ?? text(tab["title"]) ?? label ?? "Channel"
                        out.append(ChannelTab(name: name, avatar: avatar, browseID: id, params: params))
                    }
                    return   // don't descend into the tab's (large) content
                }
                for v in d.values { walk(v) }
            } else if let a = n as? [Any] {
                for v in a { walk(v) }
            }
        }
        walk(json)
        return out
    }

    private static func tile(_ d: [String: Any]) -> Tile? {
        if let r = d["tileRenderer"] as? [String: Any] { return tvTile(r) }
        if let r = (d["videoRenderer"] ?? d["gridVideoRenderer"] ?? d["compactVideoRenderer"] ?? d["playlistVideoRenderer"]) as? [String: Any],
           let id = r["videoId"] as? String {
            return .video(VideoItem(id: id, title: text(r["title"]) ?? "Untitled",
                                    channel: text(r["shortBylineText"]) ?? text(r["ownerText"]) ?? text(r["longBylineText"]) ?? "",
                                    channelID: channelID(r["shortBylineText"] ?? r["ownerText"] ?? r["longBylineText"]),   // gap6
                                    duration: text(r["lengthText"])))
        }
        if let r = d["lockupViewModel"] as? [String: Any], let id = r["contentId"] as? String {
            let meta = (r["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
            let title = (meta?["title"] as? [String: Any])?["content"] as? String ?? "Untitled"
            switch r["contentType"] as? String {
            case "LOCKUP_CONTENT_TYPE_VIDEO": return .video(VideoItem(id: id, title: title, channel: ""))
            case "LOCKUP_CONTENT_TYPE_PLAYLIST": return .playlist(id: id, title: title, thumbnail: nil, subtitle: "")
            default: return nil
            }
        }
        return nil
    }

    /// The TV interface's own item shape.
    private static func tvTile(_ r: [String: Any]) -> Tile? {
        guard let id = r["contentId"] as? String else { return nil }
        let meta = (r["metadata"] as? [String: Any])?["tileMetadataRenderer"] as? [String: Any]
        let title = text(meta?["title"]) ?? "Untitled"
        let lines = lineTexts(meta?["lines"])
        let header = (r["header"] as? [String: Any])?["tileHeaderRenderer"] as? [String: Any]
        let type = r["contentType"] as? String ?? ""
        if type.contains("PLAYLIST") {
            return .playlist(id: id, title: title, thumbnail: thumbnail(header?["thumbnail"]), subtitle: lines.first ?? "")
        }
        if type.contains("CHANNEL") {
            return .channel(Channel(id: id, name: title, avatar: thumbnail(header?["thumbnail"])))
        }
        guard type.contains("VIDEO") || type.contains("SHORTS") || type.isEmpty, id.count == 11 else { return nil }
        // Promoted ("YouTube featured") and Premium-only tiles are left out: they
        // are YouTube's own promotions, and Premium-only videos won't play.
        if contains(r, "BADGE_STYLE_TYPE_PROMOTED") || contains(r["header"] as Any, "Premium") { return nil }
        var duration: String?
        var live = false
        for o in (header?["thumbnailOverlays"] as? [[String: Any]]) ?? [] {
            if let s = o["thumbnailOverlayTimeStatusRenderer"] as? [String: Any] {
                if s["style"] as? String == "LIVE" { live = true } else { duration = text(s["text"]) }   // gapL
            }
        }
        let parts = lineParts(meta?["lines"])
        var video = VideoItem(id: id, title: title, channel: parts.first?.first ?? "", duration: duration)
        video.channelID = channelID(meta?["lines"])   // gap6: for "Go to channel"
        video.picture = thumbnail(header?["thumbnail"])
        if type.contains("SHORTS") { video.isShort = true }
        if live { video.isLive = true }   // gapL: checked 14 Dec 2026, style "LIVE", text "LIVE"
        // Everything after the channel: views and age, e.g. "1.2M views · 3 weeks ago".
        let rest = (parts.first.map { Array($0.dropFirst()) } ?? []) + parts.dropFirst().flatMap { $0 }
        video.detail = rest.isEmpty ? nil : rest.joined(separator: " · ")
        return .video(video)
    }

    /// Whether any string in this part of a reply contains `needle` (picture links skipped).
    private static func contains(_ node: Any, _ needle: String, depth: Int = 0) -> Bool {
        guard depth < 12 else { return false }
        if let s = node as? String { return s.contains(needle) }
        if let d = node as? [String: Any] {
            return d.contains { k, v in k != "url" && k != "thumbnails" && contains(v, needle, depth: depth + 1) }
        }
        if let a = node as? [Any] { return a.contains { contains($0, needle, depth: depth + 1) } }
        return false
    }

    /// gap6: the first UC… channel link in a tile's lines or a byline
    /// (lines[0]…runs[0].navigationEndpoint.browseEndpoint.browseId, as seen
    /// in a feed reply).
    private static func channelID(_ node: Any?) -> String? {
        guard let node else { return nil }
        for b in Comments.findAll(node, key: "browseEndpoint") {
            if let id = (b as? [String: Any])?["browseId"] as? String, id.hasPrefix("UC"), id.count == 24 { return id }
        }
        return nil
    }

    /// Each line's pieces, without the "•" separators YouTube puts between them.
    private static func lineParts(_ node: Any?) -> [[String]] {
        ((node as? [[String: Any]]) ?? []).compactMap { line in
            let items = ((line["lineRenderer"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
            let parts = items.compactMap { text(($0["lineItemRenderer"] as? [String: Any])?["text"]) }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != "•" && $0 != "·" }
            return parts.isEmpty ? nil : parts
        }
    }

    private static func lineTexts(_ node: Any?) -> [String] {
        ((node as? [[String: Any]]) ?? []).compactMap { line in
            let items = ((line["lineRenderer"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
            let parts = items.compactMap { text(($0["lineItemRenderer"] as? [String: Any])?["text"]) }
            return parts.isEmpty ? nil : parts.joined()
        }
    }

    private static func shelfTitle(_ shelf: [String: Any]) -> String? {
        if let t = text(shelf["title"]) { return t }
        var found: String?
        func look(_ n: Any, depth: Int) {
            guard found == nil, depth < 6 else { return }
            if let d = n as? [String: Any] {
                if let t = text(d["title"]) { found = t; return }
                for v in d.values { look(v, depth: depth + 1) }
            } else if let a = n as? [Any] {
                for v in a { look(v, depth: depth + 1) }
            }
        }
        if let h = shelf["headerRenderer"] ?? shelf["header"] { look(h, depth: 0) }
        return found
    }

    private static func continuationToken(_ d: [String: Any]) -> String? {
        if let n = d["nextContinuationData"] as? [String: Any] { return n["continuation"] as? String }
        if let c = d["continuationCommand"] as? [String: Any] { return c["token"] as? String }
        return nil
    }

    private static func thumbnail(_ node: Any?) -> URL? {
        guard let thumbs = (node as? [String: Any])?["thumbnails"] as? [[String: Any]],
              var s = thumbs.last?["url"] as? String else { return nil }
        if s.hasPrefix("//") { s = "https:" + s }
        return URL(string: s)
    }

    static func text(_ node: Any?) -> String? {
        guard let dict = node as? [String: Any] else { return nil }
        if let s = dict["simpleText"] as? String { return s }
        if let runs = dict["runs"] as? [[String: Any]] { return runs.compactMap { $0["text"] as? String }.joined() }
        return dict["content"] as? String
    }
}
