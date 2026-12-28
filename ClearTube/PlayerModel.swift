import AVFoundation
import Combine
import Foundation
import YouTubeKit

/// Drives one playback: ask YouTube, pick formats, wait out the opening-ad hold,
/// build the player item, and watch for failures even after playback started
/// (SmartTube for tvOS missed those and froze).
@MainActor
final class PlayerModel: ObservableObject {
    enum Stage {
        case resolving(since: Date)
        case waiting(until: Date)
        case opening
        case playing(AVPlayer)
        case failed(String)
    }

    @Published private(set) var stage: Stage = .resolving(since: Date())
    @Published private(set) var log: [String] = []

    let video: VideoItem
    var maxHeight = 1080
    /// gapQ: the height picked in the player's Quality menu for this video (0: not
    /// picked, the Settings cap applies).
    @Published private(set) var quality = 0

    /// gapQ: a quality picked in the player. At or under what the playing copy was built
    /// for, on the HLS path: cap the item, so AVPlayer switches at its next piece with
    /// no new request and no interruption. Above it, or on the single-file (sidx) path:
    /// a new copy at that height from the same point (retry keeps the position).
    func setQuality(_ h: Int) {
        guard h != (quality == 0 ? maxHeight : quality) else { return }
        quality = h
        if case .playing(let p) = stage, let item = p.currentItem, playingVisionHLS, h <= maxHeight {
            item.preferredMaximumResolution = CGSize(width: 4096, height: Double(h))   // height only: tall videos aren't under-picked
            note("quality: \(h)p picked, capped in the player (no new request)")
            return
        }
        note("quality: \(h)p picked, rebuilding at that height from the same point")
        maxHeight = h
        retry()
    }

    private var task: Task<Void, Never>?
    /// One automatic retry with fresh links per video before showing an error.
    private var autoRetried = false
    private var watchers = Set<AnyCancellable>()
    private var resumeAt: CMTime = .zero
    /// The player's asset only weakly holds its playlist provider, so we keep it.
    private var presentation: HLSPresentation?
    private var lastStreams: [YouTubeKit.Stream] = []
    private var captionTracks: [YouTube.CaptionTrack] = []
    private var controlYT: YouTube?
    /// A segment came back HTTP 403 (the visionOS copy stops after about a minute).
    private var saw403 = false
    /// The TV source's copies of this video (-handover / -dumplinks), fetched once.
    private var altTask: Task<[YouTubeKit.Stream], Error>?
    private var rebuiltOnAlternate = false
    private let requestGuard = RequestGuard()
    private var currentYT: YouTube?
    private var recovered = false
    /// Test: -force403 N acts as if the sidx path's links were refused (HTTP 403)
    /// from N s in, so the cut-off recovery can be proven. Checked on the 10 s
    /// progress tick, so it fires up to 10 s after N. Once per screen.
    nonisolated static let force403At: Double? = AutoTest.value("-force403").flatMap(Double.init)
    private var forced403 = false
    /// Waits for 30 s of playback before the recovery request (startAlternate).
    private var altDeferred: Task<Void, Never>?
    nonisolated static let dumpLinks = CommandLine.arguments.contains("-dumplinks")
    /// -adaudit: on the visionHLS path, read the starting quality playlist once
    /// and log its length and any ad tags (VisionHLS.audit).
    nonisolated static let adAudit = CommandLine.arguments.contains("-adaudit")
    /// -fastpress (A/B for a press with nothing prepared): HLS from the visionOS
    /// answer is used even when its plain links aren't (Prefetch.lookup), and the
    /// stream starts at 480p instead of 720p, then Apple's player steps up.
    nonisolated static let fastPress = CommandLine.arguments.contains("-fastpress")
    /// When run() began, for the "timing:" lines.
    private var runStarted = Date()
    /// The main path since P3 (11 Dec): YouTube's own adaptive HLS stream from the
    /// visionOS answer. Our HLS over its direct links (sidx, plus -handover) is
    /// the fallback. -novisionhls turns it off for A/B runs.
    nonisolated static let visionHLS = !CommandLine.arguments.contains("-novisionhls")
    /// Keeps the rewritten master's loader alive (the asset holds it weakly).
    private var visionMaster: VisionHLS?
    private var hlsStarted = Date()
    private var playingVisionHLS = false

    /// Called every 10 s while playing and when playback stops: (position, length).
    var onProgress: (@MainActor (Double, Double) -> Void)?
    private var timeObserver: (player: AVPlayer, token: Any)?

    init(video: VideoItem) { self.video = video; AutoTest.mark("PlayerModel init") }

    func setResumePoint(_ seconds: Double) {
        if seconds > 0 { resumeAt = CMTime(seconds: seconds, preferredTimescale: 600) }
    }

    /// fix48: no Library write (it re-renders the whole root) in the first 3 s of
    /// playback, or until the deck layer is handed over, whichever is first.
    private var holdProgressUntil = Date.distantPast
    func releaseProgress() {
        guard holdProgressUntil > Date() else { return }
        holdProgressUntil = .distantPast
        reportProgress()
    }
    private func reportProgress() {
        guard Date() >= holdProgressUntil else { return }
        guard case .playing(let p) = stage else { return }
        onProgress?(p.currentTime().seconds, p.currentItem?.duration.seconds ?? 0)
    }

    func start() {
        task?.cancel()
        task = Task { await run() }
    }

    /// gapP DRAFT: one delayed retry per video after an offline failure.
    private var offlineRetried = false
    private var offlineTask: Task<Void, Never>?
    private var inOfflineRetry = false   // fix75: set while the offline task's own retry() runs

    func stop() {
        // Every path: a stream longer than the video can mean ads stitched in.
        if timeObserver != nil, case .playing(let p) = stage, let length = p.currentItem?.duration.seconds, length.isFinite {
            let listed = currentYT?.quickLength
            let diff = listed.map { length - $0 }
            note("player length \(String(format: "%.1f", length)) s vs listed \(listed.map { String(format: "%.0f", $0) } ?? "unknown") s"
                 + (diff.map { " (diff \(String(format: "%.1f", $0)) s)\(abs($0) > 2 ? " -- AD FINDING" : "")" } ?? ""))
        }
        if task != nil || timeObserver != nil { AutoTest.log("youtube: player closed") }
        task?.cancel()
        task = nil
        // fix75: a closed player's (or another retry's) queued offline retry takes no Pace
        // slot. Not when that retry is the one running stop() through retry().
        if !inOfflineRetry { offlineTask?.cancel() }
        offlineTask = nil
        firstFrameTimer?.invalidate(); firstFrameTimer = nil
        stallTimer?.invalidate(); stallTimer = nil
        requestGuard.stop()
        if task != nil || timeObserver != nil { Prefetch.playerClosed(video.id) }
        reportProgress()
        if let t = timeObserver { t.player.removeTimeObserver(t.token); timeObserver = nil }
        if case .playing(let p) = stage { p.pause() }
        watchers.removeAll()
        presentation = nil
        visionMaster = nil
        altDeferred?.cancel(); altDeferred = nil
        altTask = nil
    }

