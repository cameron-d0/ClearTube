import AVFoundation
import Combine
import Foundation
import SwiftUI   // fix58: Transaction, withTransaction in bringToFront
#if canImport(UIKit)
import UIKit
#endif
#if os(tvOS)
import AVKit
#endif
import YouTubeKit

/// Gets a video ready while you rest on it, before you press it: asks YouTube for
/// it (one light request on the fast visionOS path) and, when the copy has no ad
/// hold, builds and buffers the player too, so the press only has to show it.
/// Paced so browsing doesn't look like a robot to YouTube, and switched off for
/// the session on any refusal.
///
/// Switches for measuring each step against the old behaviour:
///   -slowprefetch  the old pacing (3 s rest, one per 30 s, 20 an hour)
///   -noprepare     look up only; don't build or buffer the player ahead
///   -testprefetch  allow early lookups in -mute test runs (otherwise held to 180 s)
/// The newest prepared player, kept on a hidden full-size video layer (DeckLayer
/// at the root) so its picture pipeline is warm before the press: unattached, it
/// played 1.6 s before the first frame showed (S1, btPJPFnesV4). One at a time.
/// fix48: the off-main deck check's timer and count, only touched on its own queue.
final class DeckWatch: @unchecked Sendable {
    let timer: DispatchSourceTimer
    var ticks = 0
    var decided = false   // fix55: logSwap's one decision
    init(_ timer: DispatchSourceTimer) { self.timer = timer }
}

/// fix40: one layer view, never rebuilt, moved from the root to the player screen:
/// a new layer on the same player took 1.5 s for its first frame (S1 on fix37).
@MainActor
final class Deck: ObservableObject {
    static let shared = Deck()
    @Published private(set) var player: AVPlayer?
    /// The pressed video, when its player is the one on this layer: the layer is at
    /// the front from the press until Apple's player view shows its first frame.
    @Published private(set) var frontID: String?
    /// fix60: the layer (and the black behind it) is visible only once it holds a
    /// frame, so a press cuts from the page straight to the picture, never to black.
    /// frontID still changes at the press (PlayerScreen reads it when it's made).
    @Published private(set) var shownFront = false
    #if canImport(UIKit)
    private var frontReadyWatch: NSKeyValueObservation?
    #endif
    #if canImport(UIKit)
    let view = PlayerLayerView.LayerView()
    /// The player screen's holder, once it has taken the view; the root doesn't take it back.
    weak var coverHolder: UIView?
    #endif
    func show(_ p: AVPlayer) {
        AutoTest.trace("Deck.show enter")
        defer { AutoTest.trace("Deck.show exit") }
        guard frontID == nil else { AutoTest.log("deck: at the front, newer prepared player not swapped in"); return }
        player = p
        #if canImport(UIKit)
        view.playerLayer.player = p
        #endif
        #if os(tvOS)
        if Self.warmVCOn {
            // fix48 -warmvc: Apple's player view made now, while resting (0.8 s on main),
            // not on the press path. Taken by SystemPlayer for this same player.
            let vc = AVPlayerViewController()
            vc.loadViewIfNeeded()
            vc.player = p
            warmVC = vc
            AutoTest.log("deck: Apple's player view made ahead (-warmvc)")
        }
        #endif
    }
    #if os(tvOS)
    static let warmVCOn = CommandLine.arguments.contains("-warmvc")
    private var warmVC: AVPlayerViewController?
    /// The view made ahead for this player, once.
    func takeWarmVC(for p: AVPlayer) -> AVPlayerViewController? {
        guard let vc = warmVC, vc.player === p else { return nil }
        warmVC = nil
        return vc
    }
    #endif
    /// From the press. False when the pressed video's player isn't the one on this layer.
    func bringToFront(_ p: AVPlayer, videoID: String) -> Bool {
        guard player === p else { AutoTest.mark("pressed video is not on the hidden layer"); return false }
        // fix58: no animation from whatever transaction the press runs in.
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { frontID = videoID }
        AutoTest.mark("hidden layer brought to the front")
        #if canImport(UIKit)
        if view.playerLayer.isReadyForDisplay {
            showFront("layer ready at the press")
        } else {
            frontReadyWatch = view.playerLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                Task { @MainActor in self?.showFront("layer ready after the press") }
            }
            let press = AutoTest.pressAt
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                // Only for this press: not one that came after a Back.
                guard AutoTest.pressAt == press else { return }
                self?.showFront("1 s cap, layer still not ready")
            }
        }
        #else
        showFront("no layer")
        #endif
        // fix46/fix48: what the person sees. A utility-queue timer (not main, which is
        // busy making Apple's player view) marks when the time first advances, with
        // whether the layer has a frame. Reads only; currentTime and isReadyForDisplay.
        let watched = p
        #if canImport(UIKit)
        nonisolated(unsafe) let layer: AVPlayerLayer? = view.playerLayer
        #else
        nonisolated(unsafe) let layer: AVPlayerLayer? = nil
        #endif
        let start = p.currentTime().seconds
        let w = DeckWatch(DispatchSource.makeTimerSource(queue: DispatchQueue(label: "cleartube.deckwatch", qos: .utility)))
        w.timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
        w.timer.setEventHandler {
            w.ticks += 1
            let t = watched.currentTime().seconds
            if t > start + 0.02 {
                let ready = layer.map { $0.isReadyForDisplay ? "yes" : "no" } ?? "-"
                AutoTest.mark("deck layer moving (time \(String(format: "%.2f", t)) s, layer ready \(ready), off-main check)")
                w.timer.cancel()
            } else if w.ticks >= 150 {
                AutoTest.mark("deck layer NOT moving 3 s after the press")
                w.timer.cancel()
            }
        }
        w.timer.resume()
        return true
    }
    /// fix60: once, for the press that set frontID; no animation.
    private func showFront(_ why: String) {
        guard frontID != nil, !shownFront else { return }
        #if canImport(UIKit)
        frontReadyWatch?.invalidate()
        frontReadyWatch = nil
        #endif
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { shownFront = true }
        AutoTest.mark("hidden layer shown (\(why))")
    }
    /// Takes it off the layer (once Apple's player view shows it, Back, or released).
    func release(_ p: AVPlayer) {
        guard player === p else { return }
        player = nil
        frontID = nil
        shownFront = false
        #if canImport(UIKit)
        frontReadyWatch?.invalidate()
        frontReadyWatch = nil
        #endif
        #if os(tvOS)
        if let vc = warmVC, vc.player === p { vc.player = nil; warmVC = nil }
        #endif
        #if canImport(UIKit)
        view.playerLayer.player = nil
        view.removeFromSuperview()
        coverHolder = nil
        #endif
    }
}

