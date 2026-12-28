import AVFoundation
import Foundation

/// Twitch, signed out. Recipe: anonymous PlaybackAccessToken from gql.twitch.tv with the public
/// web Client-ID, then the usher master playlist.
enum Twitch {
    static let clientID = "kimne78kx3ncx6brgo4mv6wki5h1ko"
    static let tokenQueryHash = "ed230aa1e33e07eebb8928504583da78a5173989fadfb1ac94be06a04f3cdbe9"
    /// Tried in order. Twitch changes which ones carry ads; tonight all did.
    static let playerTypes = ["popout", "embed", "site"]

    enum Failure: LocalizedError {
        case offline(String), noToken, http(Int)
        var errorDescription: String? {
            switch self {
            case .offline(let login): return "\(login) isn't live right now."
            case .noToken: return "Twitch didn't give a viewing ticket."
            case .http(let c): return "Twitch answered with HTTP \(c)."
            }
        }
    }

    /// More viewer types to try at the same time. Twitch decides the opening ad
    /// per session and type; often one of these starts straight on the live stream.
    static let extraTypes = ["picture-by-picture", "autoplay", "thunderdome", "frontpage"]

    /// Opens a session for several viewer types at once and keeps the first whose
    /// newest piece is already live (no opening ad to sit through). If every one
    /// starts with an ad, uses the first that worked, as before.
    static func masterPlaylist(login: String) async throws -> (url: URL, text: String) {
        // -twitchtype <type>: test one viewer type alone (e.g. site), to see its opening ad.
        let types = AutoTest.value("-twitchtype").map { [$0] } ?? playerTypes
        return try await withThrowingTaskGroup(of: (Int, URL, String, Bool)?.self) { group in
            for (i, type) in types.enumerated() {
                group.addTask {
                    do {
                        let m = try await session(login: login, playerType: type)
                        let clean = (try? await startsLive(master: m.url, text: m.text)) ?? false
                        AutoTest.log("twitch: \(type) session \(clean ? "starts live" : "starts with an ad")")
                        return (i, m.url, m.text, clean)
                    } catch Failure.offline(let l) {
                        throw Failure.offline(l)
                    } catch {
                        return nil
                    }
                }
            }
            var fallback: (Int, URL, String)?
            for try await result in group {
                guard let r = result else { continue }
                let (i, url, text, clean) = r
                if clean {
                    group.cancelAll()
                    AutoTest.log("twitch: using \(types[i]), no opening ad")
                    return (url, text)
                }
                if fallback == nil || i < fallback!.0 { fallback = (i, url, text) }
            }
            guard let f = fallback else { throw Failure.noToken }
            return (f.1, f.2)
        }
    }

    /// Viewer types kept in reserve for mid-roll breaks, best first, as the
    /// TwitchAdSolutions "vaft" script (v37) uses them: embed and popout carry the
    /// full quality ladder, autoplay (Android platform) is 360p. picture-by-picture
    /// (our old single backup) offered only 160p/360p, so the 1080p main had no
    /// matching quality and the frame was held instead (T2 fake break, 11 Dec).
    static let backupTypes: [(String, String)] = [("embed", "web"), ("popout", "web"), ("autoplay", "android")]   // (viewer type, platform)

    /// One reserve session of the given viewer type.
    static func backupMaster(login: String, playerType: String, platform: String) async throws -> (url: URL, text: String) {
        try await session(login: login, playerType: playerType, platform: platform)
    }

    /// Whether this session's best quality already ends in live pieces.
    private static func startsLive(master: URL, text: String) async throws -> Bool {
        guard let line = text.split(separator: "\n").first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
              let variant = URL(string: String(line), relativeTo: master)?.absoluteURL else { return false }
        let (data, resp) = try await URLSession.shared.data(from: variant)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        let (_, ads, endsInAd) = TwitchFilter.filter(String(decoding: data, as: UTF8.self), base: variant)
        return !endsInAd && ads == 0
    }

