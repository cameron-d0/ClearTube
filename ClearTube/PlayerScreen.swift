import AVKit
import SwiftUI

struct PlayerScreen: View {
    @StateObject private var model: PlayerModel
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var playback: Playback
    @EnvironmentObject private var account: Account
    @State private var upNext: [VideoItem] = []
    /// Autoplay starts the next video once per screen, never twice.
    @State private var autoplayed = false
    /// Shown when a video ends and autoplay has to wait (no prepared lookup and
    /// pacing says not yet): the next video's picture and title, never black.
    @State private var heldNext: VideoItem? = nil
    /// One lookup per screen: onAppear can come again (a cover over this screen
    /// going away), and must not start the video a second time.
    @State private var started = false
    /// gapP DRAFT: the one queued retry of a failed video when the network is back, cancelled with the screen.
    @State private var reconnectTask: Task<Void, Never>?
    /// Hand-over to the next video without black (T3c/T3d): its prepared player sits
    /// in a second, hidden video layer over Apple's player from ~10 s before the
    /// end, starts 0.6 s before the end (fix43), and is shown; only once it moves does the
    /// next screen replace this one (taking the same player).
    @State private var nextPlayer: AVPlayer?
    @State private var showNext = false
    @State private var boundary: (player: AVPlayer, token: Any)?
    @State private var askedAtNearEnd = false
    /// The video a hand-over is going to, so closing with Back stops its player.
    @State private var handingTo: String?
    /// Until Apple's controller shows its first frame, a bare video layer shows the
    /// player (warm from the hidden deck layer), so the picture isn't waiting on it.
    @State private var controllerReady = false
    /// Opened by an autoplay or Up next replace: no transport bar popping up.
    @State private var quiet = false
    /// fix40: the press brought this video's warm hidden layer to the front. This
    /// screen shows that same layer (frames already there) until Apple's view has one.
    @State private var deckFront: Bool

    init(video: VideoItem) {
        _model = StateObject(wrappedValue: PlayerModel(video: video))
        _deckFront = State(initialValue: Deck.shared.frontID == video.id)
        AutoTest.mark("PlayerScreen init, hidden layer at the front for it: \(Deck.shared.frontID == video.id ? "yes" : "no")")
    }

    /// The hidden layer shows until Apple's view has a frame, unless the video
    /// failed or the screen ended up with another player.
    private var deckShows: Bool {
        guard deckFront, !controllerReady else { return false }
        switch model.stage {
        case .failed: return false
        case .playing(let p): return p === Deck.shared.player
        default: return true
        }
    }

