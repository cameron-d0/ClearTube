import AVFoundation
import Foundation

/// Adds videos watched in ClearTube to your YouTube history, the way the official
/// TV app does: once a video has played for a few seconds, ask YouTube (signed in)
/// for its playback-report links, send the "started" report, then a watch-time
/// report every 30 s and when you stop. Off unless switched on in Settings
/// (or -history in tests). Every report is logged.
enum WatchHistory {
    static let key = "reportHistory"
    static var enabled: Bool {
        CommandLine.arguments.contains("-history") || UserDefaults.standard.bool(forKey: key)
    }
    /// Seconds of real playback before anything is reported.
    static let after: Double = 5

    @MainActor
    final class Reporter {
        let videoID: String
        private let cpn: String = {
            let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
            return String((0..<16).map { _ in chars.randomElement()! })
        }()
        private var playbackURL: URL?
        private var watchtimeURL: URL?
        private let started = Date()
        private var lastReported: Double = 0

        init(videoID: String) { self.videoID = videoID }

        /// Runs while the player screen is open; `position` gives the current
        /// playback position, or nil while not playing.
        func run(token: @escaping @MainActor () async throws -> String, position: @escaping @MainActor () -> (Double, Bool)?) async {
            // Wait for real watching.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if let p = position(), p.1, p.0 >= WatchHistory.after { break }
            }
            guard !Task.isCancelled, let t = try? await token(), await links(token: t) else { return }
            let startPos = position()?.0 ?? 0
            await ping(playbackURL, extra: ["cmt": fmt(startPos)], token: t, what: "started")
            lastReported = startPos
            var lastSent = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let p = position() else { continue }
                if p.1, Date().timeIntervalSince(lastSent) >= 30 {
                    await watchtime(to: p.0, token: t)
                    lastSent = Date()
                }
            }
            // Closed: report the last stretch, outside the cancelled task.
            if let p = position(), p.0 > lastReported + 1 {
                let end = p.0
                Task.detached { [self] in await self.watchtime(to: end, token: t) }
            }
        }

        private func watchtime(to pos: Double, token: String) async {
            guard pos > lastReported else { lastReported = pos; return }
            await ping(watchtimeURL, extra: ["st": fmt(lastReported), "et": fmt(pos), "cmt": fmt(pos), "state": "playing"],
                       token: token, what: "watched \(fmt(lastReported))–\(fmt(pos)) s")
            lastReported = pos
        }

        /// The signed-in player response carries this video's report links.
        private func links(token: String) async -> Bool {
            let reply = try? await TVAuth.post("https://www.youtube.com/youtubei/v1/player?prettyPrint=false",
                                               TVFeed.body(["videoId": videoID]), token: token)
            guard let reply, reply.0 == 200,
                  let tracking = reply.1["playbackTracking"] as? [String: Any] else {
                AutoTest.log("history: \(videoID) no report links (signed-in player request failed)")
                return false
            }
            func url(_ k: String) -> URL? {
                ((tracking[k] as? [String: Any])?["baseUrl"] as? String).flatMap(URL.init(string:))
            }
            playbackURL = url("videostatsPlaybackUrl")
            watchtimeURL = url("videostatsWatchtimeUrl")
            AutoTest.log("history: \(videoID) report links \(playbackURL == nil ? "missing" : "ok")/\(watchtimeURL == nil ? "missing" : "ok")")
            return playbackURL != nil
        }

        private func ping(_ base: URL?, extra: [String: String], token: String, what: String) async {
            guard let base, var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return }
            var q = c.queryItems ?? []
            let common = ["ver": "2", "cpn": cpn, "rt": fmt(Date().timeIntervalSince(started)), "lact": "1000",
                          "volume": "100", "muted": "0"]
            for (k, v) in common.merging(extra, uniquingKeysWith: { _, new in new }) {
                q.removeAll { $0.name == k }
                q.append(URLQueryItem(name: k, value: v))
            }
            c.queryItems = q
            guard let url = c.url else { return }
            var r = URLRequest(url: url)
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            r.setValue(TVAuth.userAgent, forHTTPHeaderField: "User-Agent")
            let code = ((try? await URLSession.shared.data(for: r))?.1 as? HTTPURLResponse)?.statusCode ?? 0
            AutoTest.log("history: \(videoID) \(what) -> HTTP \(code)")
        }

        private func fmt(_ x: Double) -> String { String(format: "%.3f", max(0, x)) }
    }
}
