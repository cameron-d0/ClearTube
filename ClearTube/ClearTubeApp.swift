import SwiftUI
import os

@main
struct ClearTubeApp: App {
    @StateObject private var library = Library()
    @StateObject private var playback = Playback()
    @StateObject private var account = Account()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
                .environmentObject(playback)
                .environmentObject(account)
        }
    }
}

/// Which video is playing full screen. Any screen can start playback.
@MainActor
final class Playback: ObservableObject {
    /// For buttons that only start playback: calling through this doesn't make
    /// every tile re-render when a video opens, as observing Playback did (fix40).
    private(set) static weak var shared: Playback?
    init() { Playback.shared = self }
    @Published var current: VideoItem?
    /// True while one handed-over video replaces another, so closing the old
    /// player doesn't send you back to the YouTube app.
    var replacing = false
    /// A Twitch channel opened from Home's "Live on Twitch" row.
    @Published var twitch: TwitchStream?

    /// Shorts open in their own vertical player, with the row's other Shorts.
    @Published var shorts: ShortsQueue?
    func playShorts(_ list: [VideoItem], from video: VideoItem) {
        AutoTest.log("press: play short \(video.id) (\(list.count) in row)")
        TwitchWarm.dropDeckNow()
        Pace.note()
        let items = list.isEmpty ? [video] : list
        shorts = ShortsQueue(items: items, start: items.firstIndex(of: video) ?? 0)
    }

    func play(_ video: VideoItem) {
        AutoTest.pressed()
        AutoTest.log("press: play \(video.id)")
        TwitchWarm.dropDeckNow()
        Pace.note()
        // A buffered player starts now, its warm hidden layer comes to the front,
        // and the player screen appears without its slide-in animation.
        if Prefetch.startNow(video.id, front: true) {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { current = video }
        } else {
            Prefetch.pressStart(video.id)   // fix61 -pressstart
            current = video
        }
        AutoTest.mark("playback.current set")
    }

    /// Swap the playing video for another (up next, or a new hand-over) inside
    /// the same full-screen cover: no close and reopen, so no black gap. It used
    /// to set nil, then the new video 0.4 s later, which closed the cover and
    /// made two player screens (autoplay test: "player closed" twice, then a
    /// second, full lookup). A prepared player starts at once, as from a press.
    func replace(with video: VideoItem) {
        guard current != nil else { play(video); return }
        AutoTest.log("player: replacing with \(video.id) in the same cover")
        replacing = true
        Prefetch.startNow(video.id)
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { current = video }
        Task {
            // The old screen can take 1 to 2 s to go (T3c/T3d), and its onDisappear
            // reads this, so keep it long enough.
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            replacing = false
        }
    }
}

/// The top bar on tvOS: swipe up on the remote to reach it, left/right to switch.
struct RootView: View {
    @EnvironmentObject private var playback: Playback
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var account: Account
    @State private var twitchStream: TwitchStream?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let _ = AutoTest.mark("RootView body")
        tabs
        .id(account.isSignedIn)   // rebuild the menu when you sign in or out
        // The newest prepared player's warm layer: hidden, and at the front from the
        // press until the player screen takes the same layer (S1, fix40).
        .overlay(DeckLayer())
        // Shown while a video is set. Keyed on whether there is one, not on which,
        // so replacing the video swaps the screen inside the cover (see replace).
        .fullScreenCover(isPresented: Binding(get: { playback.current != nil },
                                              set: { if !$0 { playback.current = nil } })) {
            if let video = playback.current {
                PlayerScreen(video: video)
                    .id(video.id)   // a new video gets a new player, not the old one restarted
            }
        }
        .fullScreenCover(item: $twitchStream) { TwitchPlayerScreen(login: $0.id) }
        .fullScreenCover(item: $playback.shorts) { ShortsPlayerScreen(queue: $0) }
        .fullScreenCover(item: $playback.twitch) { TwitchPlayerScreen(login: $0.id) }
        // fix46: which object re-renders the root (and so re-inits the player screen) after a press.
        .onReceive(library.objectWillChange) { _ in AutoTest.mark("RootView: Library changed") }
        .onReceive(account.objectWillChange) { _ in AutoTest.mark("RootView: Account changed") }
        .onReceive(playback.objectWillChange) { _ in AutoTest.mark("RootView: Playback changed") }
        .onOpenURL { url in
            guard let video = Handoff.video(from: url) else { return }
            AutoTest.log("handoff \(video.id) at \(Int(video.startAt ?? 0)) s")
            twitchStream = nil
            UpNext.clear()   // gap9 r3: a hand-over isn't from a playlist page
            playback.replace(with: video)
        }
        .onChange(of: scenePhase) { _, phase in
            TwitchWarm.appActive = phase == .active
            Pace.becameActive(phase == .active)
            AutoTest.log("app: \(phase == .active ? "active" : phase == .inactive ? "inactive" : "background")")
        }
        .task {
            // Followed Twitch channels that are live get a session now, past their opening ad later.
            await TwitchWarm.keepFollowedReady({ library.twitchChannels }, active: { TwitchWarm.appActive && Date() >= Pace.holdUntil })
        }
        .task {
            // -a8caps: how much memory is left before tvOS would stop the app, every 30 s.
            #if os(tvOS)
            guard CommandLine.arguments.contains("-a8caps") else { return }
            while !Task.isCancelled {
                AutoTest.log("memory: \(os_proc_available_memory() / 1_048_576) MB left before the limit")
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
            #endif
        }
        .task { await Guide.refreshIfStale() }   // L8: -guiderail only; 60 s after launch, paced
        .task {
            AutoTest.startMainWatch()
            Prefetch.resumePoint = { [library] id in library.resumePoint(for: id) }   // fix60
            AutoTest.log("launched, \(library.subscriptions.count) subscriptions")
            await AutoTest.run(playback: playback, library: library) { twitchStream = TwitchStream(id: $0) }
        }
    }

    /// Signed in: your YouTube (Home, Subscriptions, Library). Signed out:
    /// ClearTube's own home and subscriptions. Both use the left rail.
    @ViewBuilder private var tabs: some View {
        if account.isSignedIn {
            RailRoot(items: Guide.railItems(fallback: [.search, .home, .subscriptions, .library, .twitch, .settings])) { item in   // L8 v2
                switch item {
                case .home: NavigationStack { SignedInHome() }   // gapW
                case .subscriptions: NavigationStack { SubscriptionsSplit() }   // L7
                case .library: LibraryScreen()
                case .search: SearchScreen()
                case .twitch: TwitchScreen()
                case .settings: SettingsScreen()
                default: GuidePage(item: item)   // L8 v2: a channel shortcut or topic page
                }
            }
        } else {
            RailRoot(items: [.search, .home, .subscriptions, .twitch, .settings]) { item in
                switch item {
                case .home: HomeScreen()
                case .subscriptions: SubscriptionsScreen()
                case .search: SearchScreen()
                case .twitch: TwitchScreen()
                default: SettingsScreen()   // .settings, .library (and L8's guide slots, never listed here)
                }
            }
        }
    }
}