    var body: some View {
        let _ = AutoTest.mark("PlayerScreen body")
        ZStack {
            // fix53: while the warm layer shows the video (at the root, under this
            // screen), this screen is see-through: no black, its content nearly hidden.
            // The layer is no longer moved into this screen (fix49's flash of the page).
            Color.black.ignoresSafeArea().opacity(deckShows ? 0 : 1)
            Group {
            switch model.stage {
            case .playing(let player):
                if CommandLine.arguments.contains("-barelayer") {
                    // Test: the same player in a bare video layer, to compare first-frame time.
                    PlayerLayerView(player: player).ignoresSafeArea()
                } else {
                    SystemPlayer(player: player, upNext: upNext, onPick: { go(to: $0, why: "Up next panel") },
                                 video: model.video, quietStart: quiet,
                                 onReady: { handOverFromDeck(player) },
                                 quality: model.quality == 0 ? model.maxHeight : model.quality,   // gapQ
                                 onQuality: { model.setQuality($0) })
                        .ignoresSafeArea()
                    if !controllerReady && !deckShows {
                        PlayerLayerView(player: player).ignoresSafeArea().allowsHitTesting(false)
                    }
                    if let nextPlayer {
                        // No background: until its first frame, the old video's last frame shows through.
                        PlayerLayerView(player: nextPlayer)
                            .ignoresSafeArea()
                            .opacity(showNext ? 1 : 0)
                            .allowsHitTesting(false)
                    }
                }
            case .resolving(let since):
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let waited = Int(context.date.timeIntervalSince(since))
                    status(waited < 8 ? "Getting the video…"
                           : "Getting the video… \(waited) s\nYouTube is taking longer than usual.")   // gap16
                }
            case .opening:
                status("Opening…")
            case .waiting:
                status("Starting…")
            case .failed(let message):
                VStack(spacing: 32) {
                    Text("Couldn't play this video").font(.title2)
                    Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    HStack(spacing: 40) {
                        Button("Try again") { model.retry() }
                        Button("Back") { dismiss() }
                    }
                    // gap16: the step log only in test runs (any launch argument), not for viewers.
                    if CommandLine.arguments.count > 1 { details }
                }
                .padding(80)
            }
            }
            .opacity(deckShows ? 0.01 : 1)   // still drawn, so Apple's view gets its first frame
            if let next = heldNext { upNextCard(next) }
        }
        .presentationBackground(.clear)
        .onAppear {
            AutoTest.mark("PlayerScreen onAppear")
            guard !started else { AutoTest.log("youtube: player screen appeared again, not starting a second time"); return }
            started = true
            quiet = playback.replacing
            let video = model.video
            model.maxHeight = library.maxHeight
            model.setResumePoint(video.startAt ?? library.resumePoint(for: video.id))
            let saved = video.plain
            model.onProgress = { pos, len in library.record(saved, seconds: pos, duration: len) }
            model.start()
        }
        .task(id: model.video.id) {
            // Never a video played this session or in the last hour (A, B, A looped, with
            // 12.8 s of black: the repeat couldn't be prepared). None left: no autoplay.
            // gap9: signed out too, and a playlist plays through in order.
            let all = await UpNext.list(after: model.video.id, account: account)
            upNext = all.filter { $0.id != model.video.id && !Prefetch.wasPlayed($0.id) }
            if upNext.count != all.count { AutoTest.log("upnext: \(all.count - upNext.count) of \(all.count) suggestions left out, played in the last hour") }
            guard UpNext.autoplayOn else { AutoTest.log("autoplay: off in Settings"); return }   // gap9
            // Get the next video ready 30 s before this one ends (fresh links, and
            // the player buffered), so autoplay starts at once.
            while !Task.isCancelled, let next = upNext.first {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard case .playing(let p) = model.stage, let length = p.currentItem?.duration.seconds,
                      length.isFinite, length > 0 else { continue }
                if length - p.currentTime().seconds <= 30, Prefetch.level != .gentlest {
                    AutoTest.log("upnext: getting \(next.id) ready, \(Int(length - p.currentTime().seconds)) s before the end")
                    Prefetch.warm(next.id)
                    Prefetch.prepareNow(next.id)
                    break
                }
            }
            // From ~10 s before the end: the prepared player goes into the hidden
            // layer, and a boundary 0.6 s before the end starts the hand-over.
            while !Task.isCancelled, let next = upNext.first, model.video.fromYouTubeApp != true, boundary == nil {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard case .playing(let p) = model.stage, let length = p.currentItem?.duration.seconds,
                      length.isFinite, length > 1 else { continue }
                let left = length - p.currentTime().seconds
                guard left <= 10 else { continue }
                guard let prepared = Prefetch.preparedPlayer(next.id) else {
                    // Not ready at the 10 s mark: ask now (Pace still applies and logs if it
                    // holds this back), never at the end.
                    if !askedAtNearEnd {
                        askedAtNearEnd = true
                        AutoTest.log("autoplay: \(next.id) not prepared at \(String(format: "%.1f", left)) s left, asking now")
                        Prefetch.warm(next.id)
                        Prefetch.prepareNow(next.id)
                    }
                    continue
                }
                if CommandLine.arguments.contains("-mute") { prepared.isMuted = true }
                nextPlayer = prepared
                // fix43: 0.6 s before the end (was 0.25), so main-thread cost in the
                // hand-over (397 ms measured) is spent before the old video runs out.
                let at = CMTime(seconds: length - 0.6, preferredTimescale: 600)
                // The block only posts this screen's video id (Sendable); onReceive below acts on it.
                let id = model.video.id, name = Self.endBoundary
                let token = p.addBoundaryTimeObserver(forTimes: [NSValue(time: at)], queue: .main) {
                    NotificationCenter.default.post(name: name, object: nil, userInfo: ["id": id])
                }
                boundary = (p, token)
                AutoTest.log("autoplay: near end (\(String(format: "%.1f", left)) s left), \(next.id) in the hidden layer, boundary set")
            }
        }
        .task(id: "history " + model.video.id) {
            // Off unless switched on in Settings.
            guard WatchHistory.enabled, account.isSignedIn else { return }
            let reporter = WatchHistory.Reporter(videoID: model.video.id)
            await reporter.run(token: { try await account.accessToken() }, position: {
                guard case .playing(let p) = model.stage else { return nil }
                return (p.currentTime().seconds, p.timeControlStatus == .playing)
            })
        }
        .onReceive(NotificationCenter.default.publisher(for: Pace.resumed)) { _ in model.automaticResumed() }
        .onReceive(NotificationCenter.default.publisher(for: Self.endBoundary)) { n in
            AutoTest.log("autoplay: boundary notification received")
            guard (n.userInfo?["id"] as? String) == model.video.id, !autoplayed, UpNext.autoplayOn, let next = upNext.first else { return }
            autoplayed = true
            AutoTest.log("autoplay: boundary 0.6 s before the end, handing over to \(next.id)")
            go(to: next, why: "the end boundary")
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { n in
            // Like YouTube's autoplay: the first suggestion starts when a video ends.
            // Only for this screen's own item (the notification comes for every
            // item, prepared ones included: P4 saw two autoplays 0.1 s apart), once,
            // and within the pacing rules.
            guard case .playing(let p) = model.stage, let item = n.object as? AVPlayerItem, item === p.currentItem,
                  !autoplayed, UpNext.autoplayOn, let next = upNext.first, model.video.fromYouTubeApp != true else { return }
            autoplayed = true
            // A prepared lookup sends no new request, so it is never paced (T3 sat
            // black on "pace: held back autoplay" with the next video buffered).
            if Prefetch.hasFresh(next.id) {
                AutoTest.log("upnext: video ended, playing prepared \(next.id), no new request")
                go(to: next, why: "video ended")
                return
            }
            // Nothing looked up for it: no lookup starts at the end (the 10 s mark is
            // when it is asked for). Show Up next with its picture; Play goes through.
            AutoTest.log("upnext: video ended, \(next.id) not looked up, showing Up next")
            heldNext = next
        }
        // gapP DRAFT: a failed video tries once more when the network comes back, paced,
        // through fix64's retry() (fresh links, Pace.note).
        .onReceive(Reconnect.back) { _ in
            guard case .failed = model.stage else { return }
            reconnectTask?.cancel()
            reconnectTask = Reconnect.paced("player reconnect") {
                if case .failed = model.stage { model.retry() }
            }
        }
        .onDisappear {
            reconnectTask?.cancel(); reconnectTask = nil   // gapP DRAFT
            if let b = boundary { b.player.removeTimeObserver(b.token); boundary = nil }
            // Closed with Back during a hand-over: the next video's player must not
            // keep playing with no screen. Replaced by it: leave it playing.
            if let np = nextPlayer, playback.current?.id != handingTo {
                np.pause()
                AutoTest.log("autoplay: screen closed during the hand-over, next player paused")
            }
            model.stop()
            // Back before Apple's view had a frame: the hidden layer lets go of the player.
            if deckFront, Deck.shared.frontID == model.video.id, let p = Deck.shared.player { Deck.shared.release(p) }
            if model.video.fromYouTubeApp == true, !playback.replacing { Handoff.returnToYouTube() }
        }
    }

