import AVFoundation
import Foundation

/// YouTube's own adaptive HLS stream from the visionOS answer (no ad hold, no
/// cut-off after a minute: P3, 11 Dec), with its master playlist rewritten:
/// only H.264 (avc1) pictures up to the quality setting, 30 fps preferred over
/// 60 at the same height (A8), and our caption tracks added. Only the master
/// goes through this loader; the quality playlists and video stay YouTube's,
/// at absolute links.
final class VisionHLS: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "cleartubehls"

    let asset: AVURLAsset
    /// For the log: qualities kept and dropped, captions added.
    let summary: String
    /// The quality playlist listed first (where playback starts), for -adaudit.
    let firstVariant: URL?
    private let master: Data
    private let subtitles: [String: Data]
    private let queue = DispatchQueue(label: "cleartube.visionhls")

    private init(master: Data, subtitles: [String: Data], summary: String, firstVariant: URL?) {
        self.firstVariant = firstVariant
        self.master = master
        self.subtitles = subtitles
        self.summary = summary
        asset = AVURLAsset(url: URL(string: "\(Self.scheme)://local/master.m3u8")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    /// Fetches and rewrites the master. Throws if it can't be read or nothing
    /// H.264 is left (then play the plain URL or use the usual path).
    /// `length`: the video's length in seconds, needed for the caption playlists
    /// (the master doesn't carry it); without it no captions are added.
    /// `startHeight`: the quality listed first, which Apple's player starts on
    /// (it then moves up or down). Prepared players start on the top quality
    /// (P4: a prepared start stayed at 720p for 40 s); a press starts lower.
    static func make(_ url: URL, maxHeight: Int, captions: [HLSPresentation.Subtitle], length: Double?,
                     startHeight: Int = 720) async throws -> VisionHLS {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else { throw URLError(.badServerResponse) }
        let r = rewrite(text, base: url, maxHeight: maxHeight, captions: length == nil ? [] : captions, length: length ?? 0,
                        startHeight: startHeight)
        guard r.kept > 0 else { throw URLError(.cannotParseResponse) }
        let lines = r.master.components(separatedBy: "\n")
        let first = lines.firstIndex { $0.hasPrefix("#EXT-X-STREAM-INF:") }
            .flatMap { $0 + 1 < lines.count ? URL(string: lines[$0 + 1]) : nil }
        return VisionHLS(master: Data(r.master.utf8), subtitles: r.subtitles,
                         summary: "kept \(r.kept) H.264 qualities (\(r.heights)), dropped \(r.dropped), captions \(r.subtitles.count)",
                         firstVariant: first)
    }

    /// -adaudit: reads one quality playlist (one request) and reports its total
    /// length against the listed length, every tag name with counts, and any tag
    /// that can mark an ad stitched into the stream (SSAI).
    static func audit(_ url: URL, listed: Double?) async -> String {
        guard let r = try? await URLSession.shared.data(from: url), (r.1 as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: r.0, encoding: .utf8) else {
            return "adaudit: could not read the quality playlist"
        }
        let watch: Set<String> = ["EXT-X-DATERANGE", "EXT-X-CUE-OUT", "EXT-X-CUE-OUT-CONT", "EXT-X-CUE-IN", "EXT-X-CUE",
                                  "EXT-X-DISCONTINUITY", "EXT-OATCLS-SCTE35", "EXT-X-SCTE35", "EXT-X-ASSET", "EXT-X-PLACEMENT-OPPORTUNITY"]
        var total = 0.0
        var segments = 0
        var tags: [String: Int] = [:]
        var flagged: [String: Int] = [:]
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("#") else { continue }
            let name = String(line.dropFirst().prefix { $0 != ":" })
            tags[name, default: 0] += 1
            if name == "EXTINF", let d = Double(line.dropFirst(8).prefix { $0 != "," }) { total += d; segments += 1 }
            let upper = line.uppercased()
            let parts = name.uppercased().split(separator: "-")
            if watch.contains(name) || upper.contains("SCTE35") || upper.contains("INTERSTITIAL")
                || parts.contains("AD") || parts.contains("ADS") {
                flagged[name, default: 0] += 1
            }
        }
        let diff = listed.map { total - $0 }
        let finding = !flagged.isEmpty || (diff.map { abs($0) > 2 } ?? false)
        let tagList = tags.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        let adList = flagged.isEmpty ? "none" : flagged.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        return "adaudit: \(segments) segments, total \(String(format: "%.1f", total)) s vs listed \(listed.map { String(format: "%.0f", $0) } ?? "unknown") s"
            + "\(diff.map { " (diff \(String(format: "%.1f", $0)) s)" } ?? ""), ad tags: \(adList); all tags: \(tagList)"
            + (finding ? " -- AD FINDING" : "")
    }

    /// The value of one attribute in an EXT-X tag line, quotes removed.
    static func attribute(_ name: String, in line: String) -> String? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        var rest = Substring(line[line.index(after: colon)...])
        while !rest.isEmpty {
            guard let eq = rest.firstIndex(of: "=") else { return nil }
            let key = rest[..<eq].trimmingCharacters(in: .whitespaces)
            rest = rest[rest.index(after: eq)...]
            let value: Substring
            if rest.first == "\"" {
                rest = rest.dropFirst()
                let end = rest.firstIndex(of: "\"") ?? rest.endIndex
                value = rest[..<end]
                rest = end < rest.endIndex ? rest[rest.index(after: end)...] : rest[end...]
                if rest.first == "," { rest = rest.dropFirst() }
            } else {
                let end = rest.firstIndex(of: ",") ?? rest.endIndex
                value = rest[..<end]
                rest = end < rest.endIndex ? rest[rest.index(after: end)...] : rest[end...]
            }
            if key == name { return String(value) }
        }
        return nil
    }

    static func rewrite(_ text: String, base: URL, maxHeight: Int, captions: [HLSPresentation.Subtitle], length: Double,
                        startHeight: Int = 720)
        -> (master: String, subtitles: [String: Data], kept: Int, dropped: Int, heights: String) {
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func absolute(_ s: String) -> String { URL(string: s, relativeTo: base)?.absoluteString ?? s }
        // The quality is the short side ("1080p"), so upright Shorts (1080x1920) count as 1080.
        func height(_ inf: String) -> Int {
            let sides = (attribute("RESOLUTION", in: inf) ?? "").split(separator: "x").compactMap { Int($0) }
            return sides.min() ?? 0
        }
        func fps(_ inf: String) -> Double { Double(attribute("FRAME-RATE", in: inf) ?? "") ?? 30 }
        // Pass 1: the H.264 pictures that fit, as (tag line, link).
        var pictures: [(inf: String, uri: String)] = []
        var dropped = 0
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let uri = i + 1 < lines.count ? lines[i + 1] : ""
                let codecs = attribute("CODECS", in: line) ?? ""
                if codecs.contains("avc1"), height(line) <= maxHeight, !uri.isEmpty, !uri.hasPrefix("#") {
                    pictures.append((line, absolute(uri)))
                } else { dropped += 1 }
                i += 2
                continue
            }
            i += 1
        }
        // 30 fps beats 60 fps at the same height, when both are there.
        let low = Set(pictures.filter { fps($0.inf) <= 31 }.map { height($0.inf) })
        let before = pictures.count
        pictures.removeAll { fps($0.inf) > 31 && low.contains(height($0.inf)) }
        dropped += before - pictures.count

        // Caption playlists, as in captions1: one segment, the whole WebVTT file.
        var subtitles: [String: Data] = [:]
        var media: [String] = []
        let target = Int(length.rounded(.up)) + 1
        for (n, sub) in captions.prefix(12).enumerated() {
            let name = sub.name.replacingOccurrences(of: "\"", with: "'")
            media.append("#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"\(name)\",LANGUAGE=\"\(sub.language)\",DEFAULT=NO,AUTOSELECT=NO,URI=\"\(scheme)://local/subs\(n).m3u8\"")
            subtitles["subs\(n).m3u8"] = Data("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:\(String(format: "%.3f", length)),\n\(sub.url.absoluteString)\n#EXT-X-ENDLIST\n".utf8)
        }

        // Pass 2: write the master. Header and other tags kept (links made absolute),
        // I-frame lists left out, pictures re-added from pass 1.
        var out: [String] = []
        // fix74 (defence in depth): ad markers belong in the quality playlists, which
        // -adaudit reads, but if one ever appears in the master it doesn't reach AVPlayer.
        func isAdTag(_ line: String) -> Bool {
            let u = line.uppercased()
            return u.hasPrefix("#EXT-X-DATERANGE") || u.hasPrefix("#EXT-X-CUE") || u.contains("SCTE35")
                || u.contains("INTERSTITIAL") || u.contains("X-ASSET-URI") || u.contains("X-ASSET-LIST")
        }
        var adTags = 0
        i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("#EXT-X-STREAM-INF:") { i += 2; continue }
            if line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") || line.isEmpty { i += 1; continue }
            if line.hasPrefix("#"), isAdTag(line) { adTags += 1; i += 1; continue }
            if line.hasPrefix("#EXT-X-MEDIA:"), let uri = attribute("URI", in: line) {
                out.append(line.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(absolute(uri))\""))
            } else if !line.hasPrefix("#") {
                out.append(absolute(line))
            } else {
                out.append(line)
            }
            i += 1
        }
        if adTags > 0 { AutoTest.log("youtube: visionhls: dropped \(adTags) ad tag\(adTags == 1 ? "" : "s") from the master") }
        out += media
        // The first listed quality is where playback starts: the highest one at or
        // below startHeight (else the lowest), then the rest in their own order.
        if let first = pictures.indices.filter({ height(pictures[$0].inf) <= startHeight })
            .max(by: { height(pictures[$0].inf) < height(pictures[$1].inf) }) ?? pictures.indices.first {
            pictures.insert(pictures.remove(at: first), at: 0)
            AutoTest.log("youtube: visionhls: starting quality \(height(pictures[0].inf))p")
        }
        for p in pictures {
            out.append(media.isEmpty || p.inf.contains("SUBTITLES=") ? p.inf : p.inf + ",SUBTITLES=\"subs\"")
            out.append(p.uri)
        }
        let heights = pictures.map { "\(height($0.inf))p\(fps($0.inf) > 31 ? "60" : "")" }.joined(separator: " ")
        return (out.joined(separator: "\n") + "\n", subtitles, pictures.count, dropped, heights)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = request.request.url, url.scheme == Self.scheme else { return false }
        let name = url.lastPathComponent
        guard let data = name == "master.m3u8" ? master : subtitles[name] else { return false }
        request.dataRequest?.respond(with: data)
        request.finishLoading()
        return true
    }
}
