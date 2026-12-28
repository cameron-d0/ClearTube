import Foundation

/// gapS: YouTube's own search suggestions, for the list beside the TV keyboard.
/// The reply is JSONP: window.google.ac.h(["query",[["suggestion",0,[512]],…],{…}]).
/// Plain JSON (["query",["suggestion",…]]) is read too, in case the wrapper goes.
/// Shape not checked from here (the host is blocked in the build container): the
/// Mac's -typesearch run logs what comes back.
enum SearchSuggestions {
    /// Off in silent test runs (-mute) unless -suggest is given, so tests keep their spacing.
    static var enabled: Bool { !Pace.testRun || CommandLine.arguments.contains("-suggest") }

    static func fetch(_ query: String) async throws -> [String] {
        var comps = URLComponents(string: "https://suggestqueries-clients6.youtube.com/complete/search")!
        comps.queryItems = [
            .init(name: "client", value: "youtube"), .init(name: "ds", value: "yt"),
            .init(name: "hl", value: Locale.current.language.languageCode?.identifier ?? "en"),
            .init(name: "gl", value: Locale.current.region?.identifier ?? "US"),
            .init(name: "q", value: query),
        ]
        var request = URLRequest(url: comps.url!)
        request.setValue(YouTubeSearch.userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 8
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw YouTubeSearch.Failure.http(status) }
        return parse(String(decoding: data, as: UTF8.self))
    }

    static func parse(_ text: String) -> [String] {
        var body = Substring(text)
        if let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")"), open < close,
           !text.hasPrefix("[") {
            body = text[text.index(after: open)..<close]
        }
        guard let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [Any],
              json.count > 1, let list = json[1] as? [Any] else { return [] }
        var out: [String] = []
        for entry in list {
            let s = (entry as? String) ?? ((entry as? [Any])?.first as? String)
            if let s, !s.isEmpty, !out.contains(s) { out.append(s) }
        }
        return Array(out.prefix(10))
    }
}
