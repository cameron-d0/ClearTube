import AVFoundation
import SwiftUI

/// A Twitch channel to play full screen.
struct TwitchStream: Identifiable, Hashable { let id: String }   // login name

struct TwitchScreen: View {
    @EnvironmentObject private var library: Library
    @State private var name = ""
    @State private var playing: TwitchStream?
    @FocusState private var focusedLogin: String?
    @State private var restTask: Task<Void, Never>?
    @State private var typedTask: Task<Void, Never>?
    /// Twitch's most-watched live channels, so ones you don't follow are a press away.
    @State private var top: [TwitchLive.Channel] = []
    @State private var topFailed = false   // gap8
    @State private var topLoading = false   // r3: one at a time
    /// gap18: which followed channels are live now (one Twitch request for all).
    @State private var followedLive: [TwitchLive.Channel] = []
    private let columns = [GridItem(.adaptive(minimum: 300), spacing: 40)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    HStack(spacing: 24) {
                        // Done on the keyboard only closes it, so you then pick Watch or Follow.
                        TextField("Twitch channel name, e.g. shroud", text: $name)
                        Button("Watch", action: watchTyped)
                        Button("Follow") { library.followTwitch(name); name = "" }
                    }
                    if library.twitchChannels.isEmpty {
                        Text("Type a channel name and choose Follow to keep it here.").foregroundStyle(.secondary)
                    }
                    if topFailed {   // gap8: say so instead of a missing row
                        HStack(spacing: 30) {
                            Text("Twitch didn't answer, so Live now isn't showing.").foregroundStyle(.white.opacity(0.7))
                            Button(topLoading ? "Trying…" : "Try again") { Task { await loadTop() } }
                        }
                    }
                    if !top.isEmpty {
                        VStack(alignment: .leading, spacing: 16) {
                            RowTitle(text: "Live now on Twitch")
                            ScrollView(.horizontal) {
                                LazyHStack(spacing: 44) {
                                    ForEach(top) { c in
                                        Button { playing = TwitchStream(id: c.id) } label: { LiveCard(channel: c) }
                                            .buttonStyle(.tvCard)
                                            .modifier(WarmOnRest(login: c.id, reason: "rested on Live now"))
                                    }
                                }
                                .padding(.vertical, 34)
                            }
                            .scrollClipDisabled()
                        }
                    }
                    // gap18: followed channels that are live, as live cards, first.
                    if !followedLive.isEmpty {
                        VStack(alignment: .leading, spacing: 16) {
                            RowTitle(text: "Following, live now")
                            ScrollView(.horizontal) {
                                LazyHStack(spacing: 44) {
                                    ForEach(followedLive) { c in
                                        Button { playing = TwitchStream(id: c.id) } label: { LiveCard(channel: c) }
                                            .buttonStyle(.tvCard)
                                            .focused($focusedLogin, equals: c.id)
                                            .contextMenu {
                                                Button("Unfollow", role: .destructive) { library.unfollowTwitch(c.id) }
                                            }
                                    }
                                }
                                .padding(.vertical, 34)
                            }
                            .scrollClipDisabled()
                        }
                    }
                    let offline = library.twitchChannels.filter { login in !followedLive.contains { $0.id == login } }
                    if !offline.isEmpty && !library.twitchChannels.isEmpty {
                        RowTitle(text: followedLive.isEmpty ? "Following" : "Following, offline")
                    }
                    LazyVGrid(columns: columns, spacing: 40) {
                        ForEach(offline, id: \.self) { login in
                            Button { playing = TwitchStream(id: login) } label: {
                                VStack(spacing: 6) {
                                    Text(login).font(.headline)
                                    Text("Offline").font(.system(size: 20)).foregroundStyle(.secondary)
                                }
                                .frame(width: 300, height: 120)
                                .opacity(0.7)
                            }
                            .buttonStyle(.card)
                            .focused($focusedLogin, equals: login)
                            .contextMenu {
                                Button("Unfollow", role: .destructive) { library.unfollowTwitch(login) }
                            }
                        }
                    }
                }
                .padding(60)
            }
        }
        .fullScreenCover(item: $playing) { TwitchPlayerScreen(login: $0.id) }
        // Open sessions early so Twitch's opening ad runs out before you press.
        .onAppear { for login in library.twitchChannels.prefix(3) { TwitchWarm.warm(login) } }
        .onDisappear { typedTask?.cancel(); restTask?.cancel() }
        .task {
            // -noytfeed runs are Twitch tests, so the row loads there too.
            followedLive = await TwitchLive.live(library.twitchChannels)   // gap18
            if top.isEmpty { await loadTop() }
            guard !Task.isCancelled else { return }   // left the page meanwhile: warm nothing
            for c in top.prefix(5) { TwitchWarm.warmOnRest(c.id, reason: "top 5 when Twitch opened") }
        }
        // A typed name: once 3 letters are in and typing has stopped for 1.5 s.
        .onChange(of: name) { _, typed in
            typedTask?.cancel()
            let l = typed.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "www.", with: "")
                .replacingOccurrences(of: "twitch.tv/", with: "")
            guard l.count >= 3 else { return }
            typedTask = Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Task.isCancelled { TwitchWarm.warmOnRest(l, reason: "typed") }
            }
        }
        .onChange(of: focusedLogin) { _, login in
            restTask?.cancel()
            guard let login else { return }
            restTask = Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Task.isCancelled { TwitchWarm.warm(login) }
            }
        }
    }

    private func loadTop() async {
        guard !topLoading else { return }   // r3: a second press while busy does nothing
        topLoading = true
        defer { topLoading = false }
        let list = await TwitchLive.top(20)
        guard !Task.isCancelled else { return }
        top = list
        topFailed = list.isEmpty   // top() returns [] only on failure: Twitch always has live channels
    }

    private func watchTyped() {
        // Twitch names are letters, digits and _ only; anything else is ignored
        // rather than put into a link (same rule as Follow).
        let l = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "www.", with: "")
            .replacingOccurrences(of: "twitch.tv/", with: "")
        guard !l.isEmpty, l.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return }
        playing = TwitchStream(id: l)
    }
}

