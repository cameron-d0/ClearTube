import Foundation

/// gap5: changes to your own YouTube account from the TV: subscribe, like, Watch later.
/// The same TV-interface requests YouTube's TV apps make, with the signed-in token
/// (TVHTML5 context from TVFeed.body). Each call throws on anything but HTTP 200.
enum AccountActions {
    /// gap5b: Settings switch "Send likes, subscriptions and Watch later to my YouTube
    /// account". On by default. Off: Subscribe uses ClearTube's own list; Like and Watch later are hidden.
    static let writesKey = "cleartube.account.writes"
    /// gap5b-r4: on unless turned off in Settings.
    static var writesOn: Bool { UserDefaults.standard.object(forKey: writesKey) as? Bool ?? true }

    private static func send(_ path: String, _ extra: [String: Any], token: String) async throws -> [String: Any] {
        let (status, json) = try await TVAuth.post("https://www.youtube.com/youtubei/v1/\(path)?prettyPrint=false",
                                                   TVFeed.body(extra), token: token)
        guard status == 200 else {
            let message = (json["error"] as? [String: Any])?["message"] as? String ?? ""
            AutoTest.log("account action: \(path) failed, HTTP \(status) \(message)")
            throw TVAuth.Failure.http(status, message)
        }
        AutoTest.log("account action: \(path) ok")
        return json
    }

    /// Subscribe to (or unsubscribe from) a UC… channel.
    static func subscribe(_ channelID: String, _ on: Bool, token: String) async throws {
        _ = try await send(on ? "subscription/subscribe" : "subscription/unsubscribe", ["channelIds": [channelID]], token: token)
    }

    /// Like a video, or take the like away.
    static func like(_ videoID: String, _ on: Bool, token: String) async throws {
        _ = try await send(on ? "like/like" : "like/removelike", ["target": ["videoId": videoID]], token: token)
    }

    /// Add a video to Watch later, or take it out.
    static func watchLater(_ videoID: String, _ add: Bool, token: String) async throws {
        let action: [String: Any] = add ? ["action": "ACTION_ADD_VIDEO", "addedVideoId": videoID]
                                        : ["action": "ACTION_REMOVE_VIDEO_BY_VIDEO_ID", "removedVideoId": videoID]
        _ = try await send("browse/edit_playlist", ["playlistId": "WL", "actions": [action]], token: token)
    }

    /// Whether the account is subscribed to a channel, read from the channel's own page.
    /// Both shapes YouTube uses: subscribeButtonRenderer.subscribed, and the newer
    /// subscriptionStateEntity.subscribed. nil when the page says neither.
    static func isSubscribed(_ channelID: String, token: String) async -> Bool? {
        guard let json = try? await send("browse", ["browseId": channelID], token: token) else {
            AutoTest.log("account: subscribed state of \(channelID) unknown (request failed)")   // r3: the reason, here
            return nil
        }
        if let on = subscribedState(in: json, channelID: channelID) { return on }
        AutoTest.log("account: subscribed state of \(channelID) unknown (no subscribe state in the reply)")
        return nil
    }

    /// gapC v2: the subscribed state in a channel browse reply; nil (unknown) when it isn't there.
    /// Also read from the channel page's own reply, so opening a channel sends one browse.
    static func subscribedState(in json: Any, channelID: String) -> Bool? {
        for r in Comments.findAll(json, key: "subscribeButtonRenderer") {
            if let d = r as? [String: Any], let on = d["subscribed"] as? Bool,
               (d["channelId"] as? String).map({ $0 == channelID }) ?? true { return on }
        }
        for e in Comments.findAll(json, key: "subscriptionStateEntity") {
            if let on = (e as? [String: Any])?["subscribed"] as? Bool { return on }
        }
        return nil
    }
}
