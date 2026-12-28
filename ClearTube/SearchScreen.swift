import SwiftUI

/// Search, the TV way: Apple's on-screen keyboard at the top, results below it.
/// Results arrive a moment after you stop typing, or straight away on Search.
struct SearchScreen: View {
    @EnvironmentObject private var playback: Playback
    @State private var query = ""
    @State private var results = YouTubeSearch.Results()
    @State private var status: String?
    @State private var pending: Task<Void, Never>?
    @State private var lastSearched = ""
    /// gapS: the next page, loading or held by Pace. One at a time; cancelled by a new
    /// search or by leaving the page.
    @State private var moreTask: Task<Void, Never>?
    @State private var moreFailed = false
    /// gapS: suggestions beside the keyboard, fetched after a 400 ms typing pause.
    @State private var suggestions: [String] = []
    @State private var suggestTask: Task<Void, Never>?
    /// gapN v2: the one queued retry of a failed search, cancelled when the page goes.
    @State private var retryTask: Task<Void, Never>?
    @State private var offlineRetried = false
    /// gapX: Search is kept alive behind other rail pages (gap13: hidden, not removed, so
    /// onDisappear doesn't run). Automatic requests check this after their Pace wait, so a
    /// hidden Search never sends one; the end of the list loads when it's shown again.
    @Environment(\.railPage) private var railPage
    @State private var shown = true
    @State private var atEnd = false
    @MainActor static var searches = 0
    @MainActor static var typedTest = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 44) {
                    if let status {
                        Text(status).font(.system(size: 28)).foregroundStyle(.white.opacity(0.6))
                    }
                    if !results.channels.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            RowTitle(text: "Channels")
                            ScrollView(.horizontal) {
                                LazyHStack(spacing: 32) {
                                    ForEach(results.channels) { c in
                                        NavigationLink(value: c) { ChannelBadge(channel: c) }
                                            .buttonStyle(.tvCard)
                                    }
                                }
                                .padding(.vertical, 24)
                            }
                            .scrollClipDisabled()
                        }
                    }
                    if !results.shorts.isEmpty {   // gap11
                        VideoShelf(title: "Shorts", videos: results.shorts)
                    }
                    if !results.videos.isEmpty {
                        VStack(alignment: .leading, spacing: 20) {
                            RowTitle(text: "Videos")
                            VideoGrid(videos: results.videos)
                        }
                    }
                    // gapS v2: its own child of the lazy stack, so it appears only when scrolled to;
                    // a new id per page, so it fires again after each page.
                    if !results.videos.isEmpty, results.more != nil {
                        if moreFailed {
                            Button("Load more results") { loadMore(pressed: true) }
                        } else {
                            Text("Loading more…")
                                .font(.system(size: 24)).foregroundStyle(.white.opacity(0.5))
                                .id("more \(results.videos.count)")
                                .onAppear { atEnd = true; loadMore(pressed: false) }
                                .onDisappear { atEnd = false }
                        }
                    }
                }
                .padding(.horizontal, 64)
                .padding(.vertical, 40)
            }
            .scrollClipDisabled()
            .searchable(text: $query, prompt: "Search YouTube, or paste a link")
            .searchSuggestions {
                ForEach(suggestions, id: \.self) { s in
                    Text(s).searchCompletion(s)
                }
            }
            .onSubmit(of: .search) { runSearch(now: true) }
            .onChange(of: query) { _, new in
                // gapS: picking a suggestion searches straight away; typing waits for a pause.
                let picked = suggestions.contains(new)
                runSearch(now: picked)
                if !picked { suggest(new) }
            }
            .task { await typeSearchTest() }
            .onDisappear {
                moreTask?.cancel(); moreTask = nil; suggestTask?.cancel(); suggestTask = nil
                retryTask?.cancel(); retryTask = nil   // gapN v2
            }
            // gapN: a search that failed goes again once when the network is back, paced.
            .onReceive(Reconnect.back) { _ in
                guard status?.hasPrefix("Search didn't work") == true else { return }
                retryTask?.cancel()
                retryTask = Reconnect.paced("search reconnect") { if shown { runSearch(now: true) } }
            }
            .onChange(of: railPage.shown) { _, now in
                shown = now
                if now, atEnd, !moreFailed { loadMore(pressed: false) }   // gapX: a load skipped while hidden
            }
            .navigationDestination(for: Channel.self) { ChannelScreen(channel: $0) }
        }
    }

    /// Test: -typesearch <text> types into the search field one letter every
    /// 300 ms, through the same binding the keyboard uses, once per launch.
    /// Each step logs what the field holds, so a dropped letter shows.
    private func typeSearchTest() async {
        guard !Self.typedTest, let text = AutoTest.value("-typesearch"), !text.isEmpty else { return }
        Self.typedTest = true
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        for ch in text {
            query.append(ch)
            AutoTest.log("typesearch: typed \"\(ch)\", field \"\(query)\"")
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        AutoTest.log("typesearch: done, field \"\(query)\", expected \"\(text)\", \(query == text ? "match" : "MISMATCH")")
    }

    /// gapS: fetches the next page and adds what isn't on screen yet. Scrolling to the
    /// end waits its turn with Pace; pressing "Load more results" goes straight away.
    private func loadMore(pressed: Bool) {
        guard moreTask == nil, let token = results.more else { return }
        let q = lastSearched
        moreFailed = false
        moreTask = Task {
            defer { if !Task.isCancelled { moreTask = nil } }
            if pressed {
                Pace.note()
            } else {
                let turn = await Pace.waitForTurn("search more")
                guard turn else { if !Task.isCancelled { moreFailed = true }; return }   // held too long: offer the button
                guard shown else { AutoTest.log("search: more skipped, page hidden"); return }   // gapX
            }
            guard !Task.isCancelled, q == lastSearched, results.more == token else { return }
            AutoTest.log("search: more results for \"\(q)\" (\(results.videos.count) shown)")
            do {
                let r = try await YouTubeSearch.more(token)
                guard !Task.isCancelled, q == lastSearched else { return }
                let seen = Set(results.videos.map(\.id) + results.shorts.map(\.id))
                results.videos += r.videos.filter { !seen.contains($0.id) }
                results.shorts += r.shorts.filter { !seen.contains($0.id) }
                // A page with nothing new ends the list, so it can't loop on the same page.
                results.more = r.videos.contains { !seen.contains($0.id) } ? r.more : nil
                AutoTest.log("search: more gave \(r.videos.count) videos, \(r.shorts.count) Shorts, \(results.more == nil ? "end" : "more to come")")
            } catch {
                guard !Task.isCancelled else { return }
                moreFailed = true
                AutoTest.log("search: more failed: \(error.localizedDescription)")
            }
        }
    }

    /// gapS: one suggestion request at a time, the older one cancelled; each is a
    /// request the person caused by typing, so it's recorded with Pace.
    private func suggest(_ text: String) {
        suggestTask?.cancel()
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SearchSuggestions.enabled, !q.isEmpty, YouTubeSearch.videoID(fromLink: q) == nil else {
            suggestions = []; suggestTask = nil; return
        }
        suggestTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            Pace.note()
            do {
                let list = try await SearchSuggestions.fetch(q)
                guard !Task.isCancelled else { return }
                suggestions = list
                AutoTest.log("suggest: \"\(q)\" gave \(list.count): \(list.prefix(3).joined(separator: " | "))")
            } catch {
                guard !Task.isCancelled else { return }
                AutoTest.log("suggest: \"\(q)\" failed: \(error.localizedDescription)")
            }
        }
    }

    private func runSearch(now: Bool) {
        pending?.cancel()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { results = .init(); status = nil; lastSearched = ""; return }
        if let id = YouTubeSearch.videoID(fromLink: q) {
            guard now else { return }
            UpNext.clear()   // gap9 r3: a pasted link isn't from a playlist page
            playback.play(VideoItem(id: id, title: "Video \(id)", channel: ""))
            return
        }
        pending = Task {
            // Wait until typing stops (2 s), and for at least 3 letters, so each letter
            // isn't a separate request to YouTube.
            if !now {
                guard q.count >= 3 else { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            guard !Task.isCancelled, q != lastSearched else { return }
            lastSearched = q
            moreTask?.cancel(); moreTask = nil; moreFailed = false   // gapS: the old query's next page
            if results.videos.isEmpty { status = "Searching…" }
            Pace.note()
            Self.searches += 1
            AutoTest.log("search: request \"\(q)\" (\(now ? "submitted" : "after a pause"), \(Self.searches) this session)")
            do {
                let r = try await YouTubeSearch.search(q)
                guard !Task.isCancelled else { return }
                results = r
                offlineRetried = false
                status = r.videos.isEmpty && r.channels.isEmpty && r.shorts.isEmpty ? "Nothing found for \"\(q)\"." : nil
            } catch {
                guard !Task.isCancelled else { return }
                status = "Search didn't work: \(error.localizedDescription)"
                lastSearched = ""
                if Reconnect.isOffline(error), !offlineRetried {   // gapN v2: once, 5 s later, paced
                    offlineRetried = true
                    retryTask?.cancel()
                    retryTask = Reconnect.paced("search retry after offline", after: 5) {
                        if shown, query.trimmingCharacters(in: .whitespacesAndNewlines) == q { runSearch(now: true) }   // gapX: not while hidden
                    }
                }
            }
        }
    }
}
