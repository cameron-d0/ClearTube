import Foundation
import SwiftUI

/// A video's top comments, read signed out from YouTube's public web data.
/// Two requests, made only when you open the player's Comments tab.
enum Comments {
    struct Comment: Identifiable, Hashable {
        let id: String
        let author: String
        let text: String
        let published: String
        let likes: String
    }

    static let clientVersion = "2.20260708.00.00"

    static func top(_ videoID: String) async throws -> [Comment] {
        let first = try await watchPage(videoID)   // gapI: shared with the Description tab
        guard let token = commentsToken(first) else {
            AutoTest.log("comments: \(videoID) has no comments section (off, or none)")
            return []
        }
        let page = try await post(["continuation": token])
        let list = parse(page)
        AutoTest.log("comments: \(videoID) -> \(list.count)")
        return list
    }

    /// gapI: the video's watch data (WEB /next, signed out), one request per video shared by
    /// the Description and Comments tabs: a second ask while the first is out waits for it,
    /// and the last few replies are kept. Opening the player's panel is the press (Pace.note).
    @MainActor private static var pages: [String: Task<[String: Any], Error>] = [:]
    @MainActor private static var order: [String] = []

    @MainActor static func watchPage(_ videoID: String) async throws -> [String: Any] {
        if let t = pages[videoID] {
            do { return try await t.value } catch { pages[videoID] = nil; throw error }   // a failed ask isn't kept
        }
        Pace.note()
        let t = Task { try await post(["videoId": videoID]) }
        pages[videoID] = t
        order.append(videoID)
        if order.count > 4 { pages[order.removeFirst()] = nil }
        do { return try await t.value } catch { pages[videoID] = nil; throw error }
    }

    /// gapI: what the Description tab shows (checked 14 Dec 2026: videoPrimaryInfoRenderer
    /// viewCount / dateText, videoSecondaryInfoRenderer attributedDescription.content).
    struct About { let views: String; let date: String; let text: String }

    static func about(_ json: [String: Any]) -> About? {
        let primary = findAll(json, key: "videoPrimaryInfoRenderer").first as? [String: Any]
        let secondary = findAll(json, key: "videoSecondaryInfoRenderer").first as? [String: Any]
        let views = runs((primary?["viewCount"] as? [String: Any])?["videoViewCountRenderer"].flatMap { ($0 as? [String: Any])?["viewCount"] })
        let date = runs(primary?["dateText"])
        var text = (secondary?["attributedDescription"] as? [String: Any])?["content"] as? String ?? ""
        if text.isEmpty { text = runs(secondary?["description"]) }   // older shape
        text = text.replacingOccurrences(of: "\u{00a0}", with: " ")
        guard !(views.isEmpty && date.isEmpty && text.isEmpty) else { return nil }
        return About(views: views, date: date, text: text)
    }

