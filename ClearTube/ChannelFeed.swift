import Foundation

/// Reads a channel's public feed (youtube.com/feeds/videos.xml), the same feed
/// podcast and RSS apps use. No account, no API key, and it has kept its format
/// for over ten years, so the subscriptions feed is the sturdiest part of the app.
/// It lists each channel's latest 15 uploads.
enum ChannelFeed {
    static func latest(_ channel: Channel) async throws -> [VideoItem] {
        let url = URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\(channel.id)")!
        let (data, response) = try await URLSession.shared.data(from: url)
        // gap8: an HTTP error is an error, not "no uploads".
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw FeedError.http(code) }
        let parser = FeedParser(channel: channel)
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        return parser.items
    }

    enum FeedError: LocalizedError {
        case http(Int)
        var errorDescription: String? {
            switch self { case .http(let code): return "YouTube answered HTTP \(code)." }
        }
    }

    /// Latest uploads across all subscriptions, newest first. Fetches a few
    /// channels at a time so a long list doesn't fire dozens of requests at once.
    static func home(for channels: [Channel]) async -> [VideoItem] {
        await homeResult(for: channels).videos
    }

    /// gap8: the same, plus how many channels couldn't be read, so Home can say so.
    static func homeResult(for channels: [Channel]) async -> (videos: [VideoItem], failed: Int) {
        var all: [VideoItem] = []
        var failed = 0
        for batch in stride(from: 0, to: channels.count, by: 6).map({ Array(channels[$0..<min($0 + 6, channels.count)]) }) {
            await withTaskGroup(of: [VideoItem]?.self) { group in
                for c in batch { group.addTask { try? await latest(c) } }
                for await items in group {
                    if let items { all += items } else { failed += 1 }
                }
            }
        }
        if failed > 0 { AutoTest.log("home: \(failed) of \(channels.count) channel feeds failed") }
        return (all.sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }, failed)
    }

    private final class FeedParser: NSObject, XMLParserDelegate {
        let channel: Channel
        var items: [VideoItem] = []
        private var inEntry = false
        private var element = ""
        private var id = "", title = "", published = ""

        private let iso = ISO8601DateFormatter()

        init(channel: Channel) { self.channel = channel }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            element = name
            if name == "entry" { inEntry = true; id = ""; title = ""; published = "" }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inEntry else { return }
            switch element {
            case "yt:videoId": id += string
            case "title": title += string
            case "published": published += string
            default: break
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if name == "entry" {
                inEntry = false
                let vid = id.trimmingCharacters(in: .whitespacesAndNewlines)
                // Shorts appear in the feed too; there is no flag for them, so they stay.
                if !vid.isEmpty {
                    items.append(VideoItem(id: vid, title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                           channel: channel.name, channelID: channel.id,
                                           published: iso.date(from: published.trimmingCharacters(in: .whitespacesAndNewlines))))
                }
            }
            element = ""
        }
    }
}
