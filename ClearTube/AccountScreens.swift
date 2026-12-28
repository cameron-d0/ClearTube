import SwiftUI

/// A page of your signed-in YouTube: rows of thumbnails, like the official TV app.
struct FeedScreen: View {
    let browseID: String
    var params: String? = nil
    var title: String? = nil
    var header: AnyView? = nil
    /// gapC v2: called with each full load of the page (not row or page continuations),
    /// so a channel page can read its subscribed state without a second request.
    var onPage: ((TVFeed.Page) -> Void)? = nil
    /// gapC2: a public page (a channel) read signed out: no token is sent.
    var signedOut = false
    /// gapC2: a full load failed (not a quiet refresh), so the caller can fall back.
    var onFailed: (() -> Void)? = nil
    /// L7: false inside SubscriptionsSplit, which shows the channels as a left column instead.
    var showChannelStrip = true
    @EnvironmentObject private var account: Account
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.railPage) private var railPage
    @State private var shelves: [TVFeed.Shelf] = []
    @State private var channels: [TVFeed.ChannelTab] = []
    @State private var continuation: String?
    @State private var error: String?
    @State private var loading = false
    /// gap2: the first load has finished (with or without rows). Until then the page
    /// shows the pulsing skeleton; after it, an empty page says so instead of pulsing forever.
    @State private var loaded = false

    var body: some View {
        let _ = AutoTest.mark("FeedScreen body \(browseID)")
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 40) {
                if let header { header }
                if let title { Text(title).font(.system(size: 46, weight: .bold)).foregroundStyle(.white) }
                if showChannelStrip, !channels.isEmpty {   // L7
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 24) {
                            ForEach(channels) { c in
                                NavigationLink { FeedScreen(browseID: c.browseID, params: c.params, title: c.name) }
                                    label: { ChannelBadge(channel: c.asChannel) }
                                    .buttonStyle(.tvCard)
                            }
                        }
                        .padding(.vertical, 20)
                    }
                    .scrollClipDisabled()
                }
                if let error {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Couldn't load this page").font(.headline)
                        Text(error).foregroundStyle(.secondary)
                        Button("Try again") { Task { await load(reset: true) } }
                    }
                } else if shelves.isEmpty {
                    if !loaded { SkeletonRows() }
                    else {   // gap2 r3: stays while retrying, so the focused button isn't removed
                        VStack(alignment: .leading, spacing: 20) {
                            Text("Nothing here yet").font(.headline).foregroundStyle(.white.opacity(0.6))
                            Button(loading ? "Trying…" : "Try again") { Task { await load(reset: true) } }
                        }
                    }
                }
                ForEach(shelves) { shelf in
                    if shelf.title.isEmpty {
                        TileGrid(tiles: shelf.tiles) {
                            if shelf.continuation != nil { whenAllowed("row \(shelf.id) more") { await loadRow(shelf.id) } }
                        }
                    } else {
                        TileShelf(title: shelf.title, tiles: shelf.tiles) {
                            if shelf.continuation != nil { whenAllowed("row \(shelf.id) more") { await loadRow(shelf.id) } }
                        }
                        // L5b: Home's first row is larger, as on YouTube's TV app.
                        .environment(\.cardWidth, browseID == TVFeed.home && shelf.id == shelves.first?.id ? VideoCard.featuredWidth : VideoCard.width)
                    }
                }
                if continuation != nil {
                    Color.clear.frame(height: 1)   // more rows as you scroll down
                        .onAppear { atBottom = true; moreRows() }
                        .onDisappear { atBottom = false }
                }
            }
            .padding(.leading, 64)
            .padding(.trailing, 0)
            .padding(.vertical, 48)
        }
        .scrollClipDisabled()   // a scrolled row slides under the menu instead of being cut
        .focusSection()
        .environment(\.playlistOrder, browseID.hasPrefix("VL") ? shelves.flatMap(\.tiles).compactMap { t -> VideoItem? in
            if case .video(let v) = t { return v } else { return nil }
        } : [])   // gap9: Watch later, Liked, playlists
        .task(id: browseID + (params ?? "")) {
            // -noytfeed: Twitch-only test runs, no YouTube requests at launch.
            guard !CommandLine.arguments.contains("-noytfeed") else { AutoTest.log("feed: skipped (-noytfeed)"); return }
            if shelves.isEmpty { await load(reset: true) }
        }
        // gap3: an old page is fetched again when you come back to it: the app returning
        // from the background, its rail item opened again, or a page above it closed.
        // Pressing the rail item of the page you're on refreshes it after a minute.
        .onChange(of: scenePhase) { _, phase in if phase == .active { refreshIfOld("app active") } }
        .onChange(of: railPage.shown) { _, shown in
            pageShown = shown
            if shown { refreshIfOld("page shown") }
            if shown, atBottom { moreRows() }   // r3: a load given up while the page was hidden goes again
        }
        .onChange(of: railPage.reselected) { _, _ in refreshIfOld("rail pressed again", after: 60, pressed: true) }
        .onAppear { onScreen = true; refreshIfOld("page back") }
        .onDisappear { onScreen = false }
        // gap4: a page load held while the app was away goes as soon as it's back.
        .onReceive(NotificationCenter.default.publisher(for: Pace.resumed)) { _ in if atBottom, pageShown { moreRows() } }
        // gapN: a page that couldn't load tries once more when the network is back (paced,
        // only while the page is on screen; queued once).
        .onReceive(Reconnect.back) { _ in
            guard error != nil || (loaded && shelves.isEmpty) else { return }
            whenAllowed("reconnect reload") { await load(reset: true) }
        }
        // gap4: queued loads end with the page (the row end or sentinel queues again on return).
        .onDisappear {
            for t in waitingTasks.values { t.task.cancel() }
            waitingTasks = [:]
            offlineTask?.cancel(); offlineTask = nil   // gapN v2
        }
    }

    /// gap3: when the rows on screen were fetched; a page older than this is fetched again.
    static let staleAfter: TimeInterval = 15 * 60
    @State private var loadedAt: Date?
    /// gap3: this page is the top of its stack (not covered by a pushed page).
    @State private var onScreen = false
    /// gap3: railPage.shown, kept in state so queued work sees the current value.
    @State private var pageShown = true
    /// gap3: pages of rows loaded since the last full load; past the first, an automatic
    /// refresh would throw away rows you scrolled to, so only a rail press refreshes then.
    @State private var pagesLoaded = 0
    /// r3: the next id for a row this page creates (refresh or later page), always
    /// increasing, so a kept row's id is never handed out again.
    @State private var nextShelfID = 0
    /// r3: a row was scrolled past its first batch; an automatic refresh would replace
    /// it with the first batch again, so only a rail press refreshes then.
    @State private var scrolledDeep = false

    /// gap3: fetch the page again if it's older than `after`, keeping the old rows on
    /// screen until the new ones arrive (no skeleton flash); a failed refresh keeps
    /// the old rows and says nothing.
    private func refreshIfOld(_ why: String, after: TimeInterval = FeedScreen.staleAfter, pressed: Bool = false) {
        guard onScreen, railPage.shown, !shelves.isEmpty, !loading,
              let at = loadedAt, Date().timeIntervalSince(at) >= after else { return }
        guard pressed || (pagesLoaded <= 1 && !scrolledDeep) else {
            AutoTest.log("feed: \(browseID) is old but scrolled past the first page or along a row, not refreshed (\(why))")
            return
        }
        guard !CommandLine.arguments.contains("-noytfeed") else { return }
        // Not behind a playing video: the rows refresh when you're back on the page.
        if let p = Playback.shared, p.current != nil || p.shorts != nil || p.twitch != nil { return }
        guard Pace.allowAutomatic("feed refresh \(browseID)") else { return }
        AutoTest.log("feed: refresh \(browseID) (\(why), \(Int(Date().timeIntervalSince(at))) s old)")
        Task { await load(reset: true, quiet: true) }
    }

    /// gap3: a refreshed page keeps each row in the same place (same row id, so the list
    /// doesn't jump and the row isn't rebuilt), with the new tiles: a titled row by its
    /// title, an untitled one (a grid) by its position among the untitled rows (r3).
    /// A row that's new gets a fresh id.
    private func merged(_ fresh: [TVFeed.Shelf]) -> [TVFeed.Shelf] {
        var used = Set<Int>()
        let oldUntitled = shelves.filter { $0.title.isEmpty }
        var untitledIndex = 0
        return fresh.map { s in
            var match: TVFeed.Shelf?
            if s.title.isEmpty {
                if untitledIndex < oldUntitled.count, !used.contains(oldUntitled[untitledIndex].id) { match = oldUntitled[untitledIndex] }
                untitledIndex += 1
            } else {
                match = shelves.first { $0.title == s.title && !used.contains($0.id) }
            }
            let id = match?.id ?? newShelfID()
            used.insert(id)
            return TVFeed.Shelf(id: id, title: s.title, tiles: s.tiles, continuation: s.continuation)
        }
    }

    /// r3: hands out row ids that never repeat on this page.
    private func newShelfID() -> Int {
        defer { nextShelfID += 1 }
        return nextShelfID
    }

    /// gap4: the bottom sentinel is on screen (a short page, or scrolled to the end).
    @State private var atBottom = false
    /// gapN v2: the one delayed retry after a "not online yet" failure, cancelled with the page.
    @State private var offlineTask: Task<Void, Never>?
    @State private var offlineRetried = false
    /// gap4: automatic loads waiting for Pace, by name, so each is queued once;
    /// cancelled when the page goes, so a hidden page never spends a Pace slot.
    /// r3: each entry carries a token, so a finished task only clears its own entry.
    @State private var waitingTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]

    /// gap4: the next page of rows; repeats while the end of the page is still on screen,
    /// so a short page fills itself instead of stopping after one page.
    private func moreRows() {
        guard continuation != nil else { return }
        whenAllowed("more rows") {
            guard atBottom else { return }   // scrolled away while it waited
            await load(reset: false)
            // Let SwiftUI lay out the new rows first: the sentinel only goes off screen
            // (atBottom false) once they're placed, so checking at once always asked again.
            try? await Task.sleep(nanoseconds: 300_000_000)
            if atBottom, error == nil, continuation != nil, !Task.isCancelled {
                // r3: this task still holds the "more rows" slot until it returns, which
                // blocked the follow-up; free the slot (the token keeps our defer off the new one).
                waitingTasks["more rows"] = nil
                moreRows()
            }
        }
    }

    /// gap4: run an automatic load when Pace allows it. A held load used to be dropped
    /// until its tile or sentinel left the screen and came back, which a short page or a
    /// still-visible row end never does, so scrolling stopped for good. Now it waits out
    /// Pace's gap (3 s; 180 s in -mute test runs, so test spacing holds) and goes then.
    private func whenAllowed(_ what: String, _ work: @escaping @MainActor () async -> Void) {
        guard waitingTasks[what] == nil else { return }
        let token = UUID()
        let task = Task { @MainActor in
            defer { if waitingTasks[what]?.token == token { waitingTasks[what] = nil } }
            for _ in 0..<100 {
                guard !Task.isCancelled else { return }
                // gap3: a page hidden behind the rail or a pushed page doesn't spend a slot.
                if onScreen, pageShown, Pace.allowAutomatic(what) {
                    await work()
                    return
                }
                // Away (inactive or after a pause): check again slowly; Pace.resumed retries the page end sooner.
                let away = !Pace.appActive || Date() < Pace.holdUntil
                let wait = away ? 5 : max(Pace.waitLeft() + 0.2, 0.5)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
        waitingTasks[what] = (token, task)
    }

    /// Reaching the end of a row fetches its next batch, like the official app.
    @State private var rowsLoading = Set<Int>()
    private func loadRow(_ id: Int) async {
        guard let i = shelves.firstIndex(where: { $0.id == id }), let c = shelves[i].continuation,
              !rowsLoading.contains(id) else { return }
        rowsLoading.insert(id)
        defer { rowsLoading.remove(id) }
        let page: TVFeed.Page
        do {
            page = try await TVFeed.more(c, token: signedOut ? nil : try await account.accessToken())
        } catch {
            AutoTest.log("feed: row \(id) more failed: \(error.localizedDescription)")   // gap8
            return
        }
        guard let j = shelves.firstIndex(where: { $0.id == id }) else { return }
        let have = Set(shelves[j].tiles.map(\.id))
        shelves[j].tiles += page.shelves.flatMap(\.tiles).filter { !have.contains($0.id) }
        shelves[j].continuation = page.continuation ?? page.shelves.first?.continuation
        scrolledDeep = true   // r3
    }

    private func load(reset: Bool, quiet: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer {
            loading = false
            if reset, !Task.isCancelled { loaded = true }   // gap2: a cancelled load (page left) keeps the skeleton
        }
        do {
            let token: String? = signedOut ? nil : try await account.accessToken()   // gapC2
            if reset {
                Pace.note()
                let page = try await TVFeed.browse(browseID, params: params, token: token)
                onPage?(page)   // gapC v2
                if quiet {
                    shelves = merged(page.shelves)
                } else {
                    shelves = page.shelves
                    nextShelfID = max(nextShelfID, (page.shelves.map(\.id).max() ?? -1) + 1)
                }
                pagesLoaded = 1
                scrolledDeep = false
                continuation = page.continuation
                channels = params == nil ? page.channels : []
                loadedAt = Date()   // gap3
            } else if let c = continuation {
                let page = try await TVFeed.more(c, token: token)
                // r3: ids from the page's own counter (shelves.count + id could repeat a kept
                // id after a merge), and each row keeps its own continuation so it can grow.
                let next = page.shelves.map { TVFeed.Shelf(id: newShelfID(), title: $0.title, tiles: $0.tiles, continuation: $0.continuation) }
                if let last = shelves.indices.last, shelves[last].title.isEmpty, next.allSatisfy({ $0.title.isEmpty }) {
                    shelves[last].tiles += next.flatMap(\.tiles)   // a long grid keeps growing
                } else {
                    shelves += next
                }
                continuation = page.continuation
                pagesLoaded += 1
            }
            error = nil
            if reset { offlineRetried = false }
        } catch {
            guard !Task.isCancelled else { return }   // gap2: page left mid-load; it reloads when shown again
            if quiet, !shelves.isEmpty { AutoTest.log("feed: refresh \(browseID) failed, old rows kept: \(error.localizedDescription)"); return }   // gap3
            self.error = error.localizedDescription
            if reset { onFailed?() }   // gapC2
            if reset, Reconnect.isOffline(error), !offlineRetried {   // gapN v2: once, 5 s later, paced, on screen only
                offlineRetried = true
                offlineTask?.cancel()
                offlineTask = Reconnect.paced("feed retry after offline \(browseID)", after: 5) {
                    if onScreen, pageShown { await load(reset: true) }
                }
            }
        }
    }
}

/// Library: history, Watch later, Liked, and your playlists.
struct LibraryScreen: View {
    var body: some View {
        NavigationStack {
            FeedScreen(browseID: TVFeed.playlists, title: "Playlists", header: AnyView(
                HStack(spacing: 48) {
                    NavigationLink(value: Dest(id: TVFeed.history, title: "History")) { LibraryButton(icon: "clock.arrow.circlepath", label: "History") }
                    NavigationLink(value: Dest(id: TVFeed.watchLater, title: "Watch later")) { LibraryButton(icon: "clock", label: "Watch later") }
                    NavigationLink(value: Dest(id: TVFeed.liked, title: "Liked videos")) { LibraryButton(icon: "hand.thumbsup", label: "Liked") }
                }
                .buttonStyle(.tvCard)))
            .navigationDestination(for: Dest.self) { FeedScreen(browseID: $0.id, title: $0.title) }
        }
    }

    struct Dest: Hashable { let id: String; let title: String }
}

private struct LibraryButton: View {
    let icon: String
    let label: String
    @Environment(\.isFocused) private var focused
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: icon).font(.system(size: 56, weight: .semibold))
            Text(label).font(.system(size: 28, weight: .semibold))
        }
        .foregroundStyle(focused ? .black : .white)
        .frame(width: 300, height: 190)
        .background(RoundedRectangle(cornerRadius: 18).fill(focused ? Color.white : Color.white.opacity(0.1)))
    }
}