    /// One viewing session: ticket for this viewer type, then its master playlist.
    private static func session(login: String, playerType type: String, platform: String = "web") async throws -> (url: URL, text: String) {
        let (sig, token) = try await accessToken(login: login, playerType: type, platform: platform)
        var c = URLComponents(string: "https://usher.ttvnw.net/api/v2/channel/hls/\(login).m3u8")!
        c.queryItems = [
            .init(name: "sig", value: sig), .init(name: "token", value: token),
            .init(name: "allow_source", value: "true"), .init(name: "player_backend", value: "mediaplayer"),
            .init(name: "playlist_include_framerate", value: "true"),
            .init(name: "supported_codecs", value: "h264"),   // Apple TV HD decodes H.264 only
            .init(name: "p", value: String(Int.random(in: 0..<10_000_000))),
        ]
        // `+` in the token must be encoded or usher rejects the signature.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let url = c.url!
        let (data, resp) = try await URLSession.shared.data(from: url)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 { throw Failure.offline(login) }
        guard code == 200 else { throw Failure.http(code) }
        return (url, String(decoding: data, as: UTF8.self))
    }

    private static func accessToken(login: String, playerType: String, platform: String = "web") async throws -> (String, String) {
        var req = URLRequest(url: URL(string: "https://gql.twitch.tv/gql")!)
        req.httpMethod = "POST"
        req.setValue(clientID, forHTTPHeaderField: "Client-ID")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "operationName": "PlaybackAccessToken",
            "extensions": ["persistedQuery": ["version": 1, "sha256Hash": tokenQueryHash]],
            "variables": ["isLive": true, "login": login, "isVod": false, "vodID": "",
                          "playerType": playerType, "platform": platform],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.http((resp as? HTTPURLResponse)?.statusCode ?? 0) }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let tok = (json?["data"] as? [String: Any])?["streamPlaybackAccessToken"] as? [String: Any],
              let sig = tok["signature"] as? String, let value = tok["value"] as? String else {
            throw Failure.noToken
        }
        return (sig, value)
    }
}

