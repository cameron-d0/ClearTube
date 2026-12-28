import SwiftUI

/// Continue watching, then the newest uploads from your subscriptions.
/// Shown when you're not signed in: no recommendations without an account.
struct HomeScreen: View {
    @EnvironmentObject private var library: Library
    @State private var feed: [VideoItem] = []
    @State private var loading = false
    @State private var loadedFor: [Channel] = []
    @State private var loadedAt = Date.distantPast   // gap3
    @State private var failedChannels = 0   // gap8
    /// gapN v2: the one queued retry, cancelled when Home goes.
    @State private var retryTask: Task<Void, Never>?
    @State private var offlineRetried = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.railPage) private var railPage

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 40) {
                    SignInNoticeBanner()   // gap10: shows only after YouTube ended a sign-in
                    TwitchLiveRow()   // gap18: followed Twitch channels that are live, as on the signed-in Home
                    if !library.continueWatching.isEmpty {
                        VideoShelf(title: "Continue watching", videos: library.continueWatching)
                    }
                    if library.subscriptions.isEmpty {
                        Text("Search for a channel and choose Subscribe. Its new videos will appear here.")
                            .foregroundStyle(.secondary)
                    } else if loading && feed.isEmpty && failedChannels == 0 {   // gap8: a retry keeps its message and button
                        ProgressView("Loading your subscriptions…")
                    } else {
                        // gap8: say when channels couldn't be read, with a way to retry.
                        if failedChannels > 0 {   // stays while retrying, so the focused button isn't removed
                            HStack(spacing: 30) {
                                Text(failedChannels == library.subscriptions.count
                                     ? "Couldn't load your subscriptions. Check the Apple TV's internet connection."
                                     : "Couldn't load \(failedChannels) of your \(library.subscriptions.count) channels.")
                                    .foregroundStyle(.white.opacity(0.7))
                                Button(loading ? "Trying…" : "Try again") { Task { await refresh(force: true) } }   // not .disabled: tvOS moves focus off a disabled button
                            }
                        }
                        if !feed.isEmpty {
                            VideoShelf(title: "Latest from your subscriptions", videos: Array(feed.prefix(40)))
                        } else if failedChannels == 0 && !loading {
                            Text("No recent uploads from your channels.").foregroundStyle(.secondary)   // gap8
                        }
                        if feed.count > 40 {   // gap8: no bare "Older" header over nothing
                            Text("Older").font(.headline)
                            VideoGrid(videos: Array(feed.dropFirst(40).prefix(120)))
                        }
                    }
                }
                .padding(60)
            }
        }
        .task(id: library.subscriptions) { await refresh() }
        // gap3: newest uploads fetched again when you come back after 15 minutes or more.
        .onChange(of: scenePhase) { _, phase in if phase == .active { refreshIfOld() } }
        .onChange(of: railPage.shown) { _, shown in if shown { refreshIfOld() } }
        .onChange(of: railPage.reselected) { _, _ in refreshIfOld(after: 60) }
        // gapN: channels that couldn't be read are tried once more when the network is back.
        .onReceive(Reconnect.back) { _ in
            guard failedChannels > 0, railPage.shown else { return }
            retryTask?.cancel()
            retryTask = Reconnect.paced("home reconnect") { if railPage.shown { await refresh(force: true) } }
        }
        .onDisappear { retryTask?.cancel(); retryTask = nil }   // gapN v2
    }

    private func refreshIfOld(after: TimeInterval = FeedScreen.staleAfter) {
        guard railPage.shown, !loading, !library.subscriptions.isEmpty,
              Date().timeIntervalSince(loadedAt) >= after else { return }
        if let p = Playback.shared, p.current != nil || p.shorts != nil || p.twitch != nil { return }
        guard Pace.allowAutomatic("home refresh") else { return }
        AutoTest.log("home: refresh (\(Int(Date().timeIntervalSince(loadedAt))) s old)")
        Task { await refresh(force: true) }
    }

    private func refresh(force: Bool = false) async {
        guard !loading, force || loadedFor != library.subscriptions else { return }   // gap3: one at a time
        loading = true
        let subs = library.subscriptions
        let result = await ChannelFeed.homeResult(for: subs)
        loading = false
        // r3: a load cancelled by a subscription change still blocked the new one (the
        // loading guard), and its result was thrown away, leaving "No recent uploads".
        // Keep a result that's still for the current list; otherwise load the new list.
        guard subs == library.subscriptions else { await refresh(); return }
        failedChannels = result.failed
        // gap3/gap8: if every channel failed, keep what was on screen and don't mark
        // the list as loaded, so the next visit or Try again fetches it again.
        if result.failed == subs.count && !subs.isEmpty {
            // gapN v2: every channel failing is the network (errors are per channel here):
            // once more 5 s later, paced.
            if !offlineRetried {
                offlineRetried = true
                retryTask?.cancel()
                retryTask = Reconnect.paced("home retry after offline", after: 5) { if railPage.shown { await refresh(force: true) } }
            }
            return
        }
        offlineRetried = false
        feed = result.videos
        loadedFor = subs
        loadedAt = Date()
    }
}

/// gapW: the signed-in Home: YouTube's TV Home rows, with followed Twitch channels that
/// are live and Continue watching from this Apple TV's own progress on top (no request;
/// the same row as the signed-out Home), so a half-watched video is one press away.
/// When YouTube's own reply already has that row, the local one is left out.
struct SignedInHome: View {
    @State private var youTubeHasRow = false

    var body: some View {
        FeedScreen(browseID: TVFeed.home, header: AnyView(HomeHeader(showContinue: !youTubeHasRow)),
                   onPage: { page in
                       youTubeHasRow = page.shelves.contains { Self.isContinueRow($0.title) }
                   })
    }

    /// YouTube's names for the row (English; another language shows both rows).
    static func isContinueRow(_ title: String) -> Bool {
        let t = title.lowercased()
        return t.contains("continue watching") || t.contains("keep watching") || t.contains("resume watching")
    }
}

struct HomeHeader: View {
    var showContinue = true
    @EnvironmentObject private var library: Library

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HomeSearchBar()   // L6b: YouTube's TV Home opens with a Search bar above the rows
            TwitchLiveRow()
            if showContinue, !library.continueWatching.isEmpty {
                VideoShelf(title: "Continue watching", videos: library.continueWatching)
            }
        }
    }
}