    /// fix47: Apple's view has a frame. The deck layer stays on top until the time is
    /// also advancing (up to 1 s more), so a still first frame never shows in between.
    private func handOverFromDeck(_ player: AVPlayer) {
        let start = player.currentTime().seconds
        Task { @MainActor in
            for _ in 0..<50 where player.currentTime().seconds <= start + 0.02 {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            AutoTest.mark("Apple's view ready and moving, deck layer handed over")
            model.releaseProgress()
            controllerReady = true
            deckFront = false
            Deck.shared.release(player)
        }
    }

    /// Moves on to the next video. A prepared one starts at once in this screen's
    /// own player view, before the next screen exists, so there is no black gap.
    /// Posted by the boundary 0.6 s before the end (see the near-end loop).
    /// (DeckLayer, the hidden layer for the newest prepared player, is below.)
    nonisolated static let endBoundary = Notification.Name("ClearTubeEndBoundary")

    /// Each step is logged with ms since the hand-over began, to see what blanks it.
    private func go(to next: VideoItem, why: String) {
        let asked = Date()
        func step(_ s: String) { AutoTest.log("autoplay: +\(Int(Date().timeIntervalSince(asked) * 1000)) ms \(s)") }
        guard let p = Prefetch.preparedPlayer(next.id) else {
            step("no prepared player for \(next.id), replacing the screen (\(why))")
            playback.replace(with: next)
            return
        }
        if CommandLine.arguments.contains("-mute") { p.isMuted = true }
        handingTo = next.id
        if nextPlayer !== p { nextPlayer = p; step("prepared player put in the layer now (\(why))") }
        // fix55 (was -pauselater, which won the A/B): the old player is muted now and
        // paused on a later main turn, after the new one's play(): pause() itself held
        // the main thread for 0.8-0.9 s. -detachold first takes it off Apple's player
        // view, to see whether that view's observers are the cost.
        if case .playing(let old) = model.stage {
            old.isMuted = true
            Task { @MainActor in   // a later main-actor turn, after play() below
                if CommandLine.arguments.contains("-detachold") {
                    SystemPlayer.detach(old)
                    step("old player taken off Apple's player view (-detachold)")
                }
                let t0 = Date()
                old.pause()
                step("old player paused (deferred), pause took \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            }
        }
        step("old player muted")
        p.play()
        step("prepared player playing")
        showNext = true
        step("its layer shown")
        let mine = model.video.id
        Self.logSwap(p, since: asked, why: why) { moved in
            // Back was pressed meanwhile: don't reopen a player the person closed.
            guard playback.current?.id == mine else {
                p.pause()
                step("screen already closed, not replacing")
                return
            }
            if !moved {
                // Not moving after 1 s: drop the prepared player (keeping its lookup)
                // and let the next screen start it the normal way.
                p.pause()
                showNext = false
                Prefetch.dropPrepared(next.id)
                step("not moving after 1 s, prepared player dropped, normal start")
            } else {
                step("moving, replacing the screen")
            }
            playback.replace(with: next)
        }
    }

    /// Every 100 ms for 3 s: the new player's status and wait reason. onMoving(true)
    /// once it moves, or onMoving(false) if it hasn't 1 s after the hand-over.
    /// fix55: checked on a utility-queue timer, not main (busy with the old player's
    /// pause), so the swap time is what the screen shows; onMoving runs on main.
    private static func logSwap(_ player: AVPlayer, since asked: Date, why: String,
                                onMoving: @escaping @MainActor (Bool) -> Void) {
        let start = player.currentTime().seconds
        let w = DeckWatch(DispatchSource.makeTimerSource(queue: DispatchQueue(label: "cleartube.swapwatch", qos: .utility)))
        w.timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        w.timer.setEventHandler {
            let waited = Date().timeIntervalSince(asked)
            let status = ["paused", "waiting", "playing"][player.timeControlStatus.rawValue]
            let reason = player.reasonForWaitingToPlay?.rawValue ?? "-"
            let now = player.currentTime().seconds
            let moved = now > start + 0.03
            AutoTest.log("autoplay: +\(Int(waited * 1000)) ms new player \(status) (\(reason)), at \(String(format: "%.2f", now)) s")
            if !w.decided, moved {
                w.decided = true
                AutoTest.log("autoplay: swap at \(String(format: "%.2f", waited)) s after \(why), moving (off-main check)")
                Task { @MainActor in onMoving(true) }
            } else if !w.decided, waited >= 1.0 {
                w.decided = true
                AutoTest.log("autoplay: swap NOT moving 1 s after \(why)")
                Task { @MainActor in onMoving(false) }
            }
            if waited >= 3 { w.timer.cancel() }
        }
        w.timer.resume()
    }

    /// Up next, when autoplay waits: picture, title, and Play (a press always goes through).
    private func upNextCard(_ next: VideoItem) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RemoteImage(urls: next.pictures)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .blur(radius: 40)
                .opacity(0.45)
                .ignoresSafeArea()
            VStack(spacing: 30) {
                Text("Up next").font(.system(size: 34, weight: .semibold)).foregroundStyle(.white)
                RemoteImage(urls: next.pictures)
                    .frame(width: 640, height: 360)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                Text(next.title).font(.system(size: 30)).foregroundStyle(.white)
                    .lineLimit(2).multilineTextAlignment(.center).frame(maxWidth: 1200)
                HStack(spacing: 40) {
                    Button("Play") {
                        Pace.note()
                        AutoTest.log("upnext: Play pressed for \(next.id)")
                        heldNext = nil
                        go(to: next, why: "Up next card")
                    }
                    Button("Back") { dismiss() }
                }
            }
            .padding(80)
        }
    }

    /// While a video gets ready: its picture, softly, with the title and a short status.
    private func status(_ text: String) -> some View {
        ZStack {
            RemoteImage(urls: model.video.pictures)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .blur(radius: 40)
                .opacity(0.45)
                .ignoresSafeArea()
            VStack(spacing: 30) {
                RemoteImage(urls: model.video.pictures)
                    .frame(width: 640, height: 360)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                ProgressView().scaleEffect(1.3)
                Text(text).font(.system(size: 34, weight: .semibold)).foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                if !model.video.title.isEmpty {
                    Text(model.video.title).font(.system(size: 28)).foregroundStyle(.white.opacity(0.7))
                        .lineLimit(2).multilineTextAlignment(.center).frame(maxWidth: 1200)
                }
            }
            .padding(80)
        }
    }

    /// The last few steps, on screen, so a failure can be read off the TV.
    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(model.log.enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

/// The hidden, full-size video layer for the newest prepared player (Deck), at the
/// root over the pages: invisible until a press brings it to the front (fix40).
/// Never focused or touched.
struct DeckLayer: View {
    @ObservedObject private var deck = Deck.shared
    var body: some View {
        if deck.player != nil {
            // fix58: a hard cut. Black under the video hides the page (no page around a
            // letterboxed picture), and no animation can turn the cut into a fade.
            // fix60: only once the layer holds a frame (shownFront), never black first.
            ZStack {
                if deck.shownFront { Color.black }
                DeckHost(inCover: false)
            }
            .ignoresSafeArea()
            .opacity(deck.shownFront ? 1 : 0)
            .animation(nil, value: deck.shownFront)
            .allowsHitTesting(false)
        }
    }
}