/// Twitch stitches ads into the live playlist. This hands Apple's player a
/// filtered copy of every playlist refresh with ad pieces removed.
/// Ad pieces: `#EXTINF:<dur>,<title>` whose title isn't "live" (e.g. "Amazon|…"),
/// and `#EXT-X-DATERANGE` with CLASS "twitch-stitched-ad". Low-latency prefetch
/// hints are dropped too (they can point into an ad break).
final class TwitchFilter: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "cleartwitch"

    let asset: AVURLAsset
    private let master: URL
    private var variants: [Int: URL] = [:]
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "cleartube.twitch")

    private var newestIsAd = false
    /// Discontinuity bookkeeping per quality (see `Numbering`).
    private var numbering: [String: Numbering] = [:]
    /// Distinct ad pieces seen in the raw (unfiltered) playlists: the control
    /// that shows an ad really was there when the screen showed none.
    private var adURIsSeen = Set<String>()
    var adPiecesSeen: Int { lock.withLock { adURIsSeen.count } }
    /// Twitch's ad state belongs to the session usher created for this master
    /// playlist, so we fetch the master once and reuse it; a second fetch would
    /// start a new session with a new opening ad.
    private var masterText: String?

    /// Mid-roll backup: another session opened after playback starts (so its own
    /// opening ad is long over by the first mid-roll). While the main session is in
    /// a break, its live pieces are served instead, renumbered to line up.
    /// Opens one reserve session of the given (viewer type, platform).
    var backupProvider: (@Sendable (String, String) async throws -> (url: URL, text: String))?
    /// Reserve sessions in order of preference: viewer type and its qualities by name.
    private struct Backup { let type: String; let variants: [String: URL] }
    private var backups: [Backup] = []
    private var backupTasks: [Task<Void, Never>] = []
    private var backupStarted = false
    private var onBackup = Set<String>()      // main quality paths now fed from the backup
    private var lastServed: [String: Int] = [:]   // newest sequence number served, per quality
    private var heldSince: Date?

    /// Opens the backup session in the background, once.
    func prepareBackup() {
        let go = lock.withLock { () -> Bool in
            if backupStarted || backupProvider == nil { return false }
            backupStarted = true
            return true
        }
        guard go, let provider = backupProvider else { return }
        let opener = Task { [weak self] in
            for (type, platform) in Twitch.backupTypes {
                guard let self, !Task.isCancelled else { return }
                let started = Date()
                guard let m = try? await provider(type, platform) else { AutoTest.log("twitch: backup \(type) failed to open"); continue }
                let vs = Dictionary(Self.renditions(m.text, base: m.url).map { ($0.name, $0.url) }, uniquingKeysWith: { a, _ in a })
                lock.withLock { self.backups.append(Backup(type: type, variants: vs)) }
                AutoTest.log("twitch: backup \(type) ready, qualities \(vs.keys.sorted())")
                // Keep it refreshing through its own opening ad, so it is live before a mid-roll.
                let poll = Task { await TwitchWarm.pollUntilLive(m, login: "backup \(type)", started: started) }
                lock.withLock { self.backupTasks.append(poll) }
            }
        }
        lock.withLock { backupTasks.append(opener) }
    }

    /// Stops the reserve sessions' background work when the stream closes
    /// (it went on polling Twitch for up to 90 s per reserve after close).
    func stopBackups() {
        let tasks = lock.withLock { () -> [Task<Void, Never>] in let t = backupTasks; backupTasks = []; return t }
        tasks.forEach { $0.cancel() }
    }

    /// The quality height in a rendition name ("720p60" is 720; "chunked" is the source).
    static func height(ofRendition name: String) -> Int {
        if name == "chunked" { return 10_000 }
        return Int(name.prefix { $0.isNumber }) ?? 0
    }

    /// The same quality by name, else the nearest at or below it, else the lowest.
    static func matching(_ name: String, in variants: [String: URL]) -> (name: String, url: URL)? {
        if let u = variants[name] { return (name: name, url: u) }
        let want = height(ofRendition: name)
        let sorted = variants.sorted { height(ofRendition: $0.key) < height(ofRendition: $1.key) }
        if let below = sorted.last(where: { height(ofRendition: $0.key) <= want }) { return (name: below.key, url: below.value) }
        return sorted.first.map { (name: $0.key, url: $0.value) }
    }

    /// Each quality in a master playlist: its name (VIDEO="720p60", else NAME or
    /// RESOLUTION) and its playlist URL, in order.
    static func renditions(_ master: String, base: URL) -> [(name: String, url: URL)] {
        var out: [(name: String, url: URL)] = []
        var name = ""
        func attr(_ key: String, _ line: String) -> String? {
            guard let r = line.range(of: key + "=") else { return nil }
            var v = line[r.upperBound...]
            if v.hasPrefix("\"") { v = v.dropFirst(); return String(v.prefix { $0 != "\"" }) }
            return String(v.prefix { $0 != "," })
        }
        for raw in master.split(separator: "\n") {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                name = attr("VIDEO", line) ?? attr("NAME", line) ?? attr("RESOLUTION", line) ?? ""
            } else if !line.isEmpty, !line.hasPrefix("#"), let u = URL(string: line, relativeTo: base)?.absoluteURL {
                out.append((name: name.isEmpty ? "#\(out.count)" : name, url: u))
                name = ""
            }
        }
        return out
    }

    /// Each piece's sequence number, wall-clock time (EXT-X-PROGRAM-DATE-TIME,
    /// carried forward by durations) and whether it is an ad.
    static func pieceTimes(_ playlist: String) -> [(seq: Int, date: Date?, isAd: Bool)] {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        var out: [(seq: Int, date: Date?, isAd: Bool)] = []
        var seq = 0, next: Date?, pending: Date?, dur = 0.0, isAd = false
        for raw in playlist.split(separator: "\n") {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") { seq = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0 }
            else if line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") {
                let s = String(line.dropFirst("#EXT-X-PROGRAM-DATE-TIME:".count))
                pending = iso.date(from: s) ?? isoPlain.date(from: s)
            } else if line.hasPrefix("#EXTINF:") {
                let body = line.dropFirst("#EXTINF:".count)
                dur = Double(body.prefix { $0 != "," }) ?? 0
                let title = body.split(separator: ",", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
                isAd = !title.isEmpty && !title.hasPrefix("live")
            } else if !line.isEmpty, !line.hasPrefix("#") {
                let d = pending ?? next
                out.append((seq: seq + out.count, date: d, isAd: isAd))
                next = d.map { $0.addingTimeInterval(dur) }
                pending = nil; isAd = false
            }
        }
        return out
    }

    /// How far to renumber the backup so its pieces match the main session's
    /// numbers for the same moment: by wall-clock time, else by newest number.
    static func backupOffset(mainRaw: String, backupRaw: String) -> (offset: Int, how: String)? {
        let main = pieceTimes(mainRaw), backup = pieceTimes(backupRaw)
        if let anchor = main.last(where: { !$0.isAd && $0.date != nil }), let at = anchor.date,
           let match = backup.filter({ !$0.isAd && $0.date != nil })
               .min(by: { abs($0.date!.timeIntervalSince(at)) < abs($1.date!.timeIntervalSince(at)) }),
           abs(match.date!.timeIntervalSince(at)) < 3 {
            return (anchor.seq - match.seq, "time")
        }
        guard let m = newestSequence(mainRaw), let b = newestSequence(backupRaw) else { return nil }
        return (m - b, "newest number")
    }

    /// The newest media sequence number in a playlist.
    static func newestSequence(_ playlist: String) -> Int? {
        var first: Int?
        var count = 0
        for raw in playlist.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") { first = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) }
            else if !line.isEmpty && !line.hasPrefix("#") { count += 1 }
        }
        guard let first, count > 0 else { return nil }
        return first + count - 1
    }

    static func shiftSequence(_ playlist: String, by offset: Int) -> String {
        playlist.split(separator: "\n", omittingEmptySubsequences: false).map { raw -> String in
            let line = String(raw)
            guard line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:"), let n = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) else { return line }
            return "#EXT-X-MEDIA-SEQUENCE:\(n + offset)"
        }.joined(separator: "\n")
    }

    /// True while the newest pieces in the playlist are ads (updated each refresh).
    var inAdBreak: Bool { lock.withLock { newestIsAd } }

    init(master: URL, text: String) {
        self.master = master
        self.masterText = text
        asset = AVURLAsset(url: URL(string: "\(Self.scheme)://live/master.m3u8")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    /// A new asset over the same Twitch session (the master is cached, so no new
    /// opening ad), for rebuilding a player that stopped for good.
    func freshAsset() -> AVURLAsset {
        let a = AVURLAsset(url: URL(string: "\(Self.scheme)://live/master.m3u8?r=\(UUID().uuidString)")!)
        a.resourceLoader.setDelegate(self, queue: queue)
        return a
    }

    func resourceLoader(_ loader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = request.request.url, url.scheme == Self.scheme else { return false }
        Task {
            do {
                let data: Data
                if url.lastPathComponent == "master.m3u8" {
                    data = try await rewrittenMaster()
                } else if let i = Int(url.deletingPathExtension().lastPathComponent), let real = lock.withLock({ variants[i] }) {
                    data = try await filteredMedia(real, index: i)
                } else {
                    throw URLError(.fileDoesNotExist)
                }
                request.dataRequest?.respond(with: data)
                request.finishLoading()
            } catch {
                request.finishLoading(with: error)
            }
        }
        return true
    }

    private func fetch(_ url: URL) async throws -> String {
        let (data, resp) = try await URLSession.shared.data(from: url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return String(decoding: data, as: UTF8.self)
    }

    /// Points each quality's playlist at our scheme so its refreshes come here.
    private func rewrittenMaster() async throws -> Data {
        let cached = lock.withLock { masterText }
        let text: String
        if let cached { text = cached } else { text = try await fetch(master) }
        lock.withLock { masterText = text }
        var out: [String] = []
        var index = 0
        var map: [Int: URL] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if !line.isEmpty, !line.hasPrefix("#"), let real = URL(string: line, relativeTo: master)?.absoluteURL {
                map[index] = real
                out.append("\(Self.scheme)://live/\(index).m3u8")
                index += 1
            } else {
                out.append(line)
            }
        }
        lock.withLock { variants = map }
        return Data(out.joined(separator: "\n").utf8)
    }

    /// -twitchfakebreak N (test): from 60 s after this stream opened, treat the
    /// main session as in an ad break for N seconds, to exercise the backup.
    private static let fakeBreak: Double? = AutoTest.value("-twitchfakebreak").flatMap(Double.init)
    private let opened = Date()
    private var fakeLogged = (on: false, off: false)
    /// For the request guard: true while a -twitchfakebreak window is open.
    var inFakeBreak: Bool { fakeBreakNow }
    private var fakeBreakNow: Bool {
        guard let n = Self.fakeBreak else { return false }
        let t = Date().timeIntervalSince(opened)
        let on = t >= 60 && t < 60 + n
        lock.withLock {
            if on && !fakeLogged.on { fakeLogged.on = true; AutoTest.log("twitch: fake break started (\(Int(n)) s, -twitchfakebreak)") }
            if !on && fakeLogged.on && !fakeLogged.off { fakeLogged.off = true; AutoTest.log("twitch: fake break ended") }
        }
        return on
    }

    private func filteredMedia(_ url: URL, index: Int) async throws -> Data {
        let raw = try await fetch(url)
        var n = lock.withLock { numbering[url.path] ?? Numbering() }
        let key = url.path
        // Main session in a break: try the backup session's same quality.
        let mainAd = fakeBreakNow || Self.filter(raw, base: url).2
        if mainAd, let fromBackup = await backupMedia(for: key, index: index, mainRaw: raw, numbering: &n) {
            lock.withLock { numbering[key] = n; newestIsAd = false }
            return Data(fromBackup.utf8)
        }
        let wasOnBackup = lock.withLock { onBackup.remove(key) != nil }
        if !mainAd, wasOnBackup, let last = lock.withLock({ lastServed[key] }) {
            n.marked.insert(last + 1)   // back to the main session: new timeline
            AutoTest.log("twitch: main session live again, left the backup (quality \(index))")
        }
        if mainAd {
            lock.withLock { if heldSince == nil { heldSince = Date(); AutoTest.log("twitch: held frame, every session in a break") } }
        } else if let since = lock.withLock({ () -> Date? in let s = heldSince; heldSince = nil; return s }) {
            AutoTest.log("twitch: held frame lasted \(Int(Date().timeIntervalSince(since))) s")
        }
        let (text, ads, endsInAd) = Self.filter(raw, base: url, numbering: &n)
        lock.withLock { numbering[url.path] = n; if let s = Self.newestSequence(text) { lastServed[key] = s } }
        let adURIs = Self.adURIs(raw, base: url)
        let (changed, total) = lock.withLock { () -> (Bool, Int) in
            let before = adURIsSeen.count
            adURIsSeen.formUnion(adURIs)
            let c = newestIsAd != endsInAd || adURIsSeen.count != before
            newestIsAd = endsInAd
            return (c, adURIsSeen.count)
        }
        if changed {
            AutoTest.log("twitch: raw playlist has \(ads) ad pieces now, newest is ad: \(endsInAd), ad pieces removed so far (all qualities): \(total)")
        }
        return Data(text.utf8)
    }

    /// The backup session's pieces for this quality, renumbered to follow on from
    /// the main session, or nil if there is no backup or it is in a break too.
    private func backupMedia(for key: String, index: Int, mainRaw: String, numbering n: inout Numbering) async -> String? {
        let (list, masterText) = lock.withLock { (backups, self.masterText ?? "") }
        let names = Self.renditions(masterText, base: master).map(\.name)
        guard index < names.count else { return nil }
        // The first reserve session that is live (no ad) at this quality, or nearest.
        struct Found { let type: String; let name: String; let url: URL; let raw: String; let lineUp: (offset: Int, how: String) }
        var found: Found?
        for backup in list {
            guard let m = Self.matching(names[index], in: backup.variants),
                  let braw = try? await fetch(m.url), !Self.filter(braw, base: m.url).2,
                  let lineUp = Self.backupOffset(mainRaw: mainRaw, backupRaw: braw) else { continue }
            found = Found(type: backup.type, name: m.name, url: m.url, raw: braw, lineUp: lineUp)
            break
        }
        guard let found else { return nil }
        let (b, braw, lineUp) = (found.url, found.raw, found.lineUp)
        let (offset, how) = (lineUp.offset, lineUp.how)
        let shifted = Self.shiftSequence(braw, by: offset)
        let first = lock.withLock { onBackup.insert(key).inserted }
        if first, let last = lock.withLock({ lastServed[key] }) {
            n.marked.insert(last + 1)   // switching session: new timeline
            AutoTest.log("twitch: mid-roll on main, switched to backup \(found.type) (\(names[index]) -> \(found.name), lined up by \(how), offset \(offset))")
        }
        let (text, _, _) = Self.filter(shifted, base: b, numbering: &n)
        if let s = Self.newestSequence(text) { lock.withLock { lastServed[key] = s } }
        return text
    }

    /// Pure function so it can be tested. Returns the cleaned playlist, how many
    /// ad pieces were in the window, and whether the newest piece is an ad.
    ///
    /// Keeps only the newest unbroken run of live pieces, with the media sequence
    /// number of its first piece. Removing pieces from the middle would renumber
    /// the ones after them and confuse the player between refreshes; this way the
    /// numbering stays true. During a break the list stops growing, the player
    /// holds at the live edge, and it jumps to live when the break ends.
    /// Which pieces carry EXT-X-DISCONTINUITY, by media sequence number, kept
    /// across refreshes of one quality. HLS requires a tag to stay on its piece
    /// while the piece is listed, and, once it scrolls off the top, to be counted
    /// in EXT-X-DISCONTINUITY-SEQUENCE. Without this the tag we add after a break
    /// vanished when the ads scrolled off, and AVPlayer lost the picture (black or
    /// frozen) while still reporting "playing".
    struct Numbering {
        var marked = Set<Int>()
        var scrolledOff = 0
    }

    static func filter(_ playlist: String, base: URL) -> (String, Int, Bool) {
        var n = Numbering()
        return filter(playlist, base: base, numbering: &n)
    }

    static func filter(_ playlist: String, base: URL, numbering n: inout Numbering) -> (String, Int, Bool) {
        struct Piece { var tags: [String]; var uri: String; var isAd: Bool }
        var header: [String] = []
        var pieces: [Piece] = []
        var tags: [String] = []
        var isAd = false
        var firstSequence = 0
        var inSegments = false

        for raw in playlist.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line == "#EXT-X-ENDLIST" { continue }
            if line.hasPrefix("#EXT-X-TWITCH-PREFETCH") { continue }
            if line.hasPrefix("#EXT-X-DATERANGE") && line.contains("stitched-ad") { continue }
            if line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE:") { continue }   // we number our own
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                firstSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
                continue
            }
            if line.hasPrefix("#EXTINF") {
                inSegments = true
                let title = line.split(separator: ",", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
                isAd = !title.isEmpty && !title.hasPrefix("live")
                tags.append(line)
            } else if line.hasPrefix("#") {
                if inSegments || line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME") || line.hasPrefix("#EXT-X-DISCONTINUITY") {
                    tags.append(line)
                } else {
                    header.append(line)
                }
            } else {
                pieces.append(Piece(tags: tags, uri: URL(string: line, relativeTo: base)?.absoluteString ?? line, isAd: isAd))
                tags = []
                isAd = false
            }
        }

        let adCount = pieces.filter(\.isAd).count
        let newestIsAd = pieces.last?.isAd ?? false
        // Newest unbroken run of live pieces.
        var runEnd = pieces.count
        while runEnd > 0 && pieces[runEnd - 1].isAd { runEnd -= 1 }
        var runStart = runEnd
        while runStart > 0 && !pieces[runStart - 1].isAd { runStart -= 1 }
        if runEnd == 0 { runStart = pieces.count; runEnd = pieces.count }   // all ads: empty, numbering moves forward
        let kept = pieces[runStart..<runEnd]

        let disc = "#EXT-X-DISCONTINUITY"
        // Remember discontinuities: Twitch's own on live pieces, and the jump back
        // to live on the first live piece after ads.
        for (i, p) in pieces.enumerated() where !p.isAd {
            if p.tags.contains(disc) || (i > 0 && pieces[i - 1].isAd) { n.marked.insert(firstSequence + i) }
        }
        let first = firstSequence + runStart
        let gone = n.marked.filter { $0 < first }
        n.scrolledOff += gone.count
        n.marked.subtract(gone)

        var out = header
        out.append("#EXT-X-MEDIA-SEQUENCE:\(first)")
        if n.scrolledOff > 0 { out.append("#EXT-X-DISCONTINUITY-SEQUENCE:\(n.scrolledOff)") }
        for (i, p) in kept.enumerated() {
            if n.marked.contains(first + i) { out.append(disc) }
            out += p.tags.filter { $0 != disc }
            out.append(p.uri)
        }
        return (out.joined(separator: "\n") + "\n", adCount, newestIsAd)
    }

    /// URIs of ad pieces in a raw playlist (same rule as `filter`).
    static func adURIs(_ playlist: String, base: URL) -> Set<String> {
        var out = Set<String>()
        var isAd = false
        for raw in playlist.split(separator: "\n") {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF") {
                let title = line.split(separator: ",", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
                isAd = !title.isEmpty && !title.hasPrefix("live")
            } else if !line.isEmpty && !line.hasPrefix("#") {
                if isAd { out.insert(URL(string: line, relativeTo: base)?.absoluteString ?? line) }
                isAd = false
            }
        }
        return out
    }

    /// Before showing anything, keep the session's playlist refreshing until the
    /// opening ad has passed, so playback starts on the live stream. Measured on
    /// 10 Dec: every viewer type got a ~30 s opening ad, then the session stayed clean.
    func waitForLive(progress: @escaping @Sendable (Int) -> Void) async throws {
        _ = try await rewrittenMaster()
        guard let first = lock.withLock({ variants.sorted { $0.key < $1.key }.last?.value }) else { return }
        let start = Date()
        while Date().timeIntervalSince(start) < 90 {
            try Task.checkCancellation()
            let raw = try await fetch(first)
            let (_, ads, endsInAd) = Self.filter(raw, base: first)
            lock.withLock { adURIsSeen.formUnion(Self.adURIs(raw, base: first)) }
            AutoTest.log("twitch: pre-start check, raw playlist has \(ads) ad pieces, newest is ad: \(endsInAd)")
            if !endsInAd { return }
            progress(Int(Date().timeIntervalSince(start)))
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }
}

