import Foundation

/// L4 probe (test only, -probeguide): ONE signed-in TVHTML5 /guide request, to learn
/// whether YouTube's TV client returns its left sidebar (the 2026 "zylon" left nav: Search,
/// Home, Subscriptions, Library, channel shortcuts, topic pages, Settings) for this account,
/// and in what shape. Logs, in reply order, each entry's renderer, title, icon type and
/// browse id; never links or the token. The whole reply is saved under -dumpfeeds.
/// Does nothing without the flag or when signed out.
enum GuideProbe {
    @MainActor static func run() async {
        guard let account = Account.shared, account.isSignedIn else {
            AutoTest.log("guide probe: not signed in, nothing sent"); return
        }
        guard let token = try? await account.accessToken() else {
            AutoTest.log("guide probe: no access token, nothing sent"); return
        }
        guard await Pace.waitForTurn("probe guide") else { AutoTest.log("guide probe: held by pace, nothing sent"); return }
        AutoTest.log("guide probe: signed-in TVHTML5 /guide (one request)")
        guard let reply = try? await TVAuth.post("https://www.youtube.com/youtubei/v1/guide?prettyPrint=false", TVFeed.body([:]), token: token) else {
            AutoTest.log("guide probe: request failed (no answer)"); return
        }
        let (status, json) = reply
        AutoTest.log("guide probe: HTTP \(status), top-level keys \(json.keys.sorted().joined(separator: ","))")

        var n = 0
        func text(_ v: Any?) -> String? {
            guard let d = v as? [String: Any] else { return v as? String }
            if let s = d["simpleText"] as? String { return s }
            if let runs = d["runs"] as? [[String: Any]] { return runs.compactMap { $0["text"] as? String }.joined() }
            return nil
        }
        func browseID(_ d: [String: Any]) -> String? {
            let nav = d["navigationEndpoint"] as? [String: Any] ?? d["endpoint"] as? [String: Any] ?? d["command"] as? [String: Any]
            return (nav?["browseEndpoint"] as? [String: Any])?["browseId"] as? String
                ?? (nav?.keys.first.map { "(\($0))" })
        }
        func walk(_ node: Any, path: String) {
            if let d = node as? [String: Any] {
                for (k, v) in d {
                    if let r = v as? [String: Any], k.hasSuffix("Renderer") || k.hasSuffix("ViewModel"),
                       let title = text(r["formattedTitle"] ?? r["title"] ?? r["label"]) {
                        n += 1
                        let icon = (r["icon"] as? [String: Any])?["iconType"] as? String ?? "-"
                        let thumb = r["thumbnail"] != nil ? " thumb" : ""
                        AutoTest.log("guide probe: #\(n) \(path)/\(k) \"\(title)\" icon \(icon) browse \(browseID(r) ?? "-")\(thumb)")
                    }
                    walk(v, path: k.hasSuffix("Renderer") ? k : path)
                }
            } else if let a = node as? [Any] {
                for v in a { walk(v, path: path) }
            }
        }
        walk(json, path: "root")
        AutoTest.log("guide probe: \(n) titled entries")

        if CommandLine.arguments.contains("-dumpfeeds"),
           let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
           let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
            let url = dir.appendingPathComponent("guide.json")
            try? data.write(to: url)
            AutoTest.log("guide probe: saved \(url.path)")
        }
    }
}
