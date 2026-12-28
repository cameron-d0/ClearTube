import AVFoundation
import SwiftUI
import YouTubeKit
#if !canImport(UIKit)
import AVKit
#endif

/// The Shorts to play, and which one to start with.
struct ShortsQueue: Identifiable {
    let id = UUID()
    let items: [VideoItem]
    let start: Int
}

/// Plays Shorts the TV way: vertical, full height, looping. Swipe or press down
/// for the next Short and up for the previous one. The next Short is looked up
/// and buffered while the current one plays, using the same no-wait source.
@MainActor
final class ShortsModel: ObservableObject {
    struct Slot: @unchecked Sendable {   // used on the main thread only
        let player: AVPlayer
        let presentation: HLSPresentation?
        /// visionOS HLS path: the rewritten master's loader, kept alive with the player.
        var vision: VisionHLS? = nil
        /// For the log: "visionHLS", "sidx", with "(prepared)" when handed over.
        var path = ""
        /// The listed length (videoDetails.lengthSeconds), for the length check.
        var listed: Double? = nil
        /// When it was buffered: a neighbour kept while you watch can go stale (fix39).
        var builtAt = Date()
    }

    private let requestGuard = RequestGuard()
    /// Shorts shown in this session, so they join the played list on close.
    private var shownIDs = Set<String>()
    @Published private(set) var items: [VideoItem]
    @Published private(set) var index: Int
    /// Signed-in token for the Shorts sequence, when signed in.
    var token: (@MainActor () async -> String?)?
    private var feedNext: String?
    private var feedStarted = false
    private var feedLoading = false
    @Published private(set) var current: AVPlayer?
    @Published private(set) var status: String?
    /// gap11: paused by the person (Play/Pause or Select), for the pause sign.
    @Published private(set) var paused = false
    private var slots: [Int: Task<Slot?, Never>] = [:]
    private var loopObserver: NSObjectProtocol?
    private var frameToken: (AVPlayer, Any)?
    private var stopped = false
    /// The Short on screen, for the length check when it goes.
    private var shownSlot: (id: String, slot: Slot)?

    init(queue: ShortsQueue) {
        items = queue.items
        index = min(max(queue.start, 0), max(queue.items.count - 1, 0))
    }

    var video: VideoItem? { items.indices.contains(index) ? items[index] : nil }

    func start() {
        stopped = false
        Task { await show(index, reason: "press") }
    }

    func move(_ step: Int) {
        let next = index + step
        guard items.indices.contains(next) else { return }
        Task { await show(next, reason: step > 0 ? "next" : "previous") }
    }

    func togglePause() {
        guard let p = current else { return }
        if p.timeControlStatus == .paused { p.play(); paused = false } else { p.pause(); paused = true }
    }

    /// gap11: Select on a Short that failed builds it again from scratch.
    func retryCurrent() {
        guard status != nil, !stopped else { return }
        AutoTest.log("shorts: retry \(items[index].id)")
        slots[index] = nil
        Task { await show(index, reason: "retry") }
    }

    func stop() {
        stopped = true
        logLength()
        current?.pause()
        requestGuard.stop()
        // Played list and the 10 s focus-ignore, as when a video closes (P4: a
        // prefetch fired on the just-played Short 1.1 s after close).
        for id in shownIDs { Prefetch.playerClosed(id) }
        if let o = loopObserver { NotificationCenter.default.removeObserver(o); loopObserver = nil }
        if let f = frameToken { f.0.removeTimeObserver(f.1); frameToken = nil }
        for (_, t) in slots { Task { if let s = await t.value { s.player.replaceCurrentItem(with: nil) } } }
        slots = [:]
        AutoTest.log("shorts: closed")
    }

    /// Every path: a stream longer than the Short can mean ads stitched in.
    private func logLength() {
        guard let shown = shownSlot else { return }
        shownSlot = nil
        let (id, s) = (shown.id, shown.slot)
        guard let length = s.player.currentItem?.duration.seconds, length.isFinite else { return }
        let diff = s.listed.map { length - $0 }
        AutoTest.log("shorts: \(id) player length \(String(format: "%.1f", length)) s vs listed \(s.listed.map { String(format: "%.0f", $0) } ?? "unknown") s"
                     + (diff.map { " (diff \(String(format: "%.1f", $0)) s)\(abs($0) > 2 ? " -- AD FINDING" : "")" } ?? ""))
    }