/// Twitch plays its opening ad to each new viewing session, in real time from
/// when the session opens (measured 10 Dec: about 30 s, then the session stays
/// clean). So ClearTube opens the session early: when the Twitch page shows your
/// channels and when you rest on one. By the time you press, the opening ad has
/// usually run out unseen. Sessions are kept for 15 minutes, so going back to a
/// channel you just watched reuses its session and gets no new opening ad.
@MainActor
enum TwitchWarm {
    private struct Entry { let task: Task<(url: URL, text: String), Error>; let started: Date }
    private static var entries: [String: Entry] = [:]
    /// The session before the current one, used while the new one's own opening ad runs.
    private static var previous: [String: Entry] = [:]
    /// Renewed after this long (the viewing ticket lasts longer).
    static let renewAfter: TimeInterval = 9 * 60
    static let keepFor: TimeInterval = 15 * 60
    /// A new session is past its opening ad after about this long (measured 11 Dec: 30 s).
    static let adTime: TimeInterval = 35
    static let maxChannels = 15
    /// False while ClearTube is in the background (no renewing then).
    static var appActive = true

    /// Warms that come from looking around (resting on a tile, a typed name, the
    /// top of the directory), not from your followed list: at most this many an hour.
    static let lookAroundPerHour = 30
    private static var lookAround: [Date] = []

