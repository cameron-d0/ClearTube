import AVKit
import SwiftUI

#if os(tvOS)
/// Apple's own full-screen player with the standard Siri Remote controls.
struct SystemPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    var upNext: [VideoItem] = []
    var onPick: (VideoItem) -> Void = { _ in }
    /// Shown in the player's own info panel (swipe down) and while scrubbing.
    var video: VideoItem? = nil
    /// Prefix for the first-frame log line ("youtube" or "twitch").
    var label = "youtube"
    /// After an autoplay replace: no transport bar popping up by itself. Controls
    /// come back 1 s after the first frame, so the person still has them.
    var quietStart = false
    /// Called once when the controller shows its first frame.
    var onReady: () -> Void = {}
    /// gapQ: the height playing now, and what to do when another is picked (nil: no menu).
    var quality = 0
    var onQuality: ((Int) -> Void)? = nil
    @MainActor final class Coordinator {
        var poll: Timer?; var onReady: () -> Void = {}
        /// gap5: which video the transport bar's actions are for, and their state.
        var actionsFor: String?; var liked = false; var saved = false
        /// gapQ: kept current by updateUIViewController, read by the Quality menu.
        var quality = 0; var onQuality: ((Int) -> Void)?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    /// fix55 -detachold: every live Apple player view, so a hand-over can take the old
    /// player off its view before pausing it.
    @MainActor private static let live = NSHashTable<AVPlayerViewController>.weakObjects()
    @MainActor static func detach(_ player: AVPlayer) {
        for vc in live.allObjects where vc.player === player { vc.player = nil }
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        AutoTest.mark("SystemPlayer make started")
        let warm = Deck.shared.takeWarmVC(for: player)
        let vc = warm ?? AVPlayerViewController()
        if warm != nil { AutoTest.mark("SystemPlayer using the view made ahead (-warmvc)") }
        Self.live.add(vc)
        if quietStart { vc.showsPlaybackControls = false }
        context.coordinator.onReady = onReady
        let quiet = quietStart
        if CommandLine.arguments.contains("-mute") { player.isMuted = true }   // silent test runs
        vc.player = player
        // The moment the first picture is actually on screen. Polled every 50 ms
        // (up to 30 s), not observed: KVO here never fired for a prepared player,
        // and a KVO left registered crashed on Back.
        let label = self.label
        let began = Date()
        context.coordinator.poll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak vc, weak coordinator = context.coordinator] t in
            MainActor.assumeIsolated {
                guard let vc else { t.invalidate(); return }
                if vc.isReadyForDisplay {
                    AutoTest.log("\(label): first frame on screen (player view)")
                    AutoTest.mark("Apple's player view isReadyForDisplay")
                    t.invalidate()
                    coordinator?.onReady()
                    if quiet {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak vc] in
                            MainActor.assumeIsolated { vc?.showsPlaybackControls = true }
                        }
                    }
                } else if Date().timeIntervalSince(began) > 30 {
                    AutoTest.log("\(label): first frame NOT on screen after 30 s (player view)")
                    t.invalidate()
                }
            }
        }
        if let video, let item = player.currentItem { Self.describe(item, as: video) }
        AutoTest.mark("SystemPlayer made")
        return vc
    }

    /// Stop observing before the view controller is released. Leaving it out
    /// crashed on Back (SIGABRT in NSKVODeallocate).
    static func dismantleUIViewController(_ vc: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.poll?.invalidate()
        coordinator.poll = nil
    }

    /// Title, channel, views/age and picture, the way Apple's own TV apps show them.
    static func describe(_ item: AVPlayerItem, as video: VideoItem) {
        func entry(_ id: AVMetadataIdentifier, _ value: Any) -> AVMetadataItem {
            let m = AVMutableMetadataItem()
            m.identifier = id
            m.value = value as? NSCopying & NSObjectProtocol
            m.extendedLanguageTag = "und"
            return m.copy() as! AVMetadataItem
        }
        var items: [AVMetadataItem] = []
        if !video.title.isEmpty { items.append(entry(.commonIdentifierTitle, video.title as NSString)) }
        let sub = [video.channel, video.detail ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        if !sub.isEmpty { items.append(entry(.iTunesMetadataTrackSubTitle, sub as NSString)) }
        item.externalMetadata = items
        Task { @MainActor in
            for url in video.pictures {
                if let image = await ImageStore.load(url), let data = image.jpegData(compressionQuality: 0.85) {
                    item.externalMetadata = items + [entry(.commonIdentifierArtwork, data as NSData)]
                    AutoTest.mark("player artwork set")
                    return
                }
            }
        }
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        AutoTest.mark("SystemPlayer update (in window: \(vc.view.window != nil ? "yes" : "no"), up next \(upNext.count))")
        if vc.player !== player {
            if CommandLine.arguments.contains("-mute") { player.isMuted = true }
            vc.player = player
        }
        // Tabs in the swipe-down panel: Up next (when signed in), then Comments.
        var tabs: [UIViewController] = []
        if !upNext.isEmpty {
            let panel = UpNextPanel(videos: upNext, onPick: onPick)
            if let host = vc.customInfoViewControllers.first(where: { $0 is UIHostingController<UpNextPanel> }) as? UIHostingController<UpNextPanel> {
                host.rootView = panel
                tabs.append(host)
            } else {
                let host = UIHostingController(rootView: panel)
                host.title = "Up next"
                host.preferredContentSize = CGSize(width: 1920, height: 470)
                tabs.append(host)
            }
        }
        if let video {
            // gapI: Description, then Comments; a tab kept from the last video is pointed at this one
            // (it used to keep showing the first video's comments after an autoplay).
            if let host = vc.customInfoViewControllers.first(where: { $0 is UIHostingController<DescriptionPanel> }) as? UIHostingController<DescriptionPanel> {
                if host.rootView.videoID != video.id { host.rootView = DescriptionPanel(videoID: video.id) }
                tabs.append(host)
            } else {
                let host = UIHostingController(rootView: DescriptionPanel(videoID: video.id))
                host.title = "Description"
                host.preferredContentSize = CGSize(width: 1920, height: 470)
                tabs.append(host)
            }
            if let host = vc.customInfoViewControllers.first(where: { $0 is UIHostingController<CommentsPanel> }) as? UIHostingController<CommentsPanel> {
                if host.rootView.videoID != video.id { host.rootView = CommentsPanel(videoID: video.id) }
                tabs.append(host)
            } else {
                let host = UIHostingController(rootView: CommentsPanel(videoID: video.id))
                host.title = "Comments"
                host.preferredContentSize = CGSize(width: 1920, height: 420)
                tabs.append(host)
            }
        }
        if tabs.map(ObjectIdentifier.init) != vc.customInfoViewControllers.map(ObjectIdentifier.init) {
            vc.customInfoViewControllers = tabs
        }
        context.coordinator.quality = quality   // gapQ
        context.coordinator.onQuality = onQuality
        // gap5: Like and Watch later in the transport bar, signed in, YouTube only.
        // gap6: plus Channel, signed in or not, when the video's channel is known.
        // gap15: plus Speed, always, and the captions default from Settings.
        if label == "youtube", let video, context.coordinator.actionsFor != video.id {
            context.coordinator.actionsFor = video.id
            context.coordinator.liked = false
            context.coordinator.saved = false
            Self.setActions(vc, video: video, coordinator: context.coordinator)
            if let item = player.currentItem { Captions.applyDefault(to: item) }
        }
    }

    /// gapQ: quality for this video, like the YouTube app's: 1080p down to 360p, the
    /// playing one ticked. Settings' "Highest quality" stays the starting point.
    static func qualityMenu(_ vc: AVPlayerViewController, _ c: Coordinator) -> UIMenu {
        let heights = [1080, 720, 480, 360]
        let actions = heights.map { h in
            let a = UIAction(title: "\(h)p") { [weak vc, weak c] _ in
                Task { @MainActor in
                    guard let vc, let c else { return }
                    AutoTest.log("player: quality \(h)p picked")
                    c.quality = h
                    c.onQuality?(h)
                    vc.transportBarCustomMenuItems = vc.transportBarCustomMenuItems.map {
                        (($0 as? UIMenu)?.title == "Quality" ? qualityMenu(vc, c) as UIMenuElement : $0)
                    }
                }
            }
            a.state = h == c.quality ? .on : .off
            return a
        }
        return UIMenu(title: "Quality", image: UIImage(systemName: "slider.horizontal.3"), children: actions)
    }

    /// gap15: playback speed, 0.5x to 2x, kept for the rest of this video.
    static func speedMenu(_ vc: AVPlayerViewController) -> UIMenu {
        let now = vc.player?.defaultRate ?? 1
        let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]
        let actions = speeds.map { r in
            let a = UIAction(title: r == 1 ? "Normal" : String(format: "%gx", r)) { [weak vc] _ in
                Task { @MainActor in
                    guard let vc, let p = vc.player else { return }
                    p.defaultRate = r
                    if p.rate > 0 { p.rate = r }
                    AutoTest.log("player: speed \(r)x")
                    vc.transportBarCustomMenuItems = vc.transportBarCustomMenuItems.map {
                        (($0 as? UIMenu)?.title == "Speed" ? speedMenu(vc) as UIMenuElement : $0)
                    }
                }
            }
            a.state = abs(r - now) < 0.01 ? .on : .off
            return a
        }
        return UIMenu(title: "Speed", image: UIImage(systemName: "speedometer"), children: actions)
    }

    /// gap5: the transport bar's Like and Watch later buttons. Each press asks YouTube
    /// first and flips the button only when YouTube said yes.
    static func setActions(_ vc: AVPlayerViewController, video: VideoItem, coordinator c: Coordinator) {
        func act(_ title: String, _ icon: String, on: Bool, _ run: @escaping @MainActor (String) async throws -> Void) -> UIAction {
            let a = UIAction(title: title, image: UIImage(systemName: icon)) { [weak vc, weak c] _ in
                Task { @MainActor in
                    guard let account = Account.shared else { return }
                    do {
                        try await run(try await account.accessToken())
                        if let vc, let c { setActions(vc, video: video, coordinator: c) }
                    } catch {
                        AutoTest.log("player: \(title) failed: \(error.localizedDescription)")
                    }
                }
            }
            a.state = on ? .on : .off
            return a
        }
        let id = video.id
        var items: [UIMenuElement] = []
        if let cid = video.channelID, cid.hasPrefix("UC") {   // gap6
            let channel = Channel(id: cid, name: video.channel.isEmpty ? "Channel" : video.channel)
            items.append(UIAction(title: video.channel.isEmpty ? "Channel" : video.channel, image: UIImage(systemName: "person.crop.square")) { _ in
                Task { @MainActor in
                    AutoTest.log("player: go to channel \(cid)")
                    Overlays.shared.openChannelFromPlayer(channel)
                }
            })
        }
        items.append(speedMenu(vc))   // gap15
        if c.onQuality != nil { items.append(qualityMenu(vc, c)) }   // gapQ
        guard Account.shared?.isSignedIn == true, AccountActions.writesOn else { vc.transportBarCustomMenuItems = items; return }   // gap5b
        vc.transportBarCustomMenuItems = items + [
            act(c.liked ? "Liked" : "Like", c.liked ? "hand.thumbsup.fill" : "hand.thumbsup", on: c.liked) { [weak c] token in
                guard let c else { return }
                try await AccountActions.like(id, !c.liked, token: token)
                c.liked.toggle()
            },
            act(c.saved ? "Saved to Watch later" : "Watch later", c.saved ? "clock.badge.checkmark.fill" : "clock", on: c.saved) { [weak c] token in
                guard let c else { return }
                try await AccountActions.watchLater(id, !c.saved, token: token)
                c.saved.toggle()
            },
        ]
    }
}

/// The "Up next" tab in the player's swipe-down panel.
struct UpNextPanel: View {
    let videos: [VideoItem]
    let onPick: (VideoItem) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: VideoCard.gap) {   // L9: the same gap as the rows
                ForEach(videos.prefix(20)) { v in
                    Button { onPick(v) } label: { VideoCard(video: v) }
                        .buttonStyle(.tvCard)
                }
            }
            .padding(40)
        }
    }
}
#else
/// macOS stand-in, used only for the compile check on a Mac without the tvOS SDK.
struct SystemPlayer: View {
    let player: AVPlayer
    var upNext: [VideoItem] = []
    var onPick: (VideoItem) -> Void = { _ in }
    var video: VideoItem? = nil
    var label = "youtube"
    var quietStart = false
    var onReady: () -> Void = {}
    var quality = 0
    var onQuality: ((Int) -> Void)? = nil
    var body: some View { VideoPlayer(player: player) }
}
#endif