@MainActor
enum Prefetch {
    /// A buffered player that only needs to be shown.
    struct Ready: @unchecked Sendable {   // only used on the main thread
        let player: AVPlayer
        let presentation: HLSPresentation?
        let maxHeight: Int
        /// visionOS HLS path: the rewritten master's loader, kept alive with the player.
        var vision: VisionHLS? = nil
        /// fix60: where it was buffered (the resume point at prepare time; 0 = start).
        var resumedAt: Double = 0
    }

    final class Entry {
        let yt: YouTube
        let streams: Task<[YouTubeKit.Stream], Error>
        var ready: Task<Ready?, Never>?
        /// The buffered player once it is done, readable without waiting.
        var readyNow: Ready?
        /// When readyNow was buffered, for the freshness check (freshReady).
        var readyAt: Date?
        let started: Date
        /// fix61 -pressstart: the visionOS master fetched and rewritten from the press,
        /// with the quality cap it was made for.
        var pressMaster: Task<VisionHLS?, Never>?
        var pressMasterHeight = 0
        init(yt: YouTube, streams: Task<[YouTubeKit.Stream], Error>, started: Date) {
            self.yt = yt; self.streams = streams; self.started = started
        }
    }

    private static let args = CommandLine.arguments
    static let prepareItems = !args.contains("-noprepare")
    static let inTests = args.contains("-testprefetch")