    private func show(_ i: Int, reason: String) async {
        let asked = Date()
        logLength()
        current?.pause()
        current?.seek(to: .zero, completionHandler: { _ in })
        index = i
        AutoTest.log("shorts: \(reason) -> \(items[i].id) (\(i + 1) of \(items.count))")
        status = nil
        paused = false
        guard let slot = await load(i).value, !stopped, index == i else {
            if index == i, !stopped { status = "Couldn't play this Short." }
            return
        }
        // fix39: a neighbour buffered long ago with under 1 s loaded stalled in videos
        // (264 s old). Same links, new item: no new lookup.
        let age = Date().timeIntervalSince(slot.builtAt)
        if age > 90, !Prefetch.hasBuffer(slot.player) {
            AutoTest.log("shorts: \(items[i].id) slot is \(Int(age)) s old with under 1 s loaded, fresh item from the same links")
            freshItem(slot.player)
        }
        current = slot.player
        shownIDs.insert(items[i].id)
        shownSlot = (items[i].id, slot)
        AutoTest.log("shorts: path: \(slot.path)")
        if PlayerModel.adAudit, let v = slot.vision?.firstVariant {
            let id = items[i].id, listed = slot.listed
            Task { AutoTest.log("shorts: \(id) " + (await VisionHLS.audit(v, listed: listed))) }
        }
        watchLoop(slot.player)
        watchFirstFrame(slot.player, since: asked, after: reason)
        slot.player.play()
        watchStart(slot.player, index: i, since: asked)
        requestGuard.start(slot.player, label: "shorts") { [weak self, weak player = slot.player] in
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            self?.slots[i] = nil   // a fresh try builds it again
            if self?.current === player { self?.current = nil }   // gap11: so the message (and retry) shows
            self?.status = "This Short got stuck, so ClearTube stopped loading it."
        }
        // Get the neighbours ready; drop the rest.
        for (k, t) in slots where abs(k - i) > 1 {
            slots[k] = nil
            Task { if let s = await t.value { s.player.replaceCurrentItem(with: nil) } }
        }
        // Follows Settings > Get videos ready: Gentlest doesn't load ahead.
        // Get the next Short (and more of the feed) ready; if pacing holds it back,
        // try again every 15 s while this Short is on screen.
        while !stopped, index == i {
            if i >= items.count - 3 { await extend() }
            if !items.indices.contains(i + 1) || slots[i + 1] != nil || Prefetch.level == .gentlest { break }
            if Pace.allowAutomatic("next short", gap: Prefetch.minimumGap) { _ = load(i + 1); break }
            try? await Task.sleep(nanoseconds: 15_000_000_000)
        }
    }

    /// Endless Shorts: near the end of the list, add the Shorts YouTube would play next.
    private func extend() async {
        guard !feedLoading, !stopped, let last = items.last else { return }
        if feedStarted && feedNext == nil { return }
        guard Pace.allowAutomatic("more shorts", gap: Prefetch.minimumGap) else { return }
        feedLoading = true
        defer { feedLoading = false }
        let auth = await token?()
        let page = feedStarted ? await ShortsFeed.more(feedNext!, token: auth) : await ShortsFeed.after(last.id, token: auth)
        feedStarted = true
        guard let page, !stopped else { feedNext = nil; return }
        feedNext = page.next
        let have = Set(items.map(\.id))
        let new = page.ids.filter { !have.contains($0) }.map { id -> VideoItem in
            var v = VideoItem(id: id, title: "", channel: "")
            v.isShort = true
            return v
        }
        items += new
    }

