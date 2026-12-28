import Foundation

/// gap7 probe (test only, -probeplayer <videoID>): ONE signed-in TVHTML5 /player
/// request with the app's own account token, to learn whether the account can get
/// streams for an age-restricted / members-only video and whether that reply carries
/// ad fields. Logs shapes and counts only, never links or the token. Does nothing
/// without the flag or when signed out.
enum PlayerProbe {
    @MainActor static func run(_ videoID: String) async {
        guard let account = Account.shared, account.isSignedIn else {
            AutoTest.log("probe: not signed in, nothing sent"); return
        }
        guard let token = try? await account.accessToken() else {
            AutoTest.log("probe: no access token, nothing sent"); return
        }
        // r3: inside Pace like every automatic request (the token refresh above, if one
        // was needed, counts as a youtube.com request too).
        guard await Pace.waitForTurn("probe player") else { AutoTest.log("probe: held by pace, nothing sent"); return }
        AutoTest.log("probe: signed-in TVHTML5 /player for \(videoID) (one request)")
        let body = TVFeed.body(["videoId": videoID, "contentCheckOk": true, "racyCheckOk": true])
        guard let reply = try? await TVAuth.post("https://www.youtube.com/youtubei/v1/player?prettyPrint=false", body, token: token) else {
            AutoTest.log("probe: request failed (no answer)"); return
        }
        let status = reply.0, json = reply.1
        let play = json["playabilityStatus"] as? [String: Any]
        let streaming = json["streamingData"] as? [String: Any]
        let formats = (streaming?["formats"] as? [[String: Any]]) ?? []
        let adaptive = (streaming?["adaptiveFormats"] as? [[String: Any]]) ?? []
        let all = formats + adaptive
        let withURL = all.filter { $0["url"] != nil }.count
        let withCipher = all.filter { $0["signatureCipher"] != nil || $0["cipher"] != nil }.count
        func count(_ k: String) -> String {
            if let a = json[k] as? [Any] { return "\(a.count)" }
            return json[k] == nil ? "absent" : "present"
        }
        AutoTest.log("probe: HTTP \(status), playability \(play?["status"] as? String ?? "-") (\(play?["reason"] as? String ?? "-"))")
        AutoTest.log("probe: streamingData \(streaming == nil ? "absent" : "present"), formats \(formats.count), adaptive \(adaptive.count) (\(withURL) direct url, \(withCipher) signatureCipher), hls \(streaming?["hlsManifestUrl"] != nil ? "yes" : "no"), serverAbr \(streaming?["serverAbrStreamingUrl"] != nil ? "yes" : "no")")
        AutoTest.log("probe: ad fields: adPlacements \(count("adPlacements")), playerAds \(count("playerAds")), adSlots \(count("adSlots")), adBreakHeartbeatParams \(json["adBreakHeartbeatParams"] == nil ? "absent" : "present")")
        AutoTest.log("probe: videoDetails id \((json["videoDetails"] as? [String: Any])?["videoId"] as? String ?? "-"), top-level keys \(json.keys.sorted().joined(separator: ","))")
    }

    /// gapV probe (test only, -probelive <videoID>): is YouTube's live stream DVR-capable?
    /// ONE signed-out visionOS /player request (the client the app plays with), then, if it
    /// carries an HLS master, the master and its first variant playlist (two manifest
    /// requests to YouTube's video servers). Logs fields, counts and durations only, never links.
    @MainActor static func live(_ videoID: String) async {
        guard await Pace.waitForTurn("probe live") else { AutoTest.log("probelive: held by pace, nothing sent"); return }
        AutoTest.log("probelive: visionOS /player for \(videoID) (one request, then up to two manifests)")
        let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        var r = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(ua, forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = [
            "context": ["client": ["clientName": "VISIONOS", "clientVersion": "1.02", "deviceMake": "Apple",
                                   "deviceModel": "RealityDevice17,1", "osName": "visionOS", "osVersion": "26.5.23O471",
                                   "hl": "en", "gl": Locale.current.region?.identifier ?? "US"]],
            "videoId": videoID, "contentCheckOk": true, "racyCheckOk": true,
        ]
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let reply = try? await URLSession.shared.data(for: r),
              let json = (try? JSONSerialization.jsonObject(with: reply.0)) as? [String: Any] else {
            AutoTest.log("probelive: request failed (no answer)"); return
        }
        let details = json["videoDetails"] as? [String: Any]
        let streaming = json["streamingData"] as? [String: Any]
        let play = json["playabilityStatus"] as? [String: Any]
        let live = (play?["liveStreamability"] as? [String: Any])?["liveStreamabilityRenderer"] as? [String: Any]
        func f(_ k: String) -> String { details?[k].map { "\($0)" } ?? "-" }
        AutoTest.log("probelive: HTTP \((reply.1 as? HTTPURLResponse)?.statusCode ?? 0), playability \(play?["status"] as? String ?? "-"), isLive \(f("isLive")), isLiveDvrEnabled \(f("isLiveDvrEnabled")), isLiveContent \(f("isLiveContent")), isPostLiveDvr \(f("isPostLiveDvr")), liveChunkReadahead \(f("liveChunkReadahead"))")
        AutoTest.log("probelive: streamingData hls \(streaming?["hlsManifestUrl"] != nil ? "yes" : "no"), dash \(streaming?["dashManifestUrl"] != nil ? "yes" : "no"), adaptive \((streaming?["adaptiveFormats"] as? [Any])?.count ?? 0), liveStreamability keys \(live.map { $0.keys.sorted().joined(separator: ",") } ?? "-")")
        guard let hls = (streaming?["hlsManifestUrl"] as? String).flatMap(URL.init(string:)),
              let mreply = try? await URLSession.shared.data(from: hls) else { return }
        let master = String(decoding: mreply.0, as: UTF8.self).components(separatedBy: "\n")
        let variants = master.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        AutoTest.log("probelive: master \(variants.count) variants")
        guard let first = variants.first.flatMap({ URL(string: $0, relativeTo: hls) }),
              let vreply = try? await URLSession.shared.data(from: first) else { return }
        let lines = String(decoding: vreply.0, as: UTF8.self).components(separatedBy: "\n")
        let durations = lines.filter { $0.hasPrefix("#EXTINF:") }
            .compactMap { Double($0.dropFirst(8).split(separator: ",").first ?? "") }
        let target = lines.first { $0.hasPrefix("#EXT-X-TARGETDURATION:") }?.dropFirst(22) ?? "-"
        let type = lines.first { $0.hasPrefix("#EXT-X-PLAYLIST-TYPE:") }?.dropFirst(21) ?? "none"
        AutoTest.log("probelive: variant \(durations.count) segments, window \(Int(durations.reduce(0, +))) s, target \(target) s, type \(type), endlist \(lines.contains("#EXT-X-ENDLIST") ? "yes" : "no"), program-date-time \(lines.contains { $0.hasPrefix("#EXT-X-PROGRAM-DATE-TIME") } ? "yes" : "no")")
    }
}