/// A row of mixed tiles (videos, playlists, channels).
struct TileShelf: View {
    let title: String
    let tiles: [TVFeed.Tile]
    var onReachEnd: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !title.isEmpty { RowTitle(text: title) }
            ScrollView(.horizontal) {
                LazyHStack(spacing: VideoCard.gap) {   // L5
                    ForEach(tiles) { tile in
                        TileButton(tile: tile, siblings: tiles)
                            .onAppear { if tile.id == tiles.last?.id { onReachEnd() } }
                    }
                }
                .padding(.vertical, 34)
            }
            .scrollClipDisabled()
        }
    }
}

struct TileGrid: View {
    let tiles: [TVFeed.Tile]
    var onReachEnd: () -> Void = {}
    @Environment(\.gridColumns) private var count   // L9: 3, or 2 beside the Subscriptions column
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(VideoCard.width), spacing: VideoCard.gap, alignment: .leading), count: count), spacing: 60) {
            ForEach(tiles) { tile in
                TileButton(tile: tile, siblings: tiles)
                    .onAppear { if tile.id == tiles.last?.id { onReachEnd() } }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TileButton: View {
    let tile: TVFeed.Tile
    var siblings: [TVFeed.Tile] = []
    @EnvironmentObject private var library: Library
    @Environment(\.playlistOrder) private var playlistOrder   // gap9

    var body: some View {
        switch tile {
        case .video(let v):
            Button {
                if v.isShort == true {
                    // The row's Shorts, in order, so you can move to the next one.
                    let shorts = siblings.compactMap { t -> VideoItem? in
                        if case .video(let s) = t, s.isShort == true { return s } else { return nil }
                    }
                    Playback.shared?.playShorts(shorts, from: v)
                } else {
                    // gap9: a playlist page plays on in its order; anywhere else, suggestions.
                    if playlistOrder.isEmpty { UpNext.clear() } else { UpNext.playInOrder(playlistOrder) }
                    Playback.shared?.play(v)
                }
            } label: { VideoCard(video: v, progress: fraction(v)) }
                .buttonStyle(.tvCard)
                .videoMenu(v)   // gap6
        case .playlist(let id, let title, let thumb, let subtitle):
            NavigationLink {
                FeedScreen(browseID: id.hasPrefix("VL") ? id : "VL" + id, title: title)
            } label: {
                PlaylistCard(title: title, thumbnail: thumb, subtitle: subtitle)
            }
            .buttonStyle(.tvCard)
        case .channel(let c):
            NavigationLink { ChannelScreen(channel: c) } label: { ChannelBadge(channel: c) }
                .buttonStyle(.tvCard)
        }
    }

    private func fraction(_ v: VideoItem) -> Double? {
        guard let p = library.progress[v.id], p.duration > 0 else { return nil }
        return p.seconds / p.duration
    }
}

private struct PlaylistCard: View {
    let title: String
    let thumbnail: URL?
    let subtitle: String
    @Environment(\.isFocused) private var focused

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RemoteImage(urls: thumbnail.map { [$0] } ?? [])
                .frame(width: VideoCard.width, height: VideoCard.height)
                .overlay(alignment: .trailing) {
                    VStack(spacing: 8) {
                        Image(systemName: "list.bullet").font(.system(size: 34, weight: .semibold))
                        Text("Playlist").font(.system(size: 19, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 150)
                    .frame(maxHeight: .infinity)
                    .background(.black.opacity(0.72))
                }
                .focusFrame(focused)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 25, weight: .medium)).foregroundStyle(.white.opacity(focused ? 1 : 0.88))
                    .lineLimit(2, reservesSpace: true)
                Text(subtitle.isEmpty ? "Playlist" : subtitle).font(.system(size: 21)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
            }
            .padding(.top, 22)
        }
        .frame(width: VideoCard.width, alignment: .leading)
    }
}