    @discardableResult
    private func load(_ i: Int) -> Task<Slot?, Never> {
        if let t = slots[i] { return t }
        let video = items[i]
        let height = Prefetch.maxHeight
        // A Short you rested on was prepared like a video card: hand that player over.
        if let entry = Prefetch.take(video.id) {
            let t = Task { () -> Slot? in
                var ready = Prefetch.freshReady(entry, videoID: video.id)
                if ready == nil { ready = await entry.ready?.value }
                guard let r = ready, r.player.currentItem != nil else {
                    AutoTest.log("shorts: \(video.id) prepared player not ready, building one")
                    return await self.build(video, height: height)
                }
                r.player.currentItem?.preferredForwardBufferDuration = 0   // back to automatic once shown
                // fix60: a card buffers at its resume point; a Short starts from the beginning.
                if r.resumedAt > 0 { r.player.seek(to: .zero, completionHandler: { _ in }) }
                r.player.automaticallyWaitsToMinimizeStalling = !PlayerModel.noWaitBuffer
                if CommandLine.arguments.contains("-mute") { r.player.isMuted = true }
                return Slot(player: r.player, presentation: r.presentation, vision: r.vision,
                            path: (r.vision != nil ? "visionHLS" : "sidx") + " (prepared)", listed: entry.yt.quickLength,
                            builtAt: entry.readyAt ?? Date())
            }
            slots[i] = t
            return t
        }
        let t = Task { await self.build(video, height: height) }
        slots[i] = t
        return t
    }

    /// Looks the Short up and builds its player (visionOS HLS first, else sidx).
    private func build(_ video: VideoItem, height: Int) async -> Slot? {
        do {
            let started = Date()
            let yt = YouTube(videoID: video.id, methods: [.local])
            /// A player for the item, buffered, as both paths below need.
            func ready(_ item: AVPlayerItem) async -> AVPlayer {
                let player = AVPlayer(playerItem: item)
                player.automaticallyWaitsToMinimizeStalling = !PlayerModel.noWaitBuffer
                if CommandLine.arguments.contains("-mute") { player.isMuted = true }
                for _ in 0..<50 where item.status == .unknown { try? await Task.sleep(nanoseconds: 100_000_000) }
                if item.status == .readyToPlay { _ = await player.preroll(atRate: 1) }
                return player
            }
            guard var streams = try? await Prefetch.lookup(yt) else {
                AutoTest.log("shorts: \(video.id) lookup failed")
                return nil
            }
            guard !stopped else { return nil }   // Shorts closed meanwhile: build no player
            // Main path: YouTube's own HLS stream from the visionOS answer (no cut-off
            // after a minute, so long Shorts and loops keep playing).
            if PlayerModel.visionHLS, let url = yt.quickHLS, yt.firstSourceStreams.isEmpty {
                let subs = PlayerModel.noCaptions ? [] : yt.captionTracks.map { HLSPresentation.Subtitle(name: $0.name, language: $0.languageCode, url: $0.vttURL) }
                if let vh = try? await VisionHLS.make(url, maxHeight: height, captions: subs, length: yt.quickLength) {
                    let player = await ready(AVPlayerItem(asset: vh.asset))
                    AutoTest.log("shorts: \(video.id) ready in \(String(format: "%.1f", Date().timeIntervalSince(started))) s, path: visionHLS, \(vh.summary)")
                    return Slot(player: player, presentation: nil, vision: vh, path: "visionHLS", listed: yt.quickLength)
                }
                AutoTest.log("shorts: \(video.id) visionOS HLS master not read, using the sidx path")
            }
            // -fastpress skipped the usual sources for HLS; it wasn't used, so ask them.
            if PlayerModel.fastPress, yt.firstSourceStreams.isEmpty, (try? StreamPicker.pick(streams, maxHeight: height)) == nil {
                AutoTest.log("shorts: \(video.id) fastpress fallback, asking the usual sources")
                streams = (try? await yt.streams) ?? streams
            }
            guard let picked = try? StreamPicker.pick(streams, maxHeight: height) else {
                AutoTest.log("shorts: \(video.id) nothing playable")
                return nil
            }
            let hold = picked.best.availableAt.timeIntervalSinceNow
            if hold > 0 {
                // Links under an ad hold must not be touched early.
                AutoTest.log("shorts: \(video.id) held \(Int(hold.rounded(.up))) s for an ad")
                try? await Task.sleep(nanoseconds: UInt64((hold + 0.5) * 1_000_000_000))
            }
            guard let built = try? await PlayerModel.buildItem(picked.best, fallback: picked.fallback, all: streams,
                                                             captions: yt.captionTracks,
                                                             note: { AutoTest.log("shorts: \($0)") }) else { return nil }
            let player = await ready(built.item)
            AutoTest.log("shorts: \(video.id) ready in \(String(format: "%.1f", Date().timeIntervalSince(started))) s, path: sidx")
            return Slot(player: player, presentation: built.presentation, path: "sidx", listed: yt.quickLength)
        }
    }