    /// Settings > Playback > "Get videos ready": how eagerly to ask YouTube ahead.
    /// Gentlest asks least often (kindest to a home connection), Fastest starts quickest.
    enum Level: Int, CaseIterable, Identifiable {
        case gentlest = 0, balanced = 1, fastest = 2
        var id: Int { rawValue }
        var label: String { ["Gentlest", "Balanced", "Fastest"][rawValue] }
        /// Rest on a card before looking it up, then before buffering its player (seconds).
        var rest: Double { [3.0, 1.0, 0.8][rawValue] }
        var prepareRest: Double { [3.0, 2.0, 0.8][rawValue] }
        var gap: TimeInterval { [30, 5, 2][rawValue] }
        var perHour: Int { [20, 30, 60][rawValue] }
    }
    static let levelKey = "prefetchLevel"
    static var level: Level {
        if args.contains("-slowprefetch") { return .gentlest }
        if args.contains("-fastprefetch") { return .fastest }
        return Level(rawValue: UserDefaults.standard.object(forKey: levelKey) as? Int ?? Level.balanced.rawValue) ?? .balanced
    }
    /// How long to rest on a card before it gets ready.
    static var rest: UInt64 { UInt64(level.rest * 1_000_000_000) }
    /// Further rest, after the lookup, before buffering the player.
    static var prepareDelay: UInt64 { UInt64(max(0, level.prepareRest - level.rest) * 1_000_000_000) }
    static var minimumGap: TimeInterval { level.gap }
    static var perHour: Int { level.perHour }
    /// Buffered players are kept only for the newest few cards (memory).
    static let readyPlayers = 2
    static let freshFor: TimeInterval = 2 * 60 * 60   // YouTube's links stay good for about 6 hours
    /// The quality cap the player will use (kept in step by PlayerModel).
    static var maxHeight = 1080
    /// fix60: the saved resume point for a video (set at launch from the Library),
    /// so a resumed video is buffered there, not at 0:00 and then seeked at the press.
    static var resumePoint: @MainActor (String) -> Double = { _ in 0 }

    private static var entries: [String: Entry] = [:]
    private static var lastStart = Date.distantPast
    private static var recent: [Date] = []
    /// Any refusal from YouTube (a bot check, a sign-in demand) turns this off until the app restarts.
    private static var stopped = false

    private static var memoryWatch: NSObjectProtocol?

    /// Drops every buffered player (on a memory warning).
    static func releaseAll() {
        for e in entries.values { release(e) }
    }

    /// When a player last closed, and the videos played in the last hour.
    private static var closedAt: Date?
    /// Kept across launches (UserDefaults "recentlyPlayed", video id -> time), so
    /// a video played before a restart isn't fetched ahead again (P4, 11 Dec).
    private static let playedKey = "recentlyPlayed"
    private static var played: [String: Date] = {
        let saved = UserDefaults.standard.dictionary(forKey: playedKey) as? [String: Double] ?? [:]
        return saved.mapValues { Date(timeIntervalSince1970: $0) }.filter { Date().timeIntervalSince($0.value) < 3600 }
    }()
    /// When YouTube was last asked for a video, by anything (a press included).
    private static var lastLookup = Date.distantPast

    /// Called when a player closes: focus landing back on its card is not a rest,
    /// and the video you just watched is never fetched again ahead of time.
    static func playerClosed(_ videoID: String) {
        closedAt = Date()
        played[videoID] = Date()
        played = played.filter { Date().timeIntervalSince($0.value) < 3600 }
        UserDefaults.standard.set(played.mapValues { $0.timeIntervalSince1970 }, forKey: playedKey)
    }

    /// Played in the last hour (this session included): never chosen as Up next.
    static func wasPlayed(_ videoID: String) -> Bool {
        played[videoID].map { Date().timeIntervalSince($0) < 3600 } ?? false
    }

    /// `focused`: you're resting on its card (only that kind may skip the 180 s test hold).
    static func warm(_ videoID: String, focused: Bool = false) {
        AutoTest.trace("Prefetch.warm enter \(videoID)")
        defer { AutoTest.trace("Prefetch.warm exit \(videoID)") }
        if played[videoID].map({ Date().timeIntervalSince($0) < 3600 }) ?? false {
            AutoTest.log("prefetch: skipped \(videoID), played in the last hour")
            return
        }
        if focused, let c = closedAt, Date().timeIntervalSince(c) < 10 {
            AutoTest.log("prefetch: ignored focus on \(videoID), a player closed \(Int(Date().timeIntervalSince(c))) s ago")
            return
        }
#if canImport(UIKit)
        if memoryWatch == nil {
            memoryWatch = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    AutoTest.log("prefetch: memory warning, releasing buffered players")
                    releaseAll()
                }
            }
        }
