import SwiftUI

/// A channel's page, with Subscribe / Unsubscribe. gapC: signed in, it's the channel as
/// YouTube's TV app shows it (For You, Videos, Shorts, Live, playlists… each row growing as
/// you reach its end); signed out, the channel's latest 15 uploads from its public feed.
struct ChannelScreen: View {
    let channel: Channel
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var account: Account
    /// gap5: signed in, the button follows the YouTube account (nil until known).
    @State private var subscribed: Bool?
    @State private var changing = false
    /// gap5: the account read has finished (subscribed may still be nil: unknown).
    @State private var checked = false
    @State private var videos: [VideoItem] = []
    @State private var status: String?   // gapC: load() sets "Loading…" (the feed page has its own skeleton)
    @State private var failed = false
    @State private var loading = false

    /// gapC: the TV channel page (browse of the UC id, the request the TV app makes).
    /// gapC2: signed out too, with no token; if that fails, the public feed instead.
    private var tvPage: Bool { channel.id.hasPrefix("UC") && !(tvFailed && !account.isSignedIn) }
    @State private var tvFailed = false
    /// gapN v2: the one queued retry of the public feed, cancelled with the page.
    @State private var retryTask: Task<Void, Never>?
    @State private var offlineRetried = false
    /// gapX: the rail page holding this channel is shown (kept-alive pages are only hidden).
    @Environment(\.railPage) private var railPage
    @State private var shown = true

    var body: some View {
        Group {
            if tvPage {
                FeedScreen(browseID: channel.id, header: AnyView(header.padding(.trailing, 64)),
                           onPage: { pageLoaded($0) }, signedOut: !account.isSignedIn,
                           onFailed: {
                               if account.isSignedIn {   // signed in: the page's Try again; Subscribe stops checking
                                   if !checked { checked = true; status = Self.unknownState }
                                   return
                               }
                               AutoTest.log("channel: TV page for \(channel.id) failed signed out, using the public feed")
                               tvFailed = true
                           })
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 36) {
                        header
                        if failed {   // gap8: stays while retrying, so the focused button isn't removed
                            Button(loading ? "Trying…" : "Try again") { Task { await load() } }   // a press while loading does nothing (load's guard)
                        }
                        VideoGrid(videos: videos)
                    }
                    .padding(60)
                }
                .task { await load() }
                // gapN: the public feed failed: once more when the network is back, paced.
                .onReceive(Reconnect.back) { _ in
                    guard failed else { return }
                    retryTask?.cancel()
                    retryTask = Reconnect.paced("channel reconnect") { if shown { await load() } }   // gapX
                }
                .onDisappear { retryTask?.cancel(); retryTask = nil }   // gapN v2: nothing for a closed page
            }
        }
        .task(id: needRetry) { await subscribedRetry() }   // gapC v2: no request of its own unless the page didn't say
        .onChange(of: railPage.shown, initial: true) { _, now in shown = now }   // gapX
    }

    /// The channel's name and Subscribe button, with any message under them.
    private var header: some View {
        VStack(alignment: .leading, spacing: 36) {
            HStack(spacing: 40) {
                ChannelBadge(channel: channel)
                Text(channel.name).font(.title2)
                Spacer()
                if account.isSignedIn && AccountActions.writesOn && channel.id.hasPrefix("UC") {   // gap5b
                    // gap5: your YouTube subscriptions, not ClearTube's own list.
                    // Never disabled, so the page always has something to focus (Back works
                    // at once); a press while checking or changing does nothing.
                    Button(!checked ? "Checking…" : changing ? "…" : subscribed == true ? "Subscribed" : "Subscribe") {
                        Task { await toggleAccount() }
                    }
                } else {
                    Button(library.isSubscribed(channel.id) ? "Unsubscribe" : "Subscribe") {
                        library.toggle(channel)
                    }
                }
            }
            if let status { Text(status).foregroundStyle(.secondary) }
        }
    }

    /// gapC v2: the channel page's own reply carries your subscribed state, so opening a
    /// channel sends one browse. Only when the reply doesn't say is it asked for once more,
    /// paced. Unknown stays unknown (nil), never shown as "not subscribed".
    private func pageLoaded(_ page: TVFeed.Page) {
        if !account.isSignedIn, page.shelves.isEmpty {   // gapC2: an empty public page: the feed instead
            AutoTest.log("channel: TV page for \(channel.id) empty signed out, using the public feed")
            tvFailed = true
            return
        }
        guard account.isSignedIn, AccountActions.writesOn, !changing else { return }
        if let on = page.subscribed {
            subscribed = on
            checked = true
            if status == Self.unknownState { status = nil }
            AutoTest.log("account: subscribed state of \(channel.id) from the channel page: \(on)")
        } else if !checked {
            AutoTest.log("account: subscribed state of \(channel.id) not in the channel page, asking once (paced)")
            needRetry = true
        }
    }

    static let unknownState = "Couldn't read your YouTube subscription for this channel."
    /// gapC v2: the paced ask is wanted; a task keyed on it runs it, and runs it again if
    /// the page was covered (a pushed page) before it finished.
    @State private var needRetry = false

    private func subscribedRetry() async {
        guard needRetry else { return }
        guard await Pace.waitForTurn("subscribed state") else {
            if !Task.isCancelled { status = Self.unknownState; checked = true; needRetry = false }   // held past the limit
            return
        }
        guard let token = try? await account.accessToken() else {
            AutoTest.log("account: subscribed state of \(channel.id) unknown (no access token)")
            status = Self.unknownState
            checked = true
            needRetry = false
            return
        }
        let state = await AccountActions.isSubscribed(channel.id, token: token)
        guard !Task.isCancelled else { return }
        if state == nil { status = Self.unknownState }
        if !changing, !checked { subscribed = state }
        checked = true
        needRetry = false
    }

    /// gap5: subscribe or unsubscribe on the account; the label changes only once YouTube said yes.
    private func toggleAccount() async {
        guard checked, !changing else { return }
        let now = subscribed ?? false   // unknown: Subscribe (harmless if you already are)
        changing = true
        defer { changing = false }
        do {
            try await AccountActions.subscribe(channel.id, !now, token: try await account.accessToken())
            subscribed = !now
        } catch {
            status = "Couldn't \(now ? "unsubscribe" : "subscribe"): \(error.localizedDescription)"
        }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if !failed { status = "Loading…" }
        do {
            videos = try await ChannelFeed.latest(channel)
            failed = false
            offlineRetried = false
            status = videos.isEmpty ? "No recent uploads found." : nil
        } catch {
            guard !Task.isCancelled else { return }
            status = "Couldn't load this channel. Check the Apple TV's internet connection. (\(error.localizedDescription))"
            failed = true
            if Reconnect.isOffline(error), !offlineRetried {   // gapN v2: once, 5 s later, paced
                offlineRetried = true
                retryTask?.cancel()
                retryTask = Reconnect.paced("channel retry after offline", after: 5) { if shown { await load() } }   // gapX
            }
        }
    }
}