    /// Fresh links every time: YouTube's links expire after a few hours and a
    /// failed one stays failed, so retrying the same links is pointless.
    func retry() {
        // Keep the saved point if the player never got past the start (a freeze),
        // or the one saved when a failure was held (fix45).
        if case .playing(let p) = stage, p.currentTime().seconds > 1, heldFailure == nil { resumeAt = p.currentTime() }
        // fix64: the fresh lookup a retry makes is a YouTube request Pace must see
        // (recorded, not held: the person is looking at a failed video).
        Pace.note()
        stop()
        start()
    }

    private func note(_ line: String) {
        AutoTest.log("youtube: \(line)")
        log.append(line)
        if log.count > 12 { log.removeFirst(log.count - 12) }
    }

    private func run() async {
        AutoTest.mark("PlayerModel run started")
        runStarted = Date()
        do {
            stage = .resolving(since: Date())
            let yt: YouTube
            let lookup: Task<[YouTubeKit.Stream], Error>
            Prefetch.maxHeight = maxHeight
            if let entry = Prefetch.take(video.id) {
                let age = Int(Date().timeIntervalSince(entry.started))
                // The player the press already started (readyNow), else wait for the one being built.
                var ready = Prefetch.freshReady(entry, videoID: video.id)
                if ready == nil { ready = await entry.ready?.value }
                if ready?.player.currentItem == nil { ready = nil }   // released meanwhile
                if let ready, ready.maxHeight == maxHeight {
                    note("Using the player made ready while you chose (lookup started \(age) s ago)")
                    AutoTest.mark("using the prepared player")
                    if let vh = ready.vision {
                        visionMaster = vh
                        playingVisionHLS = true
                        note("path: visionHLS (prepared): \(vh.summary)")
                    } else {
                        note("path: \(HLSPresentation.handover ? "handover" : "sidx") (prepared)")
                    }
                    AutoTest.log("youtube: prepared player used: yes")
                    ready.player.currentItem?.preferredForwardBufferDuration = 0   // back to automatic once shown
                    presentation = ready.presentation
                    if Self.dumpLinks { lastStreams = (try? await entry.streams.value) ?? [] }
                    if let p = ready.presentation { note("Streaming \(Int(p.duration)) s as HLS (prepared)") }
                    else if ready.vision == nil { note("Not HLS (prepared): joined files or a single file") }
                    // fix60: where the prepared player was buffered against where this screen resumes.
                    note("prepared at \(Int(ready.resumedAt)) s, resume \(Int(resumeAt.seconds)) s")
                    try Task.checkCancellation()
                    try await begin(ready.player, yt: entry.yt)
                    return
                }
                AutoTest.log("youtube: prepared player used: no (\(ready != nil ? "quality setting changed" : Prefetch.prepareItems ? "not ready: held copy, still building, released or failed" : "-noprepare"))")
                yt = entry.yt
                lookup = entry.streams
                note("Using the lookup started \(age) s ago while you chose")
                if Self.visionHLS, await playVisionHLS(yt, lookup: lookup, pressMaster: entry.pressMaster,
                                                      pressMasterHeight: entry.pressMasterHeight) { return }
            } else {
                AutoTest.log("youtube: prepared player used: no (no early lookup for this video)")
                note("Asking YouTube for \(video.id)")
                yt = YouTube(videoID: video.id, methods: [.local])  // on the Apple TV only, no outside server
                lookup = Task { try await Prefetch.lookup(yt) }
                if Self.visionHLS, await playVisionHLS(yt, lookup: lookup) { return }
            }
            let picked: (best: StreamChoice, fallback: StreamChoice?)
            do {
                var streams: [YouTubeKit.Stream]
                do { streams = try await lookup.value } catch { streams = try await yt.streams }   // a failed early lookup gets one fresh try
                // -fastpress skipped the usual sources for the visionOS HLS stream. If that
                // stream wasn't used after all, ask them now, as without -fastpress.
                if Self.fastPress, yt.firstSourceStreams.isEmpty, (try? StreamPicker.pick(streams, maxHeight: maxHeight)) == nil {
                    note("fastpress fallback: HLS not used and the fast source's plain links aren't playable, asking the usual sources")
                    streams = try await yt.streams
                }
                note("YouTube offered \(streams.count) formats")
                lastStreams = streams
                captionTracks = yt.captionTracks
                let holds = yt.prerollHolds.map { "\($0.0) \($0.1 < 0 ? "failed" : "\(Int($0.1)) s")" }
                if !holds.isEmpty { note("Ad hold by source: \(holds.joined(separator: ", "))") }
                picked = try StreamPicker.pick(streams, maxHeight: maxHeight)
            } catch {
                // Live broadcasts have no separate files, only a ready-made HLS
                // stream. Checked only after the normal path fails, because some
                // clients also offer HLS for ordinary videos.
                if await startLive(yt) { return }
                throw error
            }
            let (best, fallback) = picked
            note("Chose \(best.summary)")
            if Pace.testRun || CommandLine.arguments.contains("-debuglinks") {
                // For the range check on the Mac: which copy, which format, which server.
                for (kind, s) in [("picture", best.video), ("sound", best.audio)].compactMap({ k, s in s.map { (k, $0) } }) {
                    let fast = !yt.firstSourceStreams.contains { $0.url == s.url } && yt.prerollHolds.isEmpty
                    AutoTest.log("youtube: link \(kind) itag \(s.itag.itag) host \(s.url.host ?? "?") source \(fast ? "visionOS (fast)" : "full lookup") held \(max(0, Int(s.availableAt.timeIntervalSinceNow.rounded(.up)))) s")
                }
            }

            let hold = best.availableAt.timeIntervalSinceNow
            if hold > 0 {
                note("YouTube holds the video \(Int(hold.rounded(.up))) s more for its ad. Not showing the ad.")
                stage = .waiting(until: best.availableAt)
                try await Task.sleep(nanoseconds: UInt64((hold + 0.5) * 1_000_000_000))
            }

            stage = .opening
            note("path: \(HLSPresentation.handover ? "handover" : "sidx")")
            var item: AVPlayerItem
            do {
                item = try await makeItem(best, fallback: fallback)
            } catch {
                // Live broadcasts also list separate picture/sound formats, but
                // those are endless and can't be opened as files: use the
                // ready-made live HLS stream instead.
                if await startLive(yt) { return }
                // The no-wait copy came from another source. If it won't open, the
                // first source's copy has been counting down all along.
                // A failed fast copy falls back to the usual three sources.
                let others = yt.firstSourceStreams.isEmpty ? ((try? await yt.streams) ?? []) : yt.firstSourceStreams
                guard let held = try? StreamPicker.pick(others, maxHeight: maxHeight),
                      held.best.video.url != best.video.url else { throw error }
                note("The faster source didn't open (\(error.localizedDescription)). Using \(held.best.summary).")
                let rest = held.best.availableAt.timeIntervalSinceNow
                if rest > 0 {
                    note("YouTube holds that copy \(Int(rest.rounded(.up))) s more for its ad. Not showing the ad.")
                    stage = .waiting(until: held.best.availableAt)
                    try await Task.sleep(nanoseconds: UInt64((rest + 0.5) * 1_000_000_000))
                }
                stage = .opening
                item = try await makeItem(held.best, fallback: held.fallback)
            }
            // Back was pressed while the video was opening: don't start it off screen.
            try Task.checkCancellation()

            try await begin(AVPlayer(playerItem: item), yt: yt)
        } catch is CancellationError {
            return
        } catch {
            note("Failed: \(error.localizedDescription)")
            stage = .failed(Self.explain(error))
            // gapP DRAFT: "not online yet" (the TV woke before its Wi-Fi, or DNS isn't ready):
            // one more try 5 s later, paced, once per video. The message stays meanwhile.
            if Reconnect.isOffline(error), !offlineRetried {
                offlineRetried = true
                offlineTask?.cancel()
                offlineTask = Reconnect.paced("player retry after offline", after: 5) { [weak self] in
                    guard let self, case .failed = self.stage else { return }
                    self.inOfflineRetry = true
                    self.retry()
                    self.inOfflineRetry = false
                }
            }
        }
    }