    private static func post(_ extra: [String: Any]) async throws -> [String: Any] {
        var body: [String: Any] = ["context": ["client": [
            "clientName": "WEB", "clientVersion": clientVersion,
            "hl": Locale.current.language.languageCode?.identifier ?? "en",
            "gl": Locale.current.region?.identifier ?? "US",
        ]]]
        for (k, v) in extra { body[k] = v }
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/next?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        if CommandLine.arguments.contains("-dumpfeeds"),
           let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? data.write(to: dir.appendingPathComponent("comments-\(extra["videoId"] as? String ?? "page").json"))
        }
        return json
    }

    /// The token that loads the comments, from the comments panel (or section).
    static func commentsToken(_ json: [String: Any]) -> String? {
        if let panels = json["engagementPanels"] as? [Any] {
            for panel in panels {
                let p = (panel as? [String: Any])?["engagementPanelSectionListRenderer"] as? [String: Any]
                let id = p?["panelIdentifier"] as? String ?? ""
                if id.contains("comment"), let t = firstToken(p as Any) { return t }
            }
        }
        // Older layout: an item section named for comments in the page contents.
        return findAll(json["contents"] as Any, key: "itemSectionRenderer").lazy
            .filter { (($0 as? [String: Any])?["sectionIdentifier"] as? String ?? "").contains("comment") }
            .compactMap { firstToken($0) }.first
    }

    private static func firstToken(_ node: Any) -> String? {
        for c in findAll(node, key: "continuationCommand") {
            if let t = (c as? [String: Any])?["token"] as? String { return t }
        }
        return nil
    }

    /// Comments from either layout: the newer entity payloads, else commentRenderer.
    static func parse(_ json: [String: Any]) -> [Comment] {
        var out: [Comment] = []
        for p in findAll(json["frameworkUpdates"] as Any, key: "commentEntityPayload") {
            guard let d = p as? [String: Any], let props = d["properties"] as? [String: Any] else { continue }
            let text = (props["content"] as? [String: Any])?["content"] as? String ?? ""
            guard !text.isEmpty else { continue }
            out.append(Comment(
                id: props["commentId"] as? String ?? UUID().uuidString,
                author: (d["author"] as? [String: Any])?["displayName"] as? String ?? "",
                text: text,
                published: props["publishedTime"] as? String ?? "",
                likes: (d["toolbar"] as? [String: Any])?["likeCountNotliked"] as? String ?? ""))
        }
        if out.isEmpty {
            for r in findAll(json, key: "commentRenderer") {
                guard let d = r as? [String: Any] else { continue }
                let text = runs(d["contentText"])
                guard !text.isEmpty else { continue }
                out.append(Comment(id: d["commentId"] as? String ?? UUID().uuidString,
                                   author: runs(d["authorText"]), text: text,
                                   published: runs(d["publishedTimeText"]), likes: runs(d["voteCount"])))
            }
        }
        return out
    }

    private static func runs(_ node: Any?) -> String {
        guard let d = node as? [String: Any] else { return "" }
        if let s = d["simpleText"] as? String { return s }
        return (d["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
    }

    /// Every value stored under `key`, anywhere below `node`.
    static func findAll(_ node: Any, key: String) -> [Any] {
        var out: [Any] = []
        func walk(_ n: Any) {
            if let d = n as? [String: Any] {
                for (k, v) in d { if k == key { out.append(v) } else { walk(v) } }
            } else if let a = n as? [Any] {
                a.forEach(walk)
            }
        }
        walk(node)
        return out
    }
}

/// gapI: the "Description" tab in the player's swipe-down panel: views, date and the
/// video's description, as in YouTube's TV app. Paragraphs are focusable so the remote
/// scrolls through a long one.
struct DescriptionPanel: View {
    let videoID: String
    @State private var about: Comments.About?
    @State private var status = "Loading…"

    var body: some View {
        Group {
            if let about {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        let meta = [about.views, about.date].filter { !$0.isEmpty }.joined(separator: " · ")
                        if !meta.isEmpty { Text(meta).font(.system(size: 24, weight: .semibold)).foregroundStyle(.secondary) }
                        ForEach(Array(paragraphs(about.text).enumerated()), id: \.offset) { _, p in
                            Button {} label: {
                                Text(p).font(.system(size: 26)).frame(maxWidth: 1500, alignment: .leading).padding(.vertical, 6)
                            }
#if os(tvOS)
                            .buttonStyle(.plain)
#endif
                        }
                    }
                    .padding(.horizontal, 80).padding(.vertical, 30)
                }
            } else {
                Text(status).font(.system(size: 28)).foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: videoID) {
            about = nil
            status = "Loading…"
            do {
                about = Comments.about(try await Comments.watchPage(videoID))
                if about == nil { status = "No description for this video." }
            } catch {
                status = "Couldn't load the description."
                AutoTest.log("description: failed \(error.localizedDescription)")
            }
        }
    }

    private func paragraphs(_ text: String) -> [String] {
        let parts = text.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return parts.isEmpty ? ["No description for this video."] : parts
    }
}

/// The "Comments" tab in the player's swipe-down panel.
struct CommentsPanel: View {
    let videoID: String
    @State private var comments: [Comments.Comment] = []
    @State private var status = "Loading comments…"

    var body: some View {
        Group {
            if comments.isEmpty {
                Text(status).font(.system(size: 28)).foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 40) {
                        ForEach(comments.prefix(40)) { CommentCard(comment: $0) }
                    }
                    .padding(.horizontal, 80).padding(.vertical, 30)
                }
                .scrollClipDisabled()
            }
        }
        .task(id: videoID) {
            comments = []   // gapI: a new video in the same player starts clean
            status = "Loading comments…"
            do {
                comments = try await Comments.top(videoID)
                if comments.isEmpty { status = "No comments on this video." }
            } catch {
                status = "Couldn't load comments."
                AutoTest.log("comments: failed \(error.localizedDescription)")
            }
        }
    }
}

private struct CommentCard: View {
    let comment: Comments.Comment
    var body: some View {
        Button {} label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Text(comment.author).font(.system(size: 24, weight: .semibold)).lineLimit(1)
                    if !comment.published.isEmpty {
                        Text(comment.published).font(.system(size: 22)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Text(comment.text).font(.system(size: 24)).lineLimit(5, reservesSpace: true)
                if !comment.likes.isEmpty {
                    Label(comment.likes, systemImage: "hand.thumbsup").font(.system(size: 22)).foregroundStyle(.secondary)
                }
            }
            .padding(28)
            .frame(width: 620, alignment: .leading)
        }
#if os(tvOS)
        .buttonStyle(.card)
#else
        .buttonStyle(.plain)
#endif
    }
}
