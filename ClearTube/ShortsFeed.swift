import Foundation

/// More Shorts after the ones in a row, from YouTube's Shorts sequence (the
/// same "next Short" list the Shorts player on the web uses). Signed in when
/// possible, so it follows your account; signed out otherwise.
enum ShortsFeed {
    struct Page { var ids: [String]; var next: String? }

    private static let clientVersion = Comments.clientVersion

    /// The Shorts that follow `videoID`.
    static func after(_ videoID: String, token: String?) async -> Page? {
        guard let first = await post("reel/reel_item_watch",
                                     ["playerRequest": ["videoId": videoID], "params": "CAUwAg%3D%3D",
                                      "disablePlayerResponse": true], token: token),
              let seq = first["sequenceContinuation"] as? String else {
            AutoTest.log("shorts feed: no sequence for \(videoID)")
            return nil
        }
        return await sequence(["sequenceParams": seq], token: token)
    }

    /// The next page of the same sequence.
    static func more(_ continuation: String, token: String?) async -> Page? {
        await sequence(["continuation": continuation], token: token)
    }

    private static func sequence(_ extra: [String: Any], token: String?) async -> Page? {
        guard let json = await post("reel/reel_watch_sequence", extra, token: token) else { return nil }
        var ids: [String] = []
        for e in Comments.findAll(json["entries"] as Any, key: "reelWatchEndpoint") {
            if let id = (e as? [String: Any])?["videoId"] as? String, id.count == 11, !ids.contains(id) { ids.append(id) }
        }
        let next = Comments.findAll(json["continuationEndpoint"] as Any, key: "continuationCommand")
            .compactMap { ($0 as? [String: Any])?["token"] as? String }.first
        AutoTest.log("shorts feed: \(ids.count) more Shorts, \(next == nil ? "no further page" : "more available")")
        return Page(ids: ids, next: next)
    }

    /// Tries signed in first, then signed out if YouTube refuses the account token here.
    private static func post(_ path: String, _ extra: [String: Any], token: String?) async -> [String: Any]? {
        let tries: [String?] = token == nil ? [nil] : [token, nil]
        for auth in tries {
            var body: [String: Any] = ["context": ["client": [
                "clientName": "WEB", "clientVersion": clientVersion,
                "hl": Locale.current.language.languageCode?.identifier ?? "en",
                "gl": Locale.current.region?.identifier ?? "US",
            ]]]
            for (k, v) in extra { body[k] = v }
            var r = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/\(path)?prettyPrint=false")!)
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let auth { r.setValue("Bearer \(auth)", forHTTPHeaderField: "Authorization") }
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
            Pace.note()
            guard let reply = try? await URLSession.shared.data(for: r) else { continue }
            let (data, resp) = reply
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            AutoTest.log("shorts feed: \(path) \(auth == nil ? "signed out" : "signed in") -> HTTP \(code)")
            if code == 200, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return json }
            if auth == nil { return nil }
        }
        return nil
    }
}
