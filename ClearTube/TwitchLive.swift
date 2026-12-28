import SwiftUI

/// Which of your followed Twitch channels are live now, for a row on Home.
/// One anonymous Twitch request for all of them. ClearTube has no Twitch
/// sign-in, so "followed" means the channels you follow in ClearTube's Twitch page.
enum TwitchLive {
    struct Channel: Identifiable, Hashable {
        let id: String          // login
        let name: String
        let title: String
        let viewers: Int
        let game: String
        let preview: URL?
    }

    static func live(_ logins: [String]) async -> [Channel] {
        guard !logins.isEmpty else { return [] }
        let list = logins.prefix(50).map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"" }.joined(separator: ",")
        let query = "query{users(logins:[\(list)]){login displayName stream{title viewersCount game{name} previewImageURL(width:640,height:360)}}}"
        var r = URLRequest(url: URL(string: "https://gql.twitch.tv/gql")!)
        r.httpMethod = "POST"
        r.setValue(Twitch.clientID, forHTTPHeaderField: "Client-ID")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query])
        guard let reply = try? await URLSession.shared.data(for: r),
              let json = try? JSONSerialization.jsonObject(with: reply.0) as? [String: Any],
              let users = (json["data"] as? [String: Any])?["users"] as? [Any] else {
            AutoTest.log("twitch live: request failed")
            return []
        }
        let live: [Channel] = users.compactMap { u in
            guard let u = u as? [String: Any], let login = u["login"] as? String,
                  let s = u["stream"] as? [String: Any] else { return nil }
            return Channel(id: login, name: u["displayName"] as? String ?? login, title: s["title"] as? String ?? "",
                           viewers: s["viewersCount"] as? Int ?? 0,
                           game: (s["game"] as? [String: Any])?["name"] as? String ?? "",
                           preview: (s["previewImageURL"] as? String).flatMap(URL.init(string:)))
        }.sorted { $0.viewers > $1.viewers }
        AutoTest.log("twitch live: \(live.count) of \(logins.count) followed channels live")
        return live
    }

    /// The most-watched live channels right now (Twitch's directory), anonymous,
    /// one request. Empty on any failure.
    static func top(_ count: Int = 20) async -> [Channel] {
        let query = "query{streams(first:\(min(max(count, 1), 50))){edges{node{title viewersCount game{name} previewImageURL(width:640,height:360) broadcaster{login displayName}}}}}"
        var r = URLRequest(url: URL(string: "https://gql.twitch.tv/gql")!)
        r.httpMethod = "POST"
        r.setValue(Twitch.clientID, forHTTPHeaderField: "Client-ID")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query])
        guard let reply = try? await URLSession.shared.data(for: r) else {
            AutoTest.log("twitch top: request failed (no answer)")
            return []
        }
        let json = (try? JSONSerialization.jsonObject(with: reply.0)) as? [String: Any]
        guard let edges = ((json?["data"] as? [String: Any])?["streams"] as? [String: Any])?["edges"] as? [Any] else {
            // Twitch's own error text, so a wrong query shape can be fixed from the log.
            let status = (reply.1 as? HTTPURLResponse)?.statusCode ?? 0
            let errors = (json?["errors"] as? [[String: Any]])?.compactMap { $0["message"] as? String }.joined(separator: "; ")
            AutoTest.log("twitch top: request failed (HTTP \(status), \(errors ?? String(decoding: reply.0.prefix(200), as: UTF8.self)))")
            return []
        }
        let list: [Channel] = edges.compactMap { e in
            guard let s = (e as? [String: Any])?["node"] as? [String: Any],
                  let b = s["broadcaster"] as? [String: Any], let login = b["login"] as? String else { return nil }
            return Channel(id: login, name: b["displayName"] as? String ?? login, title: s["title"] as? String ?? "",
                           viewers: s["viewersCount"] as? Int ?? 0,
                           game: (s["game"] as? [String: Any])?["name"] as? String ?? "",
                           preview: (s["previewImageURL"] as? String).flatMap(URL.init(string:)))
        }
        AutoTest.log("twitch top: \(list.count) live channels")
        return list
    }
}

/// Resting on a live tile for 1.5 s opens its session, so its opening ad runs out
/// before you press (channels you don't follow too).
struct WarmOnRest: ViewModifier {
    let login: String
    let reason: String
    /// -twitchdeck: also build the player on the hidden layer (followed channels on Home).
    var deck = false
    @State private var rest: Task<Void, Never>?
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        content.focused($focused).onChange(of: focused) { _, focused in
            rest?.cancel()
            guard focused else { if deck { TwitchWarm.dropDeck(login) }; return }
            AutoTest.trace("twitch rest started on \(login)")
            rest = Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Task.isCancelled {
                    TwitchWarm.warmOnRest(login, reason: reason)
                    if deck { TwitchWarm.prepareDeck(login) }
                }
            }
        }
        .onDisappear { rest?.cancel() }
    }
}

/// "Live on Twitch" row at the top of Home, only when a followed channel is live.
struct TwitchLiveRow: View {
    @EnvironmentObject private var library: Library
    @State private var live: [TwitchLive.Channel] = []

    var body: some View {
        // A VStack with a zero-height spacer, not an empty Group: .task on an
        // empty Group never runs, so the row never loaded (L4, 11 Dec).
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 0)
            if !live.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    RowTitle(text: "Live on Twitch")
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 44) {
                            ForEach(live) { c in
                                Button {
                                    AutoTest.pressed()
                                    AutoTest.log("press: twitch \(c.id)")
                                    Playback.shared?.twitch = TwitchStream(id: c.id)
                                } label: { LiveCard(channel: c) }
                                    .buttonStyle(.tvCard)
                                    .modifier(WarmOnRest(login: c.id, reason: "rested on Home row", deck: true))
                            }
                        }
                        .padding(.vertical, 34)
                    }
                    .scrollClipDisabled()
                }
            }
        }
        .task(id: library.twitchChannels) {
            guard !library.twitchChannels.isEmpty else { live = []; return }
            live = await TwitchLive.live(library.twitchChannels)
            AutoTest.log("twitch row: \(live.isEmpty ? "hidden, nobody live" : "shown on Home with \(live.count) channels")")
            for c in live.prefix(3) { TwitchWarm.warm(c.id) }   // open early, past the opening ad
        }
    }
}

struct LiveCard: View {
    let channel: TwitchLive.Channel
    @Environment(\.isFocused) private var focused
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .topLeading) {
                RemoteImage(urls: channel.preview.map { [$0] } ?? [])
                    .frame(width: VideoCard.width, height: VideoCard.width * 9 / 16)
                    .focusFrame(focused)
                Text("LIVE · \(channel.viewers.formatted(.number.notation(.compactName)))")
                    .font(.system(size: 18, weight: .bold)).padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.red, in: RoundedRectangle(cornerRadius: 6)).padding(12)
            }
            Text(channel.title.isEmpty ? channel.name : channel.title)
                .font(.system(size: 25, weight: .medium)).lineLimit(2, reservesSpace: true)
            Text([channel.name, channel.game].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.system(size: 21)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
        }
        .frame(width: VideoCard.width, alignment: .leading)
    }
}