@MainActor
final class TwitchPlayerModel: ObservableObject {
    enum Stage { case connecting, skippingAd(Int), playing(AVPlayer), failed(String) }
    @Published private(set) var stage: Stage = .connecting
    @Published private(set) var inBreak = false
    /// When live playback began; a break in the first 20 s is really the opening ad.
    private(set) var playingSince = Date()

    let login: String
    private var filter: TwitchFilter?
    private var task: Task<Void, Never>?
    private var breakWatcher: Timer?
    private var ticks = 0
    /// Recovery state: AVPlayer can stop for good on a live stream whose playlist
    /// stood still during an ad break, so after a break (or a stall) we nudge it.
    private var breakEndedAt: Date?
    private var breakStartedAt: Date?
    private var stalledAt: Date?
    private var stuckTicks = 0
    private var stallObserver: NSObjectProtocol?
    fileprivate var firstFrameTimer: Timer?
    private let requestGuard = RequestGuard()
    /// -twitchdeck: the player came from the hidden layer, so the screen shows that
    /// same layer until Apple's view has a frame.
    @Published private(set) var usedDeck = false
    fileprivate var firstFrameStart: Double?
    fileprivate var firstFrameBegan = Date()
    fileprivate var firstTickLogged = false

    init(login: String) { self.login = login }

    func start() {
        task?.cancel()
        task = Task { await run() }
    }

    func stop() {
        task?.cancel()
        breakWatcher?.invalidate()
        firstFrameTimer?.invalidate(); firstFrameTimer = nil
        requestGuard.stop()
        if let o = stallObserver { NotificationCenter.default.removeObserver(o); stallObserver = nil }
        if case .playing(let p) = stage { p.pause(); Deck.shared.release(p) }
        filter?.stopBackups()
        filter = nil
    }