/// Grey placeholder rows that pulse while a page loads, instead of a spinner.
struct SkeletonRows: View {
    @State private var dim = false
    var body: some View {
        VStack(alignment: .leading, spacing: 56) {
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 24) {
                    RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.08)).frame(width: 280, height: 30)
                    HStack(spacing: VideoCard.gap) {   // L5
                        ForEach(0..<4, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 14) {
                                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.white.opacity(0.07))
                                    .frame(width: VideoCard.width, height: VideoCard.height)
                                RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.07)).frame(width: 330, height: 24)
                                RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.05)).frame(width: 200, height: 20)
                            }
                        }
                    }
                }
            }
        }
        .opacity(dim ? 0.45 : 1)
        .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: dim)
        .onAppear { dim = true }
    }
}

/// gap10: a banner saying YouTube ended the sign-in, with a way back in.
struct SignInNoticeBanner: View {
    @EnvironmentObject private var account: Account
    @State private var signingIn = false

    var body: some View {
        if let notice = account.notice, !account.isSignedIn {
            HStack(alignment: .center, spacing: 36) {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .font(.system(size: 54, weight: .semibold))
                    .foregroundStyle(TVStyle.accent)
                VStack(alignment: .leading, spacing: 10) {
                    Text("You've been signed out of YouTube").font(.system(size: 32, weight: .bold)).foregroundStyle(.white)
                    Text(notice).font(.system(size: 23)).foregroundStyle(.white.opacity(0.7)).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 20)
                Button("Sign in again") { signingIn = true }
                Button("Not now") { account.setNotice(nil) }
            }
            .padding(36)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.white.opacity(0.08)))
            .focusSection()
            .fullScreenCover(isPresented: $signingIn) { SignInScreen() }
        }
    }
}

