import Foundation
import SwiftUI

/// L8 v2: one entry of YouTube's TV sidebar ("guide") for your account.
struct GuideEntry: Hashable, Codable {
    let title: String
    let browseID: String
    var params: String? = nil
    var iconType: String? = nil
    var thumbnail: URL? = nil

    /// SF Symbols in the outline style of YouTube's sidebar, by YouTube's icon type.
    static func symbol(for iconType: String?) -> String {
        let t = (iconType ?? "").uppercased()
        if t.contains("NEWS") { return "newspaper" }
        if t.contains("LIVE") { return "dot.radiowaves.left.and.right" }
        if t.contains("PODCAST") { return "mic" }
        if t.contains("MUSIC") { return "music.note" }
        if t.contains("GAMING") { return "gamecontroller" }
        if t.contains("SPORT") || t.contains("TROPHY") { return "trophy" }
        if t.contains("MOVIE") || t.contains("FILM") { return "film" }
        if t.contains("LEARN") || t.contains("COURSE") { return "lightbulb" }
        if t.contains("FASHION") || t.contains("BEAUTY") { return "sparkles" }
        return "square.grid.2x2"
    }
}

/// L8 (behind -guiderail until the -probeguide run confirms the reply's shape): the rail
/// built from YouTube's own sidebar for your account, in YouTube's order, with Twitch
/// added before Settings. Falls back to the fixed L1 order when there's no usable copy.
///
/// Nothing on the start path: the rail reads a copy saved on disk (one small file). A fresh
/// copy is fetched at most once a day, 60 s after launch, through Pace like every automatic
/// request, and is used from the next launch (the rail doesn't change under you).
enum Guide {
    static let flag = CommandLine.arguments.contains("-guiderail")
    private static let key = "guide.entries.v1"
    private static let dateKey = "guide.fetched.v1"

    struct Stored: Codable { var items: [StoredItem] }
    /// kind: search, home, subscriptions, library, settings, channel, topic
    struct StoredItem: Codable { var kind: String; var entry: GuideEntry? }

    /// L8 v2: what each guide slot shows. Filled once, by railItems, before the rail is drawn.
    struct Slot { let entry: GuideEntry; let isChannel: Bool }
    nonisolated(unsafe) private(set) static var slots: [RailItem: Slot] = [:]
    private static let slotCases: [RailItem] = [.guide1, .guide2, .guide3, .guide4, .guide5, .guide6, .guide7, .guide8]