    private func run() async {
        do {
            stage = .connecting
            let f: TwitchFilter
            let player: AVPlayer
            if let d = TwitchWarm.takeDeck(login) {
                // -twitchdeck: already past the opening ad and playing on the hidden layer.
                f = d.filter
                player = d.player
                player.isMuted = false   // SystemPlayer mutes it again under -mute
                filter = f
                usedDeck = true
                AutoTest.log("twitch: deck player used, \(String(format: "%.1f", d.age)) s on the hidden layer")
                AutoTest.mark("twitch deck player taken")
            } else {
                let master = try await TwitchWarm.session(login)
                f = TwitchFilter(master: master.url, text: master.text)
                let login = self.login
                f.backupProvider = { type, platform in try await Twitch.backupMaster(login: login, playerType: type, platform: platform) }
                filter = f
                let cardFrom = Date()
                defer { AutoTest.log("twitch: opening-ad card shown for \(Int(Date().timeIntervalSince(cardFrom))) s") }
                try await f.waitForLive { [weak self] s in
                    Task { @MainActor in self?.stage = .skippingAd(s); AutoTest.log("twitch: waiting out opening ad, \(s) s") }
                }
                player = AVPlayer(playerItem: AVPlayerItem(asset: f.asset))
            }
            // Apple's default buffering; -nowaitbuffer turns it off for A/B runs only.
            player.automaticallyWaitsToMinimizeStalling = !PlayerModel.noWaitBuffer
            watchFirstFrame(player)
            playingSince = Date()
            stage = .playing(player)
            AutoTest.log("twitch: playing")
            player.play()
            requestGuard.start(player, label: "twitch", suspended: { [weak f] in (f?.inAdBreak ?? false) || (f?.inFakeBreak ?? false) }) { [weak self, weak player] in
                player?.pause()
                player?.replaceCurrentItem(with: nil)
                self?.breakWatcher?.invalidate()
                self?.stage = .failed("The stream got stuck, so ClearTube stopped asking Twitch for it.")
            }
            f.prepareBackup()   // ready for mid-roll breaks
            stallObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.playbackStalledNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stalledAt = Date()
                    AutoTest.log("twitch: playback stalled")
                }
            }
            breakWatcher = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self, weak f, weak player] _ in
                MainActor.assumeIsolated {
                    guard let self, let f, let player else { return }
                    let br = f.inAdBreak
                    if br != self.inBreak { AutoTest.log("twitch: on-screen ad-break notice \(br ? "shown" : "hidden")") }
                    if self.inBreak && !br { self.breakEndedAt = Date(); self.breakStartedAt = nil }
                    if !self.inBreak && br { self.breakStartedAt = Date() }
                    self.inBreak = br
                    self.recoverIfStuck(player, filter: f, inBreak: br)
                    self.ticks += 1
                    if self.ticks % 15 == 0 {   // every 30 s
                        let state = ["paused", "waiting", "playing"][player.timeControlStatus.rawValue]
                        AutoTest.log("twitch: watch \(self.ticks * 2) s, player \(state), ad pieces removed \(f.adPiecesSeen), item \(player.currentItem?.status == .failed ? "FAILED" : "ok")")
                    }
                }
            }
        } catch is CancellationError {
        } catch {
            AutoTest.log("twitch: FAILED \(error.localizedDescription)")
            stage = .failed(error.localizedDescription)
        }
    }
}

extension TwitchPlayerModel {
    /// One log line when the live picture first moves, for press-to-picture times.
    /// Polls currentTime() every 0.1 s with a plain timer: the periodic time
    /// observer never fired on the site-type path (Mac, 11 Dec), so it is not used.
    /// Gives up after 60 s with a line saying what the player was doing.
    fileprivate func watchFirstFrame(_ player: AVPlayer) {
        firstFrameTimer?.invalidate()
        firstFrameBegan = Date()
        firstFrameStart = nil
        firstTickLogged = false
        firstFrameTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self, weak player] timer in
            MainActor.assumeIsolated {
                guard let self, let player else { timer.invalidate(); return }
                let t = player.currentTime().seconds
                let status = player.timeControlStatus
                if !self.firstTickLogged {
                    self.firstTickLogged = true
                    AutoTest.log("twitch: first time tick t=\(t) status=\(status.rawValue)")
                }
                if Date().timeIntervalSince(self.firstFrameBegan) > 60 {
                    let item = player.currentItem?.status.rawValue ?? -1
                    AutoTest.log("twitch: first frame NOT moving after 60 s (t=\(t) status=\(status.rawValue) item=\(item))")
                    timer.invalidate(); self.firstFrameTimer = nil
                    return
                }
                guard status == .playing, t.isFinite else { return }
                guard let s = self.firstFrameStart else { self.firstFrameStart = t; return }
                if t > s + 0.05 {
                    AutoTest.log("twitch: first frame moving")
                    AutoTest.mark("twitch first frame moving")
                    timer.invalidate(); self.firstFrameTimer = nil
                }
            }
        }
    }

    /// Called every 2 s. Within 90 s of a break ending or a stall, a player that is
    /// paused (not by a break) gets play(); if it is still stuck 6 s later, or has
    /// been "waiting" for 20 s, its item is rebuilt over the same Twitch session.
    fileprivate func recoverIfStuck(_ player: AVPlayer, filter f: TwitchFilter, inBreak br: Bool) {
        let recent: (Date?) -> Bool = { d in d.map { Date().timeIntervalSince($0) < 90 } ?? false }
        let status = player.timeControlStatus
        if br {
            // A paused player stops refreshing the playlist, so we would never see
            // the break end: keep it asking (it waits at the live edge). A break
            // that seems to last over 60 s is treated as stuck and rebuilt (harmless during a real break: the rebuilt player waits too).
            if status == .paused {
                stuckTicks += 1
                if stuckTicks % 2 == 0 { AutoTest.log("twitch: player paused during a break, keeping it waiting for live"); player.play() }
            }
            if let s = breakStartedAt, Date().timeIntervalSince(s) > 60, status != .playing {
                AutoTest.log("twitch: break over 60 s, rebuilding the player")
                breakStartedAt = Date()
                rebuild(player, filter: f)
            }
            return
        }
        let stuck = ((status == .paused && (recent(breakEndedAt) || recent(stalledAt)))
                            || status == .waitingToPlayAtSpecifiedRate)
        guard stuck else { stuckTicks = 0; return }
        stuckTicks += 1
        if status == .paused && stuckTicks == 1 {
            AutoTest.log("twitch: player stopped after a break/stall, resuming")
            player.play()
        } else if (status == .paused && stuckTicks >= 3) || stuckTicks >= 10 {
            AutoTest.log("twitch: player still stuck (\(status == .paused ? "paused" : "waiting")), rebuilding it")
            breakEndedAt = Date()
            rebuild(player, filter: f)
        }
    }

    /// New item over the same Twitch session, joined at the live edge.
    fileprivate func rebuild(_ player: AVPlayer, filter f: TwitchFilter) {
        let item = AVPlayerItem(asset: f.freshAsset())
        player.replaceCurrentItem(with: item)
        stuckTicks = 0
        Task { @MainActor in
            // Rejoin at the live edge rather than replaying stale pieces.
            for _ in 0..<20 where item.status != .readyToPlay { try? await Task.sleep(nanoseconds: 250_000_000) }
            if let r = item.seekableTimeRanges.last?.timeRangeValue, r.duration.seconds > 6 {
                let edge = CMTimeSubtract(r.end, CMTime(seconds: 6, preferredTimescale: 600))
                _ = await player.seek(to: edge)
                AutoTest.log("twitch: rebuilt player joined live edge at \(wholeSeconds(edge.seconds)) s")
            }
            player.play()
        }
    }
}