    /// The old item's asset (it keeps its links and loader) in a new item.
    private func freshItem(_ player: AVPlayer) {
        guard let old = player.currentItem else { return }
        player.replaceCurrentItem(with: AVPlayerItem(asset: old.asset))
    }

    /// fix39, as videos in fix38: not moving 1 s after the swipe gets one fresh item
    /// from the same links; still not moving at 8 s, the player stops (the request
    /// guard only arms once the picture moves, so nothing else would stop it).
    private func watchStart(_ player: AVPlayer, index i: Int, since asked: Date) {
        let start = player.currentTime().seconds
        Task { @MainActor [weak self, weak player] in
            var retried = false
            while true {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self, let player, !self.stopped, self.index == i, self.current === player else { return }
                if player.currentTime().seconds > start + 0.03 { self.watchMidPlay(player, index: i); return }
                let waited = Date().timeIntervalSince(asked)
                let status = ["paused", "waiting", "playing"][player.timeControlStatus.rawValue]
                let reason = player.reasonForWaitingToPlay?.rawValue ?? "-"
                if !retried, waited >= 1 {
                    retried = true
                    AutoTest.log("shorts: \(self.items[i].id) NOT moving 1 s after the swipe (\(status), \(reason)), fresh item from the same links")
                    self.freshItem(player)
                    self.watchLoop(player)   // the loop observer follows the new item
                    player.play()
                } else if waited >= 8 {
                    AutoTest.log("shorts: \(self.items[i].id) NOT moving 8 s after the swipe (\(status), \(reason)), stopped")
                    player.pause()
                    player.replaceCurrentItem(with: nil)
                    self.slots[i] = nil
                    self.current = nil
                    self.status = "This Short didn't start, so ClearTube stopped loading it."
                    return
                }
            }
        }
    }

    /// fix42: mid-play stall, as videos. Not moving for 3 s while it should play:
    /// log, then one fresh item from the same links at the same point; a second
    /// stall on this Short stops it with a status line.
    private func watchMidPlay(_ player: AVPlayer, index i: Int) {
        Task { @MainActor [weak self, weak player] in
            var lastPos = player?.currentTime().seconds ?? 0
            var stillSince = Date()
            var retried = false
            while true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, let player, !self.stopped, self.index == i, self.current === player else { return }
                let t = player.currentTime().seconds
                let shouldPlay = player.rate > 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                if t != lastPos || !shouldPlay { lastPos = t; stillSince = Date(); continue }
                guard Date().timeIntervalSince(stillSince) >= 3 else { continue }
                AutoTest.log("shorts: \(self.items[i].id) stalled at \(Int(t.isFinite ? t : 0)) s for 3 s, \(StallReport.state(player)); \(StallReport.lines(player.currentItem))")
                if retried {
                    AutoTest.log("shorts: \(self.items[i].id) stalled again, stopped")
                    player.pause()
                    player.replaceCurrentItem(with: nil)
                    self.slots[i] = nil
                    self.current = nil
                    self.status = "This Short got stuck, so ClearTube stopped loading it."
                    return
                }
                retried = true
                AutoTest.log("shorts: \(self.items[i].id) stall recovery: fresh item from the same links at \(Int(t.isFinite ? t : 0)) s")
                self.freshItem(player)
                self.watchLoop(player)
                if t.isFinite, t > 0.5 { player.seek(to: CMTime(seconds: t, preferredTimescale: 600), completionHandler: { _ in }) }
                player.play()
                stillSince = Date()
            }
        }
    }

    /// Shorts loop, like the official app.
    private func watchLoop(_ player: AVPlayer) {
        if let o = loopObserver { NotificationCenter.default.removeObserver(o) }
        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak player] _ in
            player?.seek(to: .zero)
            player?.play()
        }
    }

    private func watchFirstFrame(_ player: AVPlayer, since asked: Date, after reason: String) {
        if let f = frameToken { f.0.removeTimeObserver(f.1) }
        let start = player.currentTime().seconds
        let token = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, let f = self.frameToken, t.seconds > start + 0.03 else { return }
                AutoTest.log("shorts: first frame moving, \(String(format: "%.2f", Date().timeIntervalSince(asked))) s after the \(reason)")
                f.0.removeTimeObserver(f.1)
                self.frameToken = nil
            }
        }
        frameToken = (player, token)
    }
}