    /// Shows and starts a player whose item is built (or already buffered).
    private func begin(_ player: AVPlayer, yt: YouTube) async throws {
        if let item = player.currentItem {
            watch(item); traceStartup(player, item)
            if playingVisionHLS { logVariants(item) }
        }
        // Apple's default (wait for enough buffer). -nowaitbuffer turns it off, only
        // for A/B runs: with it off, a resumed 1080p60 video froze for 85 s (E2, 11 Dec).
        player.automaticallyWaitsToMinimizeStalling = !Self.noWaitBuffer
        if resumeAt.seconds > 0, let item = player.currentItem {
            // Seek only once the item is ready and knows its length.
            guard await Self.waitUntilReady(item, timeout: 15) else {
                note("Item not ready after 15 s (status \(item.status.rawValue)), can't resume")
                failOrRetry("The video didn't load")
                return
            }
            try Task.checkCancellation()
            let length = item.duration.seconds
            let now = player.currentTime().seconds   // fix60
            if !length.isFinite || length <= 0 {
                if !autoRetried {
                    note("Item ready but its length is \(length), rebuilding with fresh links once")
                    failOrRetry("Video length unknown")
                    return
                }
                note("Length still \(length) after a rebuild: starting from the beginning")
            } else if now >= resumeAt.seconds - 6, now <= resumeAt.seconds + 10 {   // the seek allows 5 s before
                // fix60: buffered at the resume point while you chose: no seek, no jump.
                note("Already at the resume point: \(Int(now)) of \(Int(length)) s (no seek)")
            } else if resumeAt.seconds < length - 5 {
                let ok = await player.seek(to: resumeAt, toleranceBefore: CMTime(seconds: 5, preferredTimescale: 600), toleranceAfter: .zero)
                note("Resumed at \(Int(player.currentTime().seconds)) of \(Int(length)) s\(ok ? "" : " (seek not finished)")")
            }
        }
        holdProgressUntil = Date().addingTimeInterval(3)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self?.releaseProgress()
        }
        stage = .playing(player)
        AutoTest.log("youtube: playing")
        controlYT = yt
        watchFirstFrame(player)
        let token = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 10, preferredTimescale: 1), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reportProgress()
                self?.forceTest403()
                if case .playing(let p) = self?.stage {
                    let state = ["paused", "waiting", "playing"][p.timeControlStatus.rawValue]
                    // fix44: one decimal; whole seconds showed a handed-over player at 0.6 s as "at 0".
                    let now = p.currentTime().seconds
                    AutoTest.log("youtube: at \(String(format: "%.1f", now.isFinite ? now : 0)) of \(wholeSeconds(p.currentItem?.duration.seconds)) s, player \(state)")
                }
            }
        }
        timeObserver = (player, token)
        guard !Task.isCancelled else { player.pause(); return }
        player.play()
        currentYT = yt
        if Self.adAudit, playingVisionHLS, let v = visionMaster?.firstVariant {
            let listed = yt.quickLength
            Task { [weak self] in
                let line = await VisionHLS.audit(v, listed: listed)
                self?.note(line)
            }
        }
        requestGuard.start(player, label: "youtube") { [weak self, weak player] in
            let at = player?.currentTime().seconds ?? 0
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            self?.note("Stopped: the player was stuck and kept asking YouTube")
            if self?.recoverFromTV(at: at) == true { return }
            self?.stage = .failed("Playback got stuck, so ClearTube stopped asking YouTube for it. Choose Try again.")
        }
        startAlternate(yt)
        try Task.checkCancellation()
    }

    /// -handover / -dumplinks: one request to the TV source for its copies of this
    /// video. Its links are never touched before their release time; with
    /// -handover the HLS loader switches each file over to them at that moment.
    private func startAlternate(_ yt: YouTube) {
        let fast = yt.firstSourceStreams.isEmpty && yt.prerollHolds.isEmpty
        // Also on the sidx fallback over visionOS links (no HLS for this video):
        // the TV copy is the recovery if those links get cut off (recoverFromTV).
        let sidxFast = fast && presentation != nil && !playingVisionHLS
        guard HLSPresentation.handover || Self.dumpLinks || sidxFast, altTask == nil else { return }
        // Recovery only: ask at 30 s into playback, not at the press, so the request
        // doesn't compete with start-up (the cut-off comes at about 59 s).
        if sidxFast, !HLSPresentation.handover, !Self.dumpLinks {
            note("recovery: will ask the TV source for its copy at 30 s into playback")
            altDeferred?.cancel()
            altDeferred = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard let self, !Task.isCancelled else { return }
                    guard case .playing(let p) = self.stage, p.currentTime().seconds >= 30 else { continue }
                    if self.altTask == nil { self.askTVSource(yt, fast: fast, why: "30 s into playback") }
                    return
                }
            }
            return
        }
        askTVSource(yt, fast: fast, why: sidxFast ? "at the start" : "hand-over or -dumplinks")
    }

    /// The one /player request to the TV source for its copies (counted by Pace).
    private func askTVSource(_ yt: YouTube, fast: Bool, why: String) {
        guard altTask == nil else { return }
        Pace.note()
        note("recovery: asked the TV source for its copy (\(why)), in case the visionOS links get cut off")
        let task = Task { try await yt.tvSamsungStreams() }
        altTask = task
        let mine = lastStreams
        let id = video.id
        // -dumplinks: the visionOS links at once, so a bench can start right away.
        if Self.dumpLinks { Self.writeLinks(id: id, fast: mine, tv: []) }
        Task { [weak self] in
            let alt: [YouTubeKit.Stream]
            do { alt = try await task.value } catch { self?.note("hand-over: TV source request failed: \(error.localizedDescription)"); return }
            if alt.isEmpty { self?.note("hand-over: TV source sent 0 formats (\(yt.lastAlternateProblem ?? "no reason recorded"))") }
            if Self.dumpLinks { Self.writeLinks(id: id, fast: mine, tv: alt) }
            guard let self, HLSPresentation.handover, fast, let p = self.presentation else { return }
            var list: [Int: (url: URL, from: Date)] = [:]
            for s in alt where [137, 136, 135, 134, 299, 298, 140, 139].contains(s.itag.itag) { list[s.itag.itag] = (s.url, s.availableAt) }
            p.setAlternates(list)
            self.note("hand-over ready: TV copies \(p.alternateSummary)")
        }
    }

    /// -force403: the same steps a real 403 takes (saw403, then failOrRetry), on
    /// the sidx path only. No request is sent for it.
    private func forceTest403() {
        guard let n = Self.force403At, !forced403, !playingVisionHLS, presentation != nil,
              case .playing(let p) = stage else { return }
        let at = p.currentTime().seconds
        guard at.isFinite, at >= n else { return }
        forced403 = true
        note("test: forced 403 at \(Int(at)) s (-force403 \(Int(n)))")
        saw403 = true
        failOrRetry("Forced 403 (test)")
    }

    /// The visionOS links were cut off (403) or the player got stuck on the sidx
    /// path: rebuild once, at the same position, from the TV source's copy that
    /// startAlternate already asked for. Waits out only what's left of its hold,
    /// behind the preview card. No new /player request. False if not possible.
    private func recoverFromTV(at position: Double) -> Bool {
        guard !recovered, let yt = currentYT, !playingVisionHLS else { return false }
        // Cut off before 30 s: the TV source wasn't asked yet, so ask now.
        if altTask == nil, presentation != nil {
            altDeferred?.cancel()
            askTVSource(yt, fast: true, why: "cut off before 30 s")
        }
        guard let altTask else { return false }
        recovered = true
        saw403 = false
        let started = Date()
        if case .playing(let old) = stage { old.pause(); old.replaceCurrentItem(with: nil) }
        requestGuard.stop()
        firstFrameTimer?.invalidate(); firstFrameTimer = nil
        stallTimer?.invalidate(); stallTimer = nil
        if position.isFinite, position > 1 { resumeAt = CMTime(seconds: position, preferredTimescale: 600) }
        stage = .opening
        task = Task { [weak self] in
            do {
                let alt = try await altTask.value
                guard let self else { return }
                let picked = try StreamPicker.pick(alt, maxHeight: self.maxHeight)
                let wait = picked.best.availableAt.timeIntervalSinceNow
                if wait > 0 {
                    self.note("recovery: TV copy released in \(Int(wait.rounded(.up))) s, waiting")
                    self.stage = .waiting(until: picked.best.availableAt)
                    try await Task.sleep(nanoseconds: UInt64((wait + 0.5) * 1_000_000_000))
                }
                self.stage = .opening
                self.lastStreams = alt
                let item = try await self.makeItem(picked.best, fallback: picked.fallback)
                try Task.checkCancellation()
                try await self.begin(AVPlayer(playerItem: item), yt: yt)
                self.note("recovered from cut-off at \(Int(position.isFinite ? position : 0)) s, gap \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            } catch is CancellationError {
            } catch {
                self?.note("recovery failed: \(error.localizedDescription)")
                self?.stage = .failed("YouTube stopped sending this video, and the second copy didn't open either.")
            }
        }
        return true
    }

    /// -dumplinks: full links per source into Caches/links-<id>.txt (never the console).
    nonisolated private static func writeLinks(id: String, fast: [YouTubeKit.Stream], tv: [YouTubeKit.Stream]) {
        let wanted: Set<Int> = [137, 136, 299, 298, 140]
        func lines(_ name: String, _ list: [YouTubeKit.Stream]) -> [String] {
            list.filter { wanted.contains($0.itag.itag) }.map {
                "\(name)\titag \($0.itag.itag)\treleased \(Int($0.availableAt.timeIntervalSince1970))\t\($0.url.absoluteString)"
            }
        }
        let text = (["# \(id) written \(Int(Date().timeIntervalSince1970))"] + lines("visionOS", fast) + lines("tvSamsung", tv)).joined(separator: "\n") + "\n"
        guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let file = dir.appendingPathComponent("links-\(id).txt")
        try? text.write(to: file, atomically: true, encoding: .utf8)
        AutoTest.log("youtube: links written to \(file.lastPathComponent) (\(fast.count) + \(tv.count) formats listed)")
    }

    /// The TV copies are released: a new item over the same presentation (whose
    /// loader now sends every segment to them), at the same position. Once.
    private func rebuildOnAlternate() -> Bool {
        guard HLSPresentation.handover, !rebuiltOnAlternate, let p = presentation, p.hasAlternates,
              case .playing(let player) = stage else { return false }
        rebuiltOnAlternate = true
        let at = player.currentTime()
        p.primaryRefused()
        let item = AVPlayerItem(asset: p.asset)
        watch(item)
        player.replaceCurrentItem(with: item)
        Task {
            _ = await Self.waitUntilReady(item, timeout: 30)
            _ = await player.seek(to: at, toleranceBefore: CMTime(seconds: 2, preferredTimescale: 600), toleranceAfter: .zero)
            player.play()
            self.note("hand-over: rebuilt on the TV copy at \(Int(at.seconds)) s")
        }
        return true
    }

    /// Start-up steps, each logged once, to see where the time before the first
    /// frame goes: item ready, buffer, the player's waiting reasons, first segments.
    private func traceStartup(_ player: AVPlayer, _ item: AVPlayerItem) {
        if item.status == .readyToPlay { AutoTest.log("youtube: startup item already ready (prepared)") }
        item.publisher(for: \.status).filter { $0 == .readyToPlay }.first()
            .sink { _ in AutoTest.log("youtube: startup item ready") }.store(in: &watchers)
        item.publisher(for: \.isPlaybackLikelyToKeepUp).filter { $0 }.first()
            .sink { _ in AutoTest.log("youtube: startup buffer likely to keep up") }.store(in: &watchers)
        player.publisher(for: \.timeControlStatus).removeDuplicates().prefix(6)
            .sink { [weak player] s in
                let reason = player?.reasonForWaitingToPlay?.rawValue ?? "-"
                AutoTest.log("youtube: startup player \(["paused", "waiting", "playing"][s.rawValue])\(s == .waitingToPlayAtSpecifiedRate ? " (\(reason))" : "")")
            }.store(in: &watchers)
        NotificationCenter.default.publisher(for: AVPlayerItem.newAccessLogEntryNotification, object: item).first()
            .sink { [weak item] _ in
                guard let e = item?.accessLog()?.events.last else { return }
                AutoTest.log("youtube: startup first segments: \(e.numberOfMediaRequests) requests, startup \(String(format: "%.2f", e.startupTime)) s, \(Int(e.indicatedBitrate / 1000)) kbps")
            }.store(in: &watchers)
    }

    /// -nocaptions: leave subtitle tracks out of the HLS master (freeze A/B, 11 Dec).
    nonisolated static let noCaptions = CommandLine.arguments.contains("-nocaptions")
    nonisolated static let noWaitBuffer = CommandLine.arguments.contains("-nowaitbuffer")
    /// fix61 -firstvariant (A/B): Apple's player starts on the first quality listed
    /// (VisionHLS lists startHeight first), not one it picks itself (tvOS 14+ default).
    nonisolated static let firstVariant = CommandLine.arguments.contains("-firstvariant")

    /// Polls until the item is ready to play; false if it failed, timed out or was cancelled.
    static func waitUntilReady(_ item: AVPlayerItem, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while item.status != .readyToPlay {
            if item.status == .failed || Date() > deadline || Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    /// One log line when the picture first moves, for exact press-to-picture times,
    /// and a freeze watchdog: if the player says "playing" for 5 s but the position
    /// doesn't move, or nothing has moved 20 s after the press, it is rebuilt with
    /// fresh links once (then shown as an error). Polls every 0.1 s with a plain timer.
    private var firstFrameTimer: Timer?
    private var firstFrameBegan = Date()
    private var firstFrameStart: Double?
    private var playingSince: Date?
    /// Rebuild if nothing has moved this long after start: 3 s for a player that was
    /// already buffered (prepared), 8 s otherwise (was 20 s). A rebuild is a fresh
    /// lookup, so the unprepared limit stays above a slow but working start.
    private var startLimit: TimeInterval = 8
    /// fix42: mid-play stall watchdog (8Pa9x9fZBtY froze 94 s at 86 s with no line).
    /// A wall-clock 1 s timer, because the 10 s position tick only fires while the
    /// time moves. Not moving for 3 s while it should play: log, then recover.
    /// Step 1: a fresh item from the same asset (same links, no lookup). Step 2:
    /// sidx asks the TV source (recoverFromTV); visionHLS does a fresh lookup through
    /// Pace and resumes there (failOrRetry, once). A 403 skips step 1.
    private var stallTimer: Timer?
    private var stallStep = 0
    /// -forcestall N (tests): at N s, treat the picture as stalled once (no 403), to
    /// time step 1 for real: the fresh item, the seek and the restart.
    private static let forceStallAt = AutoTest.value("-forcestall").flatMap(Double.init)
    private var forcedStall = false
    private var stallLastPos = 0.0
    private var stallStillSince = Date()
    private var stallNextLog: TimeInterval = 3
    private func watchMidPlay(_ player: AVPlayer) {
        stallTimer?.invalidate()
        stallLastPos = player.currentTime().seconds
        stallStillSince = Date()
        stallNextLog = 3
        stallTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak player] timer in
            MainActor.assumeIsolated {
                guard let self, let player, case .playing(let p) = self.stage, p === player else { timer.invalidate(); return }
                let t = player.currentTime().seconds
                let shouldPlay = player.rate > 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                // fix56: the forced test stall is checked first; a moving video used to
                // return below before ever reaching it, so -forcestall never fired.
                let forced = Self.forceStallAt.map { !self.forcedStall && t >= $0 && self.stallStep == 0 } ?? false
                if !forced, t != self.stallLastPos || !shouldPlay {
                    if t != self.stallLastPos, self.stallNextLog > 3 { self.note("stall over: moving again at \(Int(t.isFinite ? t : 0)) s") }
                    self.stallLastPos = t; self.stallStillSince = Date(); self.stallNextLog = 3
                    return
                }
                var still = Date().timeIntervalSince(self.stallStillSince)
                if forced {
                    self.forcedStall = true
                    self.note("test: forced stall at \(Int(t)) s (-forcestall \(Int(Self.forceStallAt ?? 0)))")
                    still = self.stallNextLog
                }
                guard still >= self.stallNextLog else { return }
                self.stallNextLog = still < 10 ? 10 : self.stallNextLog + 10
                self.note("stalled at \(Int(t.isFinite ? t : 0)) s for \(Int(still)) s, \(StallReport.state(player)), \(self.playingVisionHLS ? "visionHLS" : "sidx"); \(StallReport.lines(player.currentItem))")
                self.recoverStall(player, at: t)
            }
        }
    }

    private func recoverStall(_ player: AVPlayer, at t: Double) {
        if stallStep == 0, !saw403, let old = player.currentItem {
            stallStep = 1
            note("stall recovery 1: fresh item from the same links, resuming at \(Int(t)) s")
            let item = AVPlayerItem(asset: old.asset)
            player.replaceCurrentItem(with: item)
            watch(item)
            if t.isFinite, t > 1 { player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
            player.play()
            stallStillSince = Date(); stallNextLog = 3
            return
        }
        guard stallStep < 2 else { return }   // the 10 s lines go on; the item-failed path still applies
        if !playingVisionHLS, presentation != nil, recoverFromTV(at: t) { stallStep = 2; note("stall recovery 2: TV source copy"); return }
        // fix42b: test runs keep the 3-minute spacing between YouTube requests.
        let left = Pace.waitLeft(gap: 3)
        guard Pace.allowAutomatic("stall recovery lookup", gap: 3, visible: true) else {
            note(Pace.testRun ? "stall recovery lookup held by test spacing (\(Int(left.rounded(.up))) s)"
                              : "stall recovery 2: Pace held the lookup, trying again in 10 s")
            return
        }
        stallStep = 2
        if t.isFinite, t > 1 { resumeAt = CMTime(seconds: t, preferredTimescale: 600) }
        note("stall recovery 2: fresh lookup, resuming at \(Int(t)) s")
        failOrRetry("The picture froze")
    }

    private func watchFirstFrame(_ player: AVPlayer) {
        firstFrameTimer?.invalidate()
        stallTimer?.invalidate(); stallTimer = nil
        startLimit = player.currentItem?.status == .readyToPlay ? 3 : 8
        firstFrameBegan = Date()
        firstFrameStart = nil
        playingSince = nil
        firstFrameTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self, weak player] timer in
            MainActor.assumeIsolated {
                guard let self, let player else { timer.invalidate(); return }
                let t = player.currentTime().seconds
                let status = player.timeControlStatus
                if self.firstFrameStart == nil, t.isFinite { self.firstFrameStart = t }
                if let s = self.firstFrameStart, t.isFinite, t > s + 0.05 {
                    timer.invalidate(); self.firstFrameTimer = nil
                    AutoTest.log("youtube: first frame moving")
                    self.watchMidPlay(player)
                    self.controlAfterFirstFrame()
                    return
                }
                if status == .playing { if self.playingSince == nil { self.playingSince = Date() } } else { self.playingSince = nil }
                let frozen = self.playingSince.map { Date().timeIntervalSince($0) > 5 } ?? false
                let late = Date().timeIntervalSince(self.firstFrameBegan) > self.startLimit
                guard frozen || late else { return }
                timer.invalidate(); self.firstFrameTimer = nil
                let reason = player.reasonForWaitingToPlay?.rawValue ?? "-"
                let item = player.currentItem
                self.note("Picture not moving: \(frozen ? "playing 5 s" : "\(Int(self.startLimit)) s after start") at \(Int(t)) s, status \(status.rawValue) (\(reason)), item \(item?.status.rawValue ?? -1), length \(item?.duration.seconds ?? -1)")
                self.failOrRetry("The picture froze")
            }
        }
    }

    /// Control, after the timed part: what the TV source would have held this
    /// video for. Its links are never touched.
    private func controlAfterFirstFrame() {
        guard Pace.testRun, let yt = controlYT else { return }
        controlYT = nil
        if let altTask {   // already asked the TV source: no second request
            Task { [weak self] in
                let first = (try? await altTask.value)?.first?.availableAt
                self?.note("control: tv_samsung hold from the hand-over request: \(first.map { "released \(Int($0.timeIntervalSinceNow.rounded(.up))) s from now" } ?? "unknown")")
            }
            return
        }
        Task { [weak self] in
            let hold = (try? await yt.controlHold()) ?? -1
            self?.note("control: tv_samsung hold \(hold < 0 ? "unknown" : "\(Int(hold)) s")")
        }
    }

    /// -visionhls: waits for the visionOS lookup and, if it carried an HLS stream,
    /// plays that. False (and the usual path continues) if there was none.
    private func playVisionHLS(_ yt: YouTube, lookup: Task<[YouTubeKit.Stream], Error>,
                               pressMaster: Task<VisionHLS?, Never>? = nil, pressMasterHeight: Int = 0) async -> Bool {
        _ = try? await lookup.value
        note("timing: lookup done \(String(format: "%.2f", Date().timeIntervalSince(runStarted))) s after start")
        guard !Task.isCancelled else { return true }
        guard let url = yt.quickHLS, yt.firstSourceStreams.isEmpty else {
            note("visionhls: no HLS stream in the visionOS answer (\(yt.firstSourceStreams.isEmpty ? "none sent" : "fast source not used")), using the usual path")
            return false
        }
        note("path: visionHLS (host \(url.host ?? "?"), n in path: \(url.path.contains("/n/") ? "yes" : "no"))")
        lastStreams = (try? await lookup.value) ?? []
        let item: AVPlayerItem
        do {
            let subs = yt.captionTracks.map { HLSPresentation.Subtitle(name: $0.name, language: $0.languageCode, url: $0.vttURL) }
            let vh: VisionHLS
            if let pressMaster, pressMasterHeight == maxHeight, let made = await pressMaster.value {
                vh = made   // fix61 -pressstart: fetched from the press
                note("visionhls: master from the press (-pressstart)")
            } else {
                vh = try await VisionHLS.make(url, maxHeight: maxHeight, captions: Self.noCaptions ? [] : subs, length: yt.quickLength,
                                              startHeight: Self.fastPress ? 480 : 720)
            }
            note("timing: master read and rewritten \(String(format: "%.2f", Date().timeIntervalSince(runStarted))) s after start")
            visionMaster = vh
            note("visionhls: master rewritten: \(vh.summary)\(yt.quickLength == nil ? " (no length, so no captions)" : "")")
            item = AVPlayerItem(asset: vh.asset)
            if Self.firstVariant { item.startsOnFirstEligibleVariant = true }   // fix61: start on startHeight
        } catch {
            if Self.fastPress {
                // The usual path (with the fallback above) is the known-good one.
                note("visionhls: master rewrite failed (\(error.localizedDescription)), -fastpress: using the usual path")
                return false
            }
            note("visionhls: master rewrite failed (\(error.localizedDescription)), playing YouTube's master as is")
            item = AVPlayerItem(url: url)
        }
        guard !Task.isCancelled else { return true }
        playingVisionHLS = true   // begin() adds the variant log after its own watchers
        hlsStarted = Date()
        do {
            try await begin(AVPlayer(playerItem: item), yt: yt)
        } catch {
            note("visionhls: \(error.localizedDescription)")
        }
        return true
    }

    /// -visionhls diagnostics: the variant list once, then every quality switch.
    private func logVariants(_ item: AVPlayerItem) {
        if let asset = item.asset as? AVURLAsset {
            Task { [weak self] in
                guard let variants = try? await asset.load(.variants) else { self?.note("visionhls: variant list unavailable"); return }
                let lines = variants.map { v -> String in
                    let a = v.videoAttributes
                    let size = a.map { "\(Int($0.presentationSize.width))x\(Int($0.presentationSize.height))" } ?? "audio"
                    let fps = a?.nominalFrameRate.map { String(format: "%.0f", $0) } ?? "-"
                    let codecs = a?.codecTypes.map { code -> String in
                        let n = UInt32(code)
                        return String(bytes: [24, 16, 8, 0].map { UInt8((n >> $0) & 0xff) }, encoding: .ascii) ?? "?"
                    }.joined(separator: "+") ?? "-"
                    return "\(size)@\(fps) \(codecs) \(Int((v.peakBitRate ?? 0) / 1000)) kbps"
                }
                self?.note("visionhls: \(variants.count) variants: \(lines.joined(separator: "; "))")
            }
        }
        NotificationCenter.default.publisher(for: AVPlayerItem.newAccessLogEntryNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] _ in
                guard let self, let item, let e = item.accessLog()?.events.last else { return }
                let s = item.presentationSize
                AutoTest.log("youtube: visionhls: variant \(Int(s.width))x\(Int(s.height)), indicated \(Int(e.indicatedBitrate / 1000)) kbps, \(String(format: "%.1f", Date().timeIntervalSince(self.hlsStarted))) s after start, at \(Int(item.currentTime().seconds)) s")
            }
            .store(in: &watchers)
    }

    /// Plays YouTube's own live HLS stream, if the video has one.
    private func startLive(_ yt: YouTube) async -> Bool {
        guard let live = try? await yt.livestreams.first, !Task.isCancelled else { return false }
        note("Live broadcast: playing YouTube's live stream")
        let player = AVPlayer(url: live.url)
        if let item = player.currentItem { watch(item) }
        stage = .playing(player)
        AutoTest.log("youtube: playing (live)")
        let token = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 10, preferredTimescale: 1), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if case .playing(let p) = self?.stage {
                    let state = ["paused", "waiting", "playing"][p.timeControlStatus.rawValue]
                    AutoTest.log("youtube: live at \(wholeSeconds(p.currentTime().seconds)) s, player \(state)")
                }
            }
        }
        timeObserver = (player, token)
        // gap12: the same watchdogs as a normal video, so a stuck live stream ends in a
        // message with Try again instead of spinning: first frame (one retry, then a
        // message), mid-play stall recovery (armed by the first frame), and the request guard.
        watchFirstFrame(player)
        player.play()
        logLiveWindow(player)   // gapD DRAFT
        requestGuard.start(player, label: "youtube live") { [weak self, weak player] in
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            self?.note("Stopped: the live stream was stuck and kept asking YouTube")
            self?.stage = .failed("The live stream got stuck, so ClearTube stopped asking YouTube for it. Choose Try again.")
        }
        return true
    }

    /// gapD DRAFT: how far back a live stream can be scrubbed. AVKit's transport bar offers
    /// seeking back (a scrub bar with a LIVE marker) only when the item's seekable range is a
    /// real window; a stream with a short rolling window shows LIVE with nothing to scrub.
    /// Logged twice (12 s and 60 s in), so a window that grows (DVR) shows as growing.
    private func logLiveWindow(_ player: AVPlayer) {
        for delay in [12.0, 60.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak player] in
                MainActor.assumeIsolated {
                    guard let self, let item = player?.currentItem, case .playing(let p) = self.stage, p === player else { return }
                    let ranges = item.seekableTimeRanges.map(\.timeRangeValue)
                    let span = ranges.last.map { $0.duration.seconds } ?? 0
                    self.note("live: \(Int(delay)) s in, seekable window \(span.isFinite ? Int(span) : -1) s in \(ranges.count) range(s), duration \(item.duration.isIndefinite ? "indefinite" : "\(Int(item.duration.seconds)) s")")
                }
            }
        }
    }

    /// Plain-language reasons for YouTube's refusals.
    private static func explain(_ error: Error) -> String {
        switch error as? YouTubeKitError {
        case .videoAgeRestricted, .membersOnly, .videoPrivate:
            // gap7: the old text said ClearTube doesn't sign in, which is no longer true.
            return "YouTube only plays this video to a signed-in viewer (it's age-restricted, members-only or private), or it's a live stream that has ended. ClearTube plays videos signed out to keep them ad-free, so this one needs YouTube's own app."
        case .videoRegionBlocked:
            return "This video isn't available in your country."
        case .videoUnavailable, .recordingUnavailable:
            return "YouTube says this video is unavailable."
        default:
            return error.localizedDescription
        }
    }

    /// fix45: a failure that came while the app wasn't active, recovered on return.
    private var heldFailure: String?
    /// The app is active again (or the pause hold ended): one recovery, at the saved point.
    func automaticResumed() {
        guard Pace.appActive, let m = heldFailure else { return }
        heldFailure = nil
        note("held while inactive, recovering now")
        failOrRetry(m)
    }

    private func failOrRetry(_ message: String) {
        if !Pace.appActive {
            if heldFailure == nil {
                if case .playing(let p) = stage, p.currentTime().seconds > 1 { resumeAt = p.currentTime() }
                note("failure while inactive, held until the app is back: \(message)")
            }
            heldFailure = message
            return
        }
        if saw403 {
            // The visionOS copy stops after about a minute (no PO token). Asking the
            // same source again gets the same refusal, so no fresh lookup.
            if rebuildOnAlternate() { return }
            let pos: Double = { if case .playing(let p) = stage { return p.currentTime().seconds }; return 0 }()
            if recoverFromTV(at: pos) { return }
            let at = Int(pos.isFinite ? pos : 0)
            note("403 from YouTube at \(at) s: not asking the same source again")
            stage = .failed("YouTube stopped sending this video after \(at) seconds. Choose Try again.")   // gap16: no developer wording
            return
        }
        if !autoRetried {
            autoRetried = true
            note("Retrying once with fresh links")
            retry()
        } else {
            stage = .failed(message)
        }
    }

    private func watch(_ item: AVPlayerItem) {
        watchers.removeAll()
        item.publisher(for: \.status)
            .filter { $0 == .failed }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] _ in
                let msg = item?.error?.localizedDescription ?? "unknown error"
                self?.note("Player failed: \(msg)")
                self?.failOrRetry(msg)
            }
            .store(in: &watchers)
        NotificationCenter.default.publisher(for: AVPlayerItem.newErrorLogEntryNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] _ in
                guard let self, let e = item?.errorLog()?.events.last else { return }
                let at = item.map { Int($0.currentTime().seconds) } ?? -1
                // Which request failed: itag, range parameter (hand-over mode), path,
                // and whether the player was redirected to another server.
                let u = URL(string: e.uri ?? "")
                let q = u.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
                let itag = q.first { $0.name == "itag" }?.value ?? "-"
                let range = q.first { $0.name == "range" }?.value ?? "-"
                let a = item?.accessLog()?.events.last
                AutoTest.log("youtube: error log: status \(e.errorStatusCode) \(e.errorDomain) at \(at) s, itag \(itag), range \(range), host \(u?.host ?? "-"), path \(u?.path.prefix(40) ?? "-"), comment \(e.errorComment ?? "-"), server \(e.serverAddress ?? "-"), server changes \(a?.numberOfServerAddressChanges ?? -1), requests \(a?.numberOfMediaRequests ?? -1)")
                if e.errorStatusCode == 403 {
                    self.saw403 = true
                    self.presentation?.primaryRefused()
                }
            }
            .store(in: &watchers)
        NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] n in
                let err = n.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                self?.note("Playback stopped: \(err?.localizedDescription ?? "unknown")")
                self?.failOrRetry(err?.localizedDescription ?? "Playback stopped")
            }
            .store(in: &watchers)
    }

    /// Tries, in order: HLS built from the files' segment index (fast start, exact
    /// length), joining the two files directly (slow start on long videos), and
    /// the single 360p file.
    private func makeItem(_ best: StreamChoice, fallback: StreamChoice?) async throws -> AVPlayerItem {
        let built = try await Self.buildItem(best, fallback: fallback, all: lastStreams, captions: captionTracks) { [weak self] in self?.note($0) }
        presentation = built.presentation
        return built.item
    }

    /// -startlow: also list 480p/720p below the chosen picture, smallest first.
    static let startLow = CommandLine.arguments.contains("-startlow")

    /// Builds the player item. Used for a press and, ahead of time, by Prefetch.
    static func buildItem(_ best: StreamChoice, fallback: StreamChoice?, all: [YouTubeKit.Stream],
                          captions: [YouTube.CaptionTrack] = [], note: (String) -> Void) async throws -> (item: AVPlayerItem, presentation: HLSPresentation?) {
        if let sound = best.audio {
            func track(_ s: YouTubeKit.Stream) -> HLSPresentation.Track {
                .init(url: s.url, bandwidth: s.bitrate ?? 4_000_000,
                      resolution: s.videoResolution.map { (width: $0 * 16 / 9, height: $0) }, itag: s.itag.itag)
            }
            let steps = startLow ? StreamPicker.lowerSteps(all, below: best.video) : []
            do {
                let p = try await HLSPresentation.make(
                    pictures: steps.map(track) + [track(best.video)],
                    sound: .init(url: sound.url, bandwidth: sound.bitrate ?? 128_000, resolution: nil, itag: sound.itag.itag),
                    subtitles: noCaptions ? [] : captions.map { .init(name: $0.name, language: $0.languageCode, url: $0.vttURL) })
                if !captions.isEmpty { note(noCaptions ? "Captions left out (-nocaptions)" : "Captions offered: \(captions.map(\.name).joined(separator: ", "))") }
                note("Streaming \(Int(p.duration)) s as HLS" + (steps.isEmpty ? "" : ", starting at \(steps[0].videoResolution ?? 0)p"))
                return (AVPlayerItem(asset: p.asset), p)
            } catch {
                note("HLS setup failed (\(error.localizedDescription)). Joining files instead.")
            }
            do {
                return (try await joinedItem(picture: best.video.url, sound: sound.url), nil)
            } catch {
                guard let fallback else { throw error }
                note("Joining failed (\(error.localizedDescription)). Using \(fallback.summary).")
                return (AVPlayerItem(url: fallback.video.url), nil)
            }
        }
        return (AVPlayerItem(url: best.video.url), nil)
    }

    /// Joins a picture file and a sound file with AVMutableComposition.
    private static func joinedItem(picture pictureURL: URL, sound soundURL: URL) async throws -> AVPlayerItem {
        let pictureAsset = AVURLAsset(url: pictureURL)
        let soundAsset = AVURLAsset(url: soundURL)

        async let pictureTracks = pictureAsset.loadTracks(withMediaType: .video)
        async let soundTracks = soundAsset.loadTracks(withMediaType: .audio)
        async let pictureLength = pictureAsset.load(.duration)
        async let soundLength = soundAsset.load(.duration)

        guard let picture = try await pictureTracks.first,
              let sound = try await soundTracks.first else {
            throw URLError(.cannotParseResponse)
        }
        let length = CMTimeMinimum(try await pictureLength, try await soundLength)
        let range = CMTimeRange(start: .zero, duration: length)

        let joined = AVMutableComposition()
        guard let v = joined.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let a = joined.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw URLError(.cannotDecodeContentData)
        }
        try v.insertTimeRange(range, of: picture, at: .zero)
        try a.insertTimeRange(range, of: sound, at: .zero)
        return AVPlayerItem(asset: joined)
    }
}