/// The sign-in screen: a code to approve on your phone.
struct SignInScreen: View {
    @EnvironmentObject private var account: Account
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 40) {
            switch account.status {
            case .signedOut, .starting:
                ProgressView("Getting a sign-in code from YouTube…")
            case .showCode(let code, let url):
                Text("Sign in with your phone").font(.title2)
                Text("1. On your phone, go to \(url.replacingOccurrences(of: "https://", with: ""))\n2. Enter this code and choose your account")
                    .multilineTextAlignment(.center)
                Text(code).font(.system(size: 96, weight: .bold, design: .monospaced))
                Text("ClearTube never sees your password. The code works for about 30 minutes.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Cancel") { account.cancelSignIn(); dismiss() }
            case .signedIn:
                Text("Signed in").font(.title2)
                Button("Done") { dismiss() }
            case .failed(let message):
                Text("Couldn't sign in").font(.title2)
                Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
                HStack(spacing: 40) {
                    Button("Try again") { account.beginSignIn() }
                    Button("Back") { dismiss() }
                }
            }
        }
        .padding(100)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .onAppear {
            switch account.status {
            case .signedIn, .showCode: break
            default: account.beginSignIn()
            }
        }
        .onChange(of: account.status) { _, s in if s == .signedIn { dismiss() } }
    }
}