struct ShortsPlayerScreen: View {
    @StateObject private var model: ShortsModel
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var account: Account

    init(queue: ShortsQueue) { _model = StateObject(wrappedValue: ShortsModel(queue: queue)) }

    /// gapR: right opens a column of actions beside the Short (Like, the channel), as on
    /// YouTube's TV app; left or Back closes it. Up and down still change the Short
    /// while it's closed.
    private enum Spot: Hashable { case short, like, channel }
    @FocusState private var focus: Spot?
    @State private var panel = false
    @State private var liked: Set<String> = []   // Shorts liked here (YouTube said yes)
    @State private var liking = false
    @State private var note: String?

    private var canLike: Bool { account.isSignedIn && AccountActions.writesOn }
    private func channel(of v: VideoItem) -> Channel? {
        guard let id = v.channelID, id.hasPrefix("UC") else { return nil }
        return Channel(id: id, name: v.channel.isEmpty ? "Channel" : v.channel)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player = model.current {
                PlayerLayerView(player: player)
                    .aspectRatio(9 / 16, contentMode: .fit)
                    .frame(maxHeight: .infinity)
                    .id(ObjectIdentifier(player))
            } else if let status = model.status {
                VStack(spacing: 18) {
                    Text(status).font(.system(size: 30)).foregroundStyle(.white.opacity(0.7))
                    Text("Press Select to try again, or swipe down for the next Short")   // gap11
                        .font(.system(size: 24)).foregroundStyle(.white.opacity(0.5))
                }
            } else {
                ProgressView()
            }
            if model.paused, model.current != nil {   // gap11: pause sign, as on YouTube
                Image(systemName: "pause.fill")
                    .font(.system(size: 64, weight: .bold)).foregroundStyle(.white)
                    .padding(44)
                    .background(Circle().fill(.black.opacity(0.55)))
                    .transition(.opacity)
            }
            if let v = model.video {
                VStack(alignment: .leading, spacing: 10) {
                    if !v.title.isEmpty { Text(v.title).font(.system(size: 30, weight: .semibold)).lineLimit(2) }
                    if !v.channel.isEmpty { Text(v.channel).font(.system(size: 24)).foregroundStyle(.white.opacity(0.75)) }
                    Text(canLike || channel(of: v) != nil ? "Down for next, up for previous, right for more"
                                                          : "Down for next, up for previous")
                        .font(.system(size: 20)).foregroundStyle(.white.opacity(0.5))
                }
                .foregroundStyle(.white)
                .frame(width: 520, alignment: .leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(80)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focus, equals: .short)
        .onMoveCommand { direction in
            switch direction {
            case .down: model.move(1)
            case .up: model.move(-1)
            case .right: openPanel()   // gapR
            default: break
            }
        }
        .onChange(of: model.video?.id) { _, _ in if panel { closePanel() } }   // gapR: a new Short closes it
#if os(tvOS)
        .onPlayPauseCommand { model.togglePause() }
#endif
        // gap11: Select pauses and resumes like Play/Pause, or retries a Short that failed.
        .onTapGesture { if model.status != nil { model.retryCurrent() } else { model.togglePause() } }
        .onExitCommand { model.stop(); dismiss() }
        .onAppear {
            let account = self.account
            model.token = {
                guard account.isSignedIn else { return nil }
                return try? await account.accessToken()
            }
            model.start()
        }
        .onDisappear { model.stop() }
        // gapR: after .focusable(), so the column is beside the Short's focus item, not inside it.
        .overlay(alignment: .trailing) { if panel, let v = model.video { actions(v) } }
    }

    // MARK: gapR actions

    private func openPanel() {
        guard let v = model.video, canLike || channel(of: v) != nil else { return }
        note = nil
        panel = true
        DispatchQueue.main.async { focus = canLike ? .like : .channel }
    }

    private func closePanel() {
        panel = false
        focus = .short
    }

    private func actions(_ v: VideoItem) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            if canLike {
                Button {
                    Task { await like(v) }
                } label: {
                    Label(liking ? "…" : liked.contains(v.id) ? "Liked" : "Like",
                          systemImage: liked.contains(v.id) ? "hand.thumbsup.fill" : "hand.thumbsup")
                }
                .focused($focus, equals: .like)
            }
            if let c = channel(of: v) {
                Button {
                    AutoTest.log("shorts: go to channel \(c.id)")
                    model.stop()
                    Playback.shared?.shorts = nil   // close the Shorts player, then open the channel layer
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { Overlays.shared.channel = c }
                } label: {
                    Label(c.name, systemImage: "person.crop.square")
                }
                .focused($focus, equals: .channel)
            }
            if let note { Text(note).font(.system(size: 22)).foregroundStyle(.white.opacity(0.7)) }
        }
        .frame(width: 420, alignment: .leading)
        .padding(.trailing, 80)
        .focusSection()
        .onMoveCommand { if $0 == .left { closePanel() } }
        .onExitCommand { closePanel() }
    }

    /// Like or un-like on the account; the label flips only once YouTube said yes.
    private func like(_ v: VideoItem) async {
        guard !liking, let account = Account.shared else { return }
        liking = true
        defer { liking = false }
        let on = !liked.contains(v.id)
        Pace.note()   // a press
        do {
            try await AccountActions.like(v.id, on, token: try await account.accessToken())
            if on { liked.insert(v.id) } else { liked.remove(v.id) }
            note = nil
            AutoTest.log("shorts: \(on ? "liked" : "like removed") \(v.id)")
        } catch {
            note = "Couldn't \(on ? "like" : "remove the like"): \(error.localizedDescription)"
        }
    }
}

