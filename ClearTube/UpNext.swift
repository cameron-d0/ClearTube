import SwiftUI

/// gap9: what plays next. A playlist plays through in its own order; otherwise
/// YouTube's suggestions, for your account when signed in and signed out otherwise
/// (signed-out viewing used to have no Up next and no autoplay at all).
enum UpNext {
    /// Settings: "Autoplay the next video" (on unless switched off).
    static let autoplayKey = "cleartube.autoplay"
    static var autoplayOn: Bool { UserDefaults.standard.object(forKey: autoplayKey) as? Bool ?? true }

    /// The playlist a video was started from, so the ones after it come next.
    @MainActor private static var queue: [VideoItem] = []

    /// A press on a video in a playlist page: the page's videos, in order.
    @MainActor static func playInOrder(_ list: [VideoItem]) {
        queue = list.filter { $0.isShort != true }
        AutoTest.log("upnext: playlist of \(queue.count) set")
    }

    /// A press anywhere else: suggestions again, not the last playlist's tail.
    @MainActor static func clear() {
        if !queue.isEmpty { AutoTest.log("upnext: playlist cleared") }
        queue = []
    }

    /// What comes after `id`: the rest of its playlist, else YouTube's suggestions.
    @MainActor static func list(after id: String, account: Account) async -> [VideoItem] {
        if let i = queue.firstIndex(where: { $0.id == id }), i + 1 < queue.count {
            AutoTest.log("upnext: \(queue.count - i - 1) more from the playlist")
            return Array(queue[(i + 1)...])
        }
        if account.isSignedIn, let token = try? await account.accessToken() {
            return (try? await TVFeed.upNext(after: id, token: token)) ?? []
        }
        // Silent test runs keep their 3:20 request spacing: this extra request only
        // goes in them with -signedoutupnext.
        if Pace.testRun && !CommandLine.arguments.contains("-signedoutupnext") {
            AutoTest.log("upnext: signed-out suggestions skipped in a test run (add -signedoutupnext)")
            return []
        }
        do {
            let list = try await signedOut(after: id)
            AutoTest.log("upnext: \(list.count) suggestions (signed out)")
            return list
        } catch {
            AutoTest.log("upnext: signed-out suggestions failed: \(error.localizedDescription)")
            return []
        }
    }

    /// The watch page's suggestions column, signed out (WEB client, as comments use).
    /// Checked 14 Dec 2026: 20 `lockupViewModel` videos under
    /// contents.twoColumnWatchNextResults.secondaryResults, read by YouTubeSearch.parse.
    static func signedOut(after id: String) async throws -> [VideoItem] {
        // gap9c (needs fix62): paced like the signed-in Up next request.
        guard await Pace.waitForTurn("upnext signed out") else {
            // r3: a cancel (screen closed) is a cancel; running out the 240 s limit is a timeout.
            if Task.isCancelled { throw CancellationError() }
            AutoTest.log("upnext signed out: held by pace for 240 s, gave up")
            throw URLError(.timedOut)
        }
        let body: [String: Any] = ["context": ["client": [
            "clientName": "WEB", "clientVersion": Comments.clientVersion,
            "hl": Locale.current.language.languageCode?.identifier ?? "en",
            "gl": Locale.current.region?.identifier ?? "US",
        ]], "videoId": id]
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/next?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        let column = ((json["contents"] as? [String: Any])?["twoColumnWatchNextResults"] as? [String: Any])?["secondaryResults"]
        return YouTubeSearch.parse(column ?? json).filter { $0.id != id && $0.isShort != true }
    }
}

private struct PlaylistOrderKey: EnvironmentKey { static let defaultValue: [VideoItem] = [] }
extension EnvironmentValues {
    /// gap9: set by playlist pages to every video loaded on the page, in order (all
    /// shelves, so pages scrolled in later count too); empty elsewhere.
    var playlistOrder: [VideoItem] {
        get { self[PlaylistOrderKey.self] }
        set { self[PlaylistOrderKey.self] = newValue }
    }
}