    @MainActor static func railItems(fallback: [RailItem]) -> [RailItem] {
        guard flag,
              let data = UserDefaults.standard.data(forKey: key),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return fallback }
        var out: [RailItem] = []
        var filled: [RailItem: Slot] = [:]
        var free = slotCases[...]
        for s in stored.items {
            switch s.kind {
            case "search": out.append(.search)
            case "home": out.append(.home)
            case "subscriptions": out.append(.subscriptions)
            case "library": out.append(.library)
            case "channel", "topic":
                if let e = s.entry, let slot = free.popFirst() {
                    filled[slot] = Slot(entry: e, isChannel: s.kind == "channel")
                    out.append(slot)
                }
            default: break   // settings goes at the end, below
            }
        }
        // The pages ClearTube can't do without: if the saved reply lacks any, use the fixed order.
        let missing = [RailItem.search, .home, .subscriptions, .library].filter { !out.contains($0) }
        guard missing.isEmpty else {
            AutoTest.log("guide rail: saved copy has no \(missing.map(\.id)), using the fixed order")
            return fallback
        }
        slots = filled
        out.append(.twitch)
        out.append(.settings)
        var seen = Set<RailItem>()
        return out.filter { seen.insert($0).inserted }
    }

    /// Fetch a fresh copy if the saved one is older than a day. Call once, from a task after launch.
    @MainActor static func refreshIfStale() async {
        guard flag, let account = Account.shared, account.isSignedIn else { return }
        if let last = UserDefaults.standard.object(forKey: dateKey) as? Date, Date().timeIntervalSince(last) < 86_400 { return }
        try? await Task.sleep(nanoseconds: 60_000_000_000)   // well clear of launch and the first press
        guard !Task.isCancelled, await Pace.waitForTurn("guide refresh") else { return }
        guard let token = try? await account.accessToken(),
              let reply = try? await TVAuth.post("https://www.youtube.com/youtubei/v1/guide?prettyPrint=false", TVFeed.body([:]), token: token),
              reply.0 == 200 else { AutoTest.log("guide rail: refresh failed, keeping the saved copy"); return }
        let items = parse(reply.1)
        AutoTest.log("guide rail: \(items.map { $0.kind + ($0.entry.map { ":" + $0.title } ?? "") })")
        guard items.contains(where: { $0.kind == "home" }),
              let data = try? JSONEncoder().encode(Stored(items: items)) else {
            AutoTest.log("guide rail: reply not usable (no Home), keeping the saved copy"); return
        }
        UserDefaults.standard.set(data, forKey: key)
        UserDefaults.standard.set(Date(), forKey: dateKey)
    }

    /// Walks the reply in array order for titled entries with a browse target. The exact
    /// renderer names are not assumed (the probe will show them); entries are told apart
    /// by their browse id, and channels from topics by a picture vs an icon.
    static func parse(_ json: Any) -> [StoredItem] {
        var out: [StoredItem] = []
        var seen = Set<String>()
        func text(_ v: Any?) -> String? {
            guard let d = v as? [String: Any] else { return v as? String }
            if let s = d["simpleText"] as? String { return s }
            if let runs = d["runs"] as? [[String: Any]] { return runs.compactMap { $0["text"] as? String }.joined() }
            return nil
        }
        func endpoint(_ d: [String: Any]) -> [String: Any]? {
            d["navigationEndpoint"] as? [String: Any] ?? d["endpoint"] as? [String: Any] ?? d["command"] as? [String: Any]
        }
        func thumb(_ d: [String: Any]) -> URL? {
            let thumbs = (d["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
            guard var s = thumbs?.last?["url"] as? String else { return nil }
            if s.hasPrefix("//") { s = "https:" + s }
            return URL(string: s)
        }
        func walk(_ node: Any) {
            if let a = node as? [Any] { a.forEach(walk); return }
            guard let d = node as? [String: Any] else { return }
            for (k, v) in d {
                if let r = v as? [String: Any], k.hasSuffix("Renderer") || k.hasSuffix("ViewModel"),
                   let title = text(r["formattedTitle"] ?? r["title"] ?? r["label"]), let ep = endpoint(r) {
                    let icon = (r["icon"] as? [String: Any])?["iconType"] as? String
                    let browse = ep["browseEndpoint"] as? [String: Any]
                    let id = browse?["browseId"] as? String
                    var kind: String?
                    var entry: GuideEntry?
                    if ep["searchEndpoint"] != nil || (icon ?? "").uppercased().contains("SEARCH") { kind = "search" }
                    else if (icon ?? "").uppercased().contains("SETTINGS") || ep["applicationSettingsEndpoint"] != nil { kind = "settings" }
                    else if let id {
                        switch id {
                        case "default", "FEwhat_to_watch", "FEtopics": kind = "home"
                        case "FEsubscriptions": kind = "subscriptions"
                        case "FElibrary", "FEmy_youtube", "FEyou": kind = "library"
                        default:
                            entry = GuideEntry(title: title, browseID: id, params: browse?["params"] as? String,
                                               iconType: icon, thumbnail: thumb(r))
                            kind = entry?.thumbnail != nil && icon == nil ? "channel" : "topic"
                        }
                    }
                    if let kind, seen.insert(kind + (entry?.browseID ?? "")).inserted {
                        out.append(StoredItem(kind: kind, entry: entry))
                    }
                    continue
                }
                walk(v)
            }
        }
        walk(json)
        return out
    }
}

/// L8 v2: the page for a guide slot: a channel shortcut opens the channel page (gapC), a topic
/// opens its browse page. Built only when the slot is opened, like every rail page.
struct GuidePage: View {
    let item: RailItem
    var body: some View {
        if let s = Guide.slots[item] {
            NavigationStack {
                if s.isChannel {
                    ChannelScreen(channel: Channel(id: s.entry.browseID, name: s.entry.title, avatar: s.entry.thumbnail))
                } else {
                    FeedScreen(browseID: s.entry.browseID, params: s.entry.params, title: s.entry.title)
                }
            }
        } else {
            SettingsScreen()   // not reachable: a slot is only listed once filled
        }
    }
}