#endif
        if let e = entries[videoID], Date().timeIntervalSince(e.started) < freshFor { return }
        recent.removeAll { Date().timeIntervalSince($0) > 3600 }
        guard !stopped, recent.count < perHour, Date().timeIntervalSince(max(lastStart, lastLookup)) >= minimumGap,
              Pace.allowAutomatic("prefetch \(videoID)", gap: minimumGap, inTests: inTests && focused) else { return }
        lastStart = Date()
        recent.append(lastStart)
        let yt = YouTube(videoID: videoID, methods: [.local])
        let streams = Task {
            do { return try await lookup(yt) } catch {
                stopped = true
                AutoTest.log("prefetch: YouTube refused (\(error.localizedDescription)); getting ready early is off until restart")
                YouTube.forgetYtcfg()   // fix61: never keep settings YouTube refused with
                throw error
            }
        }
        let entry = Entry(yt: yt, streams: streams, started: Date())
        entries[videoID] = entry
        AutoTest.log("prefetch: started \(videoID) (\(level.label))")
        if prepareDelay == 0 { prepareNow(videoID) }
        trim()
    }

    /// fix61 -pressstart (A/B): an unprepared press starts its own lookup, then the
    /// visionOS master, at the press, not when the player screen appears (run()
    /// started 0.5 to 0.7 s after the press, S1 01:37). The same single /player
    /// request, only earlier; run() adopts it through take(). No player is built here.
    static let pressStartOn = args.contains("-pressstart")
    static func pressStart(_ videoID: String) {
        guard pressStartOn || pressDownOn, entries[videoID] == nil else { return }
        let yt = YouTube(videoID: videoID, methods: [.local])   // on the Apple TV only, no outside server
        let streams = Task { try await lookup(yt) }
        let entry = Entry(yt: yt, streams: streams, started: Date())
        let height = maxHeight
        let start = PlayerModel.fastPress ? 480 : 720
        entry.pressMasterHeight = height
        entry.pressMaster = Task<VisionHLS?, Never> {
            _ = try? await streams.value
            guard PlayerModel.visionHLS, let url = yt.quickHLS, yt.firstSourceStreams.isEmpty else { return nil }
            let subs = PlayerModel.noCaptions ? [] : yt.captionTracks.map { HLSPresentation.Subtitle(name: $0.name, language: $0.languageCode, url: $0.vttURL) }
            let vh = try? await VisionHLS.make(url, maxHeight: height, captions: subs, length: yt.quickLength, startHeight: start)
            AutoTest.mark("press master \(vh == nil ? "not made" : "made")")
            return vh
        }
        entries[videoID] = entry
        AutoTest.mark("press lookup started (-pressstart)")
    }

    /// fix69 -pressdown (A/B): the press's own lookup starts when the select button goes
    /// down on a card, not when it comes back up (the button's action). Saves the time the
    /// click is held. The release then finds the entry (pressStart does nothing, run()
    /// adopts it). A long press that opens the card's menu has then sent one lookup that
    /// may not be used: it counts toward the hourly cap and Pace, and nothing is sent
    /// after a refusal.
    static let pressDownOn = args.contains("-pressdown")
    static func pressDown(_ videoID: String) {
        guard pressDownOn, !stopped, entries[videoID] == nil else { return }
        recent.removeAll { Date().timeIntervalSince($0) > 3600 }
        guard recent.count < perHour else { return }
        recent.append(Date())
        Pace.note()
        AutoTest.log("t69: press down on \(videoID) at wall \(AutoTest.wall())")
        pressStart(videoID)
    }

    /// fix70 -earlyytcfg (A/B, with -keepytcfg): with no usable saved settings, the
    /// watch page (visitor id) is fetched at the first card focus after launch, so the
    /// first press never waits for it (0.5 to 1.5 s, S2 option 3). Once per launch and
    /// only when nothing usable is saved, so at most one a day. Not while the app is
    /// away. In -mute runs it waits its turn and counts as a YouTube request. In normal
    /// use it doesn't take the pace slot, so the card's own rest lookup still goes; a
    /// watch page then /player is the same pair every cold lookup sends today.
    static let earlyYtcfgOn = args.contains("-earlyytcfg") && args.contains("-keepytcfg")
    private static var earlyYtcfgDone = false
    static func earlyYtcfg(_ videoID: String) {
        guard earlyYtcfgOn, !earlyYtcfgDone, !stopped, !args.contains("-noytfeed") else { return }
        earlyYtcfgDone = true
        YouTube.cacheYtcfg = !args.contains("-noytcfgcache")
        YouTube.keepYtcfg = true
        guard !YouTube.hasYtcfg else { AutoTest.log("ytcfg: saved copy usable, no watch page"); return }
        Task {
            if Pace.testRun {
                guard await Pace.waitForTurn("ytcfg early") else { return }
            } else {
                guard Pace.appActive, Date() >= Pace.holdUntil else { earlyYtcfgDone = false; return }
                AutoTest.log("pace: exempt ytcfg (early watch page, pairs with the next lookup)")
            }
            let started = Date()
            do {
                try await YouTube.refreshYtcfg(videoID: videoID)
                AutoTest.log("timing: ytcfg ready (early) in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            } catch {
                AutoTest.log("ytcfg: early fetch failed (\(error.localizedDescription))")
                YouTube.forgetYtcfg()
            }
        }
    }

    /// Builds and buffers the player for a looked-up video (still resting on it).
    static func prepareNow(_ videoID: String) {
        guard prepareItems, let entry = entries[videoID], entry.ready == nil else { return }
        if let c = closedAt, Date().timeIntervalSince(c) < 10 { return }
        let height = maxHeight
        let streams = entry.streams
        let yt = entry.yt
        let resume = resumePoint(videoID)
        let task = Task<Ready?, Never> { await prepare(streams, yt: yt, videoID: videoID, maxHeight: height, resume: resume) }
        entry.ready = task
        Task { [weak entry] in
            let r = await task.value
            // Only if it wasn't released meanwhile: a released player has its item
            // taken away and must never be started by a press.
            if let entry, entry.ready == task {
                entry.readyNow = r
                entry.readyAt = Date()
                if let r { Deck.shared.show(r.player); AutoTest.log("prefetch: \(videoID) player on the hidden layer") }
            }
        }
        trim()
    }

    /// At most 6 lookups, and buffered players only for the newest few.
    private static func trim() {
        let byAge = entries.sorted { $0.value.started > $1.value.started }
        for (i, (id, e)) in byAge.enumerated() {
            if i >= 6 { e.streams.cancel(); release(e); entries[id] = nil }
            else if i >= readyPlayers { release(e) }
        }
    }

    private static func release(_ e: Entry) {
        if let p = e.readyNow?.player { Deck.shared.release(p) }
        e.readyNow = nil
        guard let ready = e.ready else { return }
        e.ready = nil
        Task { if let r = await ready.value { r.player.replaceCurrentItem(with: nil) } }
    }

    /// Builds and buffers the player, but only for a copy YouTube has already
    /// released: links still under an ad hold must not be touched early.
    private static func prepare(_ streams: Task<[YouTubeKit.Stream], Error>, yt: YouTube, videoID: String, maxHeight: Int, resume: Double) async -> Ready? {
        if PlayerModel.visionHLS, (try? await streams.value) != nil, let url = yt.quickHLS, yt.firstSourceStreams.isEmpty {
            return await prepareVision(url, yt: yt, videoID: videoID, maxHeight: maxHeight, resume: resume)
        }
        guard let list = try? await streams.value,
              let picked = try? StreamPicker.pick(list, maxHeight: maxHeight) else { return nil }
        // A copy under an ad hold is built once it's released (up to 60 s from
        // now), never touched before: P4 saw a held card still not ready 35 s on.
        let hold = picked.best.availableAt.timeIntervalSinceNow
        if hold > 60 { return nil }
        if hold > 0 {
            AutoTest.log("prefetch: \(videoID) held \(Int(hold.rounded(.up))) s by its source, preparing after that")
            try? await Task.sleep(nanoseconds: UInt64((hold + 0.5) * 1_000_000_000))
            if Task.isCancelled { return nil }
        }
        let started = Date()
        guard let built = try? await PlayerModel.buildItem(picked.best, fallback: picked.fallback, all: list,
                                                         captions: yt.captionTracks,
                                                         note: { AutoTest.log("prefetch: \($0)") }) else { return nil }
        built.item.preferredForwardBufferDuration = 4   // small buffer until it is shown (A8 memory)
        // Chosen for the full screen now, not for "no view", so showing it doesn't switch quality.
        built.item.preferredMaximumResolution = CGSize(width: 4096, height: Double(maxHeight))   // fix66: cap by height only (wide and tall videos)
        let player = AVPlayer(playerItem: built.item)
        if args.contains("-mute") { player.isMuted = true }
        for _ in 0..<50 where built.item.status == .unknown { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard built.item.status == .readyToPlay else {
            AutoTest.log("prefetch: \(videoID) player not ready (\(built.item.error?.localizedDescription ?? "timed out"))")
            return nil
        }
        let resumedAt = await seekForResume(player, item: built.item, to: resume, videoID: videoID)
        let buffered = await player.preroll(atRate: 1)
        AutoTest.log("prefetch: \(videoID) player buffered in \(String(format: "%.1f", Date().timeIntervalSince(started))) s (preroll \(buffered ? "done" : "not done"))")
        return Ready(player: player, presentation: built.presentation, maxHeight: maxHeight, resumedAt: resumedAt)
    }

    /// The visionOS HLS stream, rewritten as on a press, buffered and ready to show.
    private static func prepareVision(_ url: URL, yt: YouTube, videoID: String, maxHeight: Int, resume: Double) async -> Ready? {
        let started = Date()
        let subs = PlayerModel.noCaptions ? [] : yt.captionTracks.map { HLSPresentation.Subtitle(name: $0.name, language: $0.languageCode, url: $0.vttURL) }
        guard let vh = try? await VisionHLS.make(url, maxHeight: maxHeight, captions: subs, length: yt.quickLength,
                                                 startHeight: maxHeight) else {
            AutoTest.log("prefetch: \(videoID) visionOS HLS master not read, not preparing")
            return nil
        }
        let item = AVPlayerItem(asset: vh.asset)
        if PlayerModel.firstVariant { item.startsOnFirstEligibleVariant = true }   // fix61: the top quality, listed first
        item.preferredForwardBufferDuration = 4   // small buffer until it is shown (A8 memory)
        item.preferredMaximumResolution = CGSize(width: 4096, height: Double(maxHeight))   // fix66: cap by height only (wide and tall videos)
        let player = AVPlayer(playerItem: item)
        if args.contains("-mute") { player.isMuted = true }
        for _ in 0..<50 where item.status == .unknown { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard item.status == .readyToPlay else {
            AutoTest.log("prefetch: \(videoID) visionOS HLS player not ready (\(item.error?.localizedDescription ?? "timed out"))")
            return nil
        }
        let resumedAt = await seekForResume(player, item: item, to: resume, videoID: videoID)
        let buffered = await player.preroll(atRate: 1)
        AutoTest.log("prefetch: \(videoID) visionOS HLS player buffered in \(String(format: "%.1f", Date().timeIntervalSince(started))) s (preroll \(buffered ? "done" : "not done")), \(vh.summary)")
        return Ready(player: player, presentation: nil, maxHeight: maxHeight, vision: vh, resumedAt: resumedAt)
    }

    /// fix60: a resumed video is buffered at its resume point (the same seek as
    /// PlayerModel.begin), so the press shows that frame, not the opening and a jump.
    /// Returns where it was buffered (0 when not resumed).
    private static func seekForResume(_ player: AVPlayer, item: AVPlayerItem, to resume: Double, videoID: String) async -> Double {
        guard resume > 0 else { return 0 }
        let length = item.duration.seconds
        guard length.isFinite, length > 0, resume < length - 5 else { return 0 }
        let ok = await player.seek(to: CMTime(seconds: resume, preferredTimescale: 600),
                                   toleranceBefore: CMTime(seconds: 5, preferredTimescale: 600), toleranceAfter: .zero)
        AutoTest.log("prefetch: \(videoID) buffering at the resume point \(Int(resume)) s\(ok ? "" : " (seek not finished)")")
        return ok ? resume : 0
    }

    /// The fast visionOS source first (no ad hold, no player code needed);
    /// the usual three sources only if that one can't be used right away.
    static func lookup(_ yt: YouTube) async throws -> [YouTubeKit.Stream] {
        YouTube.cacheYtcfg = !args.contains("-noytcfgcache")
        YouTube.keepYtcfg = args.contains("-keepytcfg")   // fix61 (A/B): 24 h across launches
        // Any two lookups at least the pacing gap apart: an early lookup waits for
        // it (above), and this records every lookup, a press's included.
        let since = Date().timeIntervalSince(lastLookup)
        if since < minimumGap { AutoTest.log("pace: lookup \(String(format: "%.1f", since)) s after the previous one") }
        lastLookup = Date()
        let started = Date()
        let quick: [YouTubeKit.Stream]?
        do { quick = try await yt.quickStreams() } catch {
            quick = nil
            AutoTest.log("youtube: fast source failed: \(error.localizedDescription)")
        }
        let took = String(format: "%.1f", Date().timeIntervalSince(started))
        if let quick, (try? StreamPicker.pick(quick, maxHeight: 1080)) != nil {
            AutoTest.log("youtube: fast source ready in \(took) s, no ad hold")
            return quick
        }
        // -fastpress (A/B): the visionOS answer carried YouTube's own HLS stream, which
        // is the main path anyway, so don't wait for the usual sources (and their
        // ad holds) just because its plain links weren't usable.
        if PlayerModel.fastPress, PlayerModel.visionHLS, let quick, yt.quickHLS != nil {
            AutoTest.log("youtube: fast source has HLS after \(took) s, plain links not usable, not asking other sources (-fastpress)")
            return quick
        }
        AutoTest.log("youtube: fast source not usable after \(took) s (\(quick == nil ? "held, refused or no plain links" : "no playable H.264 + AAC")), asking all sources")
        return try await yt.streams
    }

    /// A prepared player is used only if it was buffered in the last 90 s, or still
    /// has 1 s or more loaded at its position. Otherwise it is dropped (the lookup is
    /// kept, so the next start or prepareNow rebuilds it with no new /player request).
    /// B to C: a 264 s old one sat at 0 for 20 s (AVPlayerWaitingToMinimizeStallsReason).
    static let preparedFreshFor: TimeInterval = 90
    static func freshReady(_ e: Entry, videoID: String) -> Ready? {
        guard let r = e.readyNow, r.player.currentItem != nil else { return nil }
        let age = e.readyAt.map { Date().timeIntervalSince($0) } ?? 0
        if age <= preparedFreshFor || hasBuffer(r.player) { return r }
        AutoTest.log("prefetch: \(videoID) prepared player is \(Int(age)) s old with under 1 s loaded, not used")
        release(e)
        return nil
    }

    /// At least 1 s loaded ahead of the play position (also used by Shorts, fix39).
    static func hasBuffer(_ p: AVPlayer) -> Bool {
        guard let item = p.currentItem else { return false }
        let t = item.currentTime()
        return item.loadedTimeRanges.contains { v in
            let range = v.timeRangeValue
            return CMTimeRangeContainsTime(range, time: t)
                && CMTimeGetSeconds(CMTimeSubtract(CMTimeRangeGetEnd(range), t)) >= 1
        }
    }

    /// Drops the prepared player for this video but keeps its lookup (a hand-over
    /// that didn't move: the next screen then starts it the normal way).
    static func dropPrepared(_ videoID: String) {
        if let e = entries[videoID] { release(e) }
    }

    /// Starts a buffered player straight from the press, before the player screen
    /// is on screen. Returns whether there was one.
    /// front: the press (not a replace) brings the hidden layer to the front (fix40).
    @discardableResult
    static func startNow(_ videoID: String, front: Bool = false) -> Bool {
        TwitchWarm.dropDeckNow()
        guard let e = entries[videoID], let r = freshReady(e, videoID: videoID), r.maxHeight == maxHeight,
              Date().timeIntervalSince(e.started) < freshFor, r.player.currentItem != nil else {
            AutoTest.log("youtube: prepared player started from the press: no (\(entries[videoID] == nil ? "no early lookup" : "not buffered yet"))")
            return false
        }
        r.player.currentItem?.preferredForwardBufferDuration = 0
        r.player.play()
        AutoTest.log("youtube: prepared player started from the press")
        if front { _ = Deck.shared.bringToFront(r.player, videoID: videoID) }
        return true
    }

    /// The buffered player for this video, if one is fresh and at the current
    /// quality. Does not use the entry up (the next player screen takes it).
    static func preparedPlayer(_ videoID: String) -> AVPlayer? {
        guard let e = entries[videoID], let r = freshReady(e, videoID: videoID), r.maxHeight == maxHeight,
              Date().timeIntervalSince(e.started) < freshFor, r.player.currentItem != nil else { return nil }
        return r.player
    }

    /// Whether a fresh lookup for this video is already held, so starting it
    /// sends YouTube no new request. Does not use the entry up.
    static func hasFresh(_ videoID: String) -> Bool {
        guard let e = entries[videoID] else { return false }
        return Date().timeIntervalSince(e.started) < freshFor
    }

    /// The prepared lookup for this video, if there is a fresh one. Used once.
    static func take(_ videoID: String) -> Entry? {
        AutoTest.mark("Prefetch.take")
        guard let e = entries.removeValue(forKey: videoID),
              Date().timeIntervalSince(e.started) < freshFor else { return nil }
        return e
    }
}