#if canImport(UIKit)
/// Just the picture, with no controls, scaled to fit.
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    final class Coordinator { var shown: NSKeyValueObservation? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> LayerView {
        let v = LayerView()
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = player
        AutoTest.mark("bare layer made")
        context.coordinator.shown = v.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            if layer.isReadyForDisplay { AutoTest.log("video: first frame on screen (bare layer)"); AutoTest.mark("bare layer isReadyForDisplay") }
        }
        return v
    }
    func updateUIView(_ v: LayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
    }
    /// Stop observing before the layer is released (same crash as SystemPlayer).
    static func dismantleUIView(_ v: LayerView, coordinator: Coordinator) {
        coordinator.shown?.invalidate()
        coordinator.shown = nil
        v.playerLayer.player = nil
    }
}

/// Holds Deck's one layer view (fix40). At the root it holds it only while no
/// player screen has it; the player screen always takes it. The view keeps its
/// frames when it moves, so the picture is there at once.
struct DeckHost: UIViewRepresentable {
    let inCover: Bool
    func makeUIView(context: Context) -> UIView {
        let c = UIView()
        c.isUserInteractionEnabled = false
        c.backgroundColor = .clear
        hold(in: c)
        return c
    }
    func updateUIView(_ c: UIView, context: Context) { hold(in: c) }
    private func hold(in c: UIView) {
        let deck = Deck.shared
        let v = deck.view
        guard deck.player != nil, v.superview !== c else { return }
        if !inCover, deck.coverHolder != nil { return }
        v.removeFromSuperview()
        v.translatesAutoresizingMaskIntoConstraints = false
        c.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: c.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: c.trailingAnchor),
            v.topAnchor.constraint(equalTo: c.topAnchor),
            v.bottomAnchor.constraint(equalTo: c.bottomAnchor),
        ])
        AutoTest.trace("hidden layer attached (\(inCover ? "player screen" : "root"))")
        if inCover {
            deck.coverHolder = c
            AutoTest.mark("player screen took the hidden layer, ready \(v.playerLayer.isReadyForDisplay ? "yes" : "no")")
        } else if deck.frontID != nil {
            AutoTest.mark("root holds the hidden layer at the front")
        }
    }
    /// The player screen's holder going: its view goes too, unless the root has it back.
    static func dismantleUIView(_ c: UIView, coordinator: ()) {
        let deck = Deck.shared
        if deck.view.superview === c { deck.view.removeFromSuperview() }
        if deck.coverHolder === c { deck.coverHolder = nil }
    }
}
#else
struct DeckHost: View {   // macOS compile-check stand-in
    let inCover: Bool
    var body: some View { Color.clear }
}
struct PlayerLayerView: View {   // macOS compile-check stand-in
    let player: AVPlayer
    var body: some View { VideoPlayer(player: player) }
}
#endif