struct TwitchPlayerScreen: View {
    @StateObject private var model: TwitchPlayerModel
    @Environment(\.dismiss) private var dismiss
    @State private var controllerReady = false

    init(login: String) { _model = StateObject(wrappedValue: TwitchPlayerModel(login: login)) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.stage {
            case .connecting:
                VStack(spacing: 24) { ProgressView(); Text("Connecting to \(model.login)…") }
            case .skippingAd:
                // Every session still had Twitch's opening ad: show the live preview
                // quietly, without a countdown, until the live picture is clean.
                ZStack {
                    RemoteImage(urls: [URL(string: "https://static-cdn.jtvnw.net/previews-ttv/live_user_\(model.login)-1280x720.jpg")!])
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .blur(radius: 30).opacity(0.5).ignoresSafeArea()
                    VStack(spacing: 24) {
                        ProgressView().scaleEffect(1.3)
                        Text(model.login).font(.system(size: 40, weight: .bold))
                        Text("Starting…").font(.system(size: 30)).foregroundStyle(.white.opacity(0.75))
                    }
                }
            case .playing(let player):
                SystemPlayer(player: player, label: "twitch",
                             onReady: { controllerReady = true; Deck.shared.release(player) })
                    .ignoresSafeArea()
                if model.usedDeck && !controllerReady && Deck.shared.player === player {
                    DeckHost(inCover: true).ignoresSafeArea().allowsHitTesting(false)
                }
                if model.inBreak && Date().timeIntervalSince(model.playingSince) < 20 {
                    // An ad that lands just after start is the opening ad arriving late:
                    // cover the held frame with the same card as the opening-ad wait.
                    ZStack {
                        Color.black.ignoresSafeArea()
                        VStack(spacing: 24) {
                            ProgressView().scaleEffect(1.3)
                            Text(model.login).font(.system(size: 40, weight: .bold))
                            Text("Starting…").font(.system(size: 30)).foregroundStyle(.white.opacity(0.75))
                        }
                    }
                } else if model.inBreak {
                    Text("Back to live in a moment")
                        .padding(20).background(.black.opacity(0.7)).clipShape(RoundedRectangle(cornerRadius: 12))
                        .frame(maxHeight: .infinity, alignment: .top).padding(.top, 60)
                }
            case .failed(let msg):
                VStack(spacing: 32) {
                    Text(msg).font(.title3).multilineTextAlignment(.center)
                    HStack(spacing: 40) {
                        Button("Try again") { model.start() }
                        Button("Back") { dismiss() }
                    }
                }
            }
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }
}