    /// A warm for a channel you might not follow, within the hourly cap. Names are
    /// letters, digits and _ only, as for Watch and Follow.
    static func warmOnRest(_ login: String, reason: String) {
        let l = login.lowercased()
        guard l.count >= 3, l.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return }
        if let e = entries[l], Date().timeIntervalSince(e.started) < renewAfter { return }
        lookAround.removeAll { Date().timeIntervalSince($0) > 3600 }
        guard lookAround.count < lookAroundPerHour else {
            AutoTest.log("twitch: warm for \(l) (\(reason)) skipped, \(lookAroundPerHour) an hour reached")
            return
        }
        lookAround.append(Date())
        AutoTest.log("twitch: warm for \(l) (\(reason)), \(lookAround.count) this hour")
        warm(l)
    }

    /// Opens a session for this channel now, unless a recent one exists. Twitch's
    /// opening ad runs out in real time, with no polling needed (measured 11 Dec).
    static func warm(_ login: String) {
        if let e = entries[login], Date().timeIntervalSince(e.started) < renewAfter { return }
        if let old = entries[login] { previous[login] = old }
        AutoTest.log("twitch: opening a session early for \(login)")
        let started = Date()
        let task = Task { try await Twitch.masterPlaylist(login: login) }
        entries[login] = Entry(task: task, started: started)
        // -twitchpoll (tests only): measure when this session's opening ad ends.
        // Off by default: playback doesn't need it (measured 11 Dec).
        if CommandLine.arguments.contains("-twitchpoll") {
            Task { if let m = try? await task.value { await pollUntilLive(m, login: login, started: started) } }
        }
        if entries.count > maxChannels + 3, let oldest = entries.min(by: { $0.value.started < $1.value.started })?.key {
            entries[oldest] = nil
            previous[oldest] = nil
        }
    }

    /// At launch and every 9 minutes while ClearTube is on screen: a session for
    /// every followed channel that is live, so each is past its opening ad by the
    /// time you get to it.
    static func keepFollowedReady(_ logins: () -> [String], active: () -> Bool) async {
        while !Task.isCancelled {
            if active() {
                let follows = logins()
                if !follows.isEmpty {
                    let live = await TwitchLive.live(follows).prefix(maxChannels)
                    AutoTest.log("twitch: keeping \(live.count) live followed channels ready (cap \(maxChannels))")
                    for c in live { warm(c.id) }
                }
            }
            try? await Task.sleep(nanoseconds: UInt64(renewAfter * 1_000_000_000))
        }
    }

    static func pollUntilLive(_ m: (url: URL, text: String), login: String, started: Date) async {
        let variants = m.text.split(separator: "\n").filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard let last = variants.last, let lowest = URL(string: String(last), relativeTo: m.url)?.absoluteURL else { return }
        while Date().timeIntervalSince(started) < 90, !Task.isCancelled {
            guard let (data, resp) = try? await URLSession.shared.data(from: lowest),
                  (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
            let (_, ads, endsInAd) = TwitchFilter.filter(String(decoding: data, as: UTF8.self), base: lowest)
            if !endsInAd {
                AutoTest.log("twitch: early session for \(login) is live after \(Int(Date().timeIntervalSince(started))) s (\(ads) ad pieces in window)")
                return
            }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
        }
    }

    // MARK: -twitchdeck (tests only, measure): a followed live channel you rest on
    // on Home gets its player built and playing muted on the hidden layer (Deck),
    // past the opening ad, so the press only has to show it. One at a time; dropped
    // 5 s after focus leaves unless the press took it.
    static let deckOn = CommandLine.arguments.contains("-twitchdeck")
    private static var deckWanted: String?
    private static var deck: (login: String, filter: TwitchFilter, player: AVPlayer, readyAt: Date)?

    static func prepareDeck(_ login: String) {
        guard deckOn, deckWanted != login, deck?.login != login else { return }
        if let d = deck { dropDeck(d.login, now: true) }
        deckWanted = login
        let began = Date()
        AutoTest.log("twitch: deck building for \(login)")
        Task {
            do {
                let master = try await session(login)
                let f = TwitchFilter(master: master.url, text: master.text)
                f.backupProvider = { type, platform in try await Twitch.backupMaster(login: login, playerType: type, platform: platform) }
                try await f.waitForLive { _ in }
                guard deckWanted == login else { f.stopBackups(); AutoTest.log("twitch: deck for \(login) no longer wanted"); return }
                let player = AVPlayer(playerItem: AVPlayerItem(asset: f.asset))
                player.isMuted = true
                player.play()
                deck = (login, f, player, Date())
                Deck.shared.show(player)
                AutoTest.log("twitch: deck playing muted for \(login), \(String(format: "%.1f", Date().timeIntervalSince(began))) s after the rest")
            } catch {
                if deckWanted == login { deckWanted = nil }
                AutoTest.log("twitch: deck for \(login) failed: \(error.localizedDescription)")
            }
        }
    }

    /// Focus left the tile: drop it in 5 s (now: true drops at once).
    static func dropDeck(_ login: String, now: Bool = false) {
        guard deckOn else { return }
        Task {
            if !now { try? await Task.sleep(nanoseconds: 5_000_000_000) }
            if deckWanted == login { deckWanted = nil }
            guard let d = deck, d.login == login else { return }
            deck = nil
            d.player.pause()
            d.player.replaceCurrentItem(with: nil)
            d.filter.stopBackups()
            Deck.shared.release(d.player)
            AutoTest.log("twitch: deck for \(login) dropped")
        }
    }

    /// Any YouTube press or startNow: no second player may keep playing (fix41b).
    static func dropDeckNow() {
        guard deckOn else { return }
        deckWanted = nil
        guard let d = deck else { return }
        deck = nil
        d.player.pause()
        d.player.replaceCurrentItem(with: nil)
        d.filter.stopBackups()
        Deck.shared.release(d.player)
        AutoTest.log("twitch: deck for \(d.login) dropped for a YouTube press")
    }

    /// The press: the deck's player and filter, if it is this channel's.
    static func takeDeck(_ login: String) -> (filter: TwitchFilter, player: AVPlayer, age: TimeInterval)? {
        guard let d = deck, d.login == login, d.player.currentItem != nil else { return nil }
        deck = nil
        deckWanted = nil
        return (d.filter, d.player, Date().timeIntervalSince(d.readyAt))
    }

    /// The channel's session: one opened early and past its opening ad if there is
    /// one, else the newest, else a new one.
    static func session(_ login: String) async throws -> (url: URL, text: String) {
        warm(login)
        var pick = entries[login]
        if let e = pick, Date().timeIntervalSince(e.started) < adTime,
           let old = previous[login], Date().timeIntervalSince(old.started) < keepFor {
            pick = old   // the renewed session is still in its opening ad
        }
        guard let e = pick else { return try await Twitch.masterPlaylist(login: login) }
        do {
            let m = try await e.task.value
            AutoTest.log("twitch: using the session opened \(Int(Date().timeIntervalSince(e.started))) s ago")
            return m
        } catch {
            entries[login] = nil   // offline or refused: don't keep a failure
            previous[login] = nil
            throw error
        }
    }
}
