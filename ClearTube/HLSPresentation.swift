import AVFoundation
import Foundation

/// Presents YouTube's separate picture and sound files to Apple's player as a
/// small HLS stream, so the player fetches only the parts it needs.
///
/// Why: joining the two files with AVMutableComposition worked, but AVFoundation
/// scanned the fragmented MP4s first (37 s before play on a 20-minute video) and
/// got their length wrong (about double). YouTube's files carry a segment index
/// (the `sidx` box) listing every fragment's byte range and duration, so we read
/// that one small box and write HLS playlists that point at byte ranges of the
/// original links. Playlists are handed over through a custom URL scheme; the
/// video bytes themselves still come straight from YouTube.
final class HLSPresentation: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "cleartube"

    struct Track {
        let url: URL
        let bandwidth: Int
        let resolution: (width: Int, height: Int)?
        /// YouTube's format number, to match the same file from another source.
        var itag: Int? = nil
    }

    /// -handover: segments are requested through this loader (custom URIs) and
    /// redirected to a YouTube link, so each segment can come from the visionOS
    /// copy or, once its hold has passed, the TV source's copy of the same file.
    /// Apple accepts only a redirect to an HTTP URL for a media segment.
    static let handover = CommandLine.arguments.contains("-handover")

    /// One media file behind a playlist, for hand-over mode.
    struct Source {
        let url: URL
        let itag: Int?
        let index: Index
    }
    private var sources: [String: Source] = [:]
    private let lock = NSLock()
    /// Other copies by itag: link and when YouTube releases it.
    private var alternates: [Int: (url: URL, from: Date)] = [:]
    private var primaryRefusedAt: Date?
    private var handedOver = Set<String>()
    /// When each segment was last asked for (hand-over mode): a fourth request for
    /// the same segment within 30 s is answered with an error instead of another
    /// redirect, so a stuck player can't keep hitting YouTube through us.
    private var asked: [String: [Date]] = [:]

    enum Failure: LocalizedError {
        case noIndex, nestedIndex, http(Int)
        var errorDescription: String? {
            switch self {
            case .noIndex: return "The video file has no segment index."
            case .nestedIndex: return "The video file uses a nested segment index."
            case .http(let c): return "Reading the segment index got HTTP \(c)."
            }
        }
    }

    let asset: AVURLAsset
    /// Total length from the index, exact to the millisecond.
    let duration: Double
    private let playlists: [String: Data]
    private let queue = DispatchQueue(label: "cleartube.hls")

    private init(playlists: [String: Data], duration: Double, sources: [String: Source] = [:]) {
        self.playlists = playlists
        self.duration = duration
        self.sources = sources
        asset = AVURLAsset(url: URL(string: "\(Self.scheme)://local/master.m3u8")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    static func make(picture: Track, sound: Track) async throws -> HLSPresentation {
        try await make(pictures: [picture], sound: sound)
    }

    /// Several picture qualities, listed in the given order: the player starts with
    /// the first and moves between them. The last one is required; any other whose
    /// index can't be read is left out.
    /// A WebVTT caption track, offered in the player's subtitle menu (off by default).
    struct Subtitle {
        let name: String
        let language: String
        let url: URL
    }

    static func make(pictures: [Track], sound: Track, subtitles: [Subtitle] = []) async throws -> HLSPresentation {
        guard let required = pictures.last else { throw Failure.noIndex }
        async let s = loadIndex(sound.url)
        let indexes = await withTaskGroup(of: (Int, Index?).self) { group -> [Int: Index] in
            for (i, p) in pictures.enumerated() { group.addTask { (i, try? await loadIndex(p.url)) } }
            var found: [Int: Index] = [:]
            for await (i, index) in group { if let index { found[i] = index } }
            return found
        }
        guard let mainIndex = indexes[pictures.count - 1] else { _ = try await loadIndex(required.url); throw Failure.noIndex }
        let si = try await s

        var master = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n"
        master += "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"snd\",NAME=\"Sound\",DEFAULT=YES,AUTOSELECT=YES,URI=\"sound.m3u8\"\n"
        let custom = handover
        var sources: [String: Source] = custom ? ["sound": Source(url: sound.url, itag: sound.itag, index: si)] : [:]
        var playlists: [String: Data] = ["sound.m3u8": Data(mediaPlaylist(url: sound.url, index: si, name: custom ? "sound" : nil).utf8)]
        let length = mainIndex.segments.reduce(0) { $0 + $1.duration }
        for (i, sub) in subtitles.prefix(12).enumerated() {
            let name = sub.name.replacingOccurrences(of: "\"", with: "'")
            master += "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"\(name)\",LANGUAGE=\"\(sub.language)\",DEFAULT=NO,AUTOSELECT=NO,URI=\"subs\(i).m3u8\"\n"
            let target = Int(length.rounded(.up)) + 1
            playlists["subs\(i).m3u8"] = Data("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:\(String(format: "%.3f", length)),\n\(sub.url.absoluteString)\n#EXT-X-ENDLIST\n".utf8)
        }
        let subsAttr = subtitles.isEmpty ? "" : ",SUBTITLES=\"subs\""
        for (i, picture) in pictures.enumerated() {
            guard let pi = indexes[i] else { continue }
            var inf = "#EXT-X-STREAM-INF:BANDWIDTH=\(picture.bandwidth + sound.bandwidth),AUDIO=\"snd\"" + subsAttr
            if let r = picture.resolution { inf += ",RESOLUTION=\(r.width)x\(r.height)" }
            master += inf + "\npicture\(i).m3u8\n"
            playlists["picture\(i).m3u8"] = Data(mediaPlaylist(url: picture.url, index: pi, name: custom ? "picture\(i)" : nil).utf8)
            if custom { sources["picture\(i)"] = Source(url: picture.url, itag: picture.itag, index: pi) }
        }
        playlists["master.m3u8"] = Data(master.utf8)
        return HLSPresentation(playlists: playlists, duration: length, sources: sources)
    }

    // MARK: Resource loader (playlists only; segments go straight to YouTube)

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = request.request.url, url.scheme == Self.scheme else { return false }
        if url.pathComponents.count == 4, url.pathComponents[1] == "seg" {
            return segment(request, track: url.pathComponents[2], part: url.pathComponents[3])
        }
        guard let data = playlists[url.lastPathComponent] else { return false }
        request.dataRequest?.respond(with: data)
        request.finishLoading()
        return true
    }

    // MARK: Hand-over (-handover)

    /// Copies of the same files from another source, with their release times.
    func setAlternates(_ list: [Int: (url: URL, from: Date)]) {
        lock.lock(); alternates = list; lock.unlock()
    }

    /// A segment of the first copy was refused (HTTP 403): from now on every
    /// segment waits for the other copy's release instead.
    func primaryRefused() {
        lock.lock(); if primaryRefusedAt == nil { primaryRefusedAt = Date() }; lock.unlock()
    }

    var hasAlternates: Bool { lock.lock(); defer { lock.unlock() }; return !alternates.isEmpty }

    /// Which itags have another copy; for the log.
    var alternateSummary: String {
        lock.lock(); defer { lock.unlock() }
        return alternates.map { "\($0.key) in \(max(0, Int($0.value.from.timeIntervalSinceNow.rounded(.up)))) s" }.sorted().joined(separator: ", ")
    }

    private func segment(_ request: AVAssetResourceLoadingRequest, track: String, part: String) -> Bool {
        guard let src = sources[track] else { return false }
        let range: (Int, Int)
        if part == "init" {
            range = (0, src.index.initLength - 1)
        } else if let i = Int(part), src.index.segments.indices.contains(i) {
            let s = src.index.segments[i]
            range = (s.offset, s.offset + s.size - 1)
        } else { return false }
        lock.lock()
        let key = track + "/" + part
        let recent = (asked[key] ?? []).filter { Date().timeIntervalSince($0) < 30 } + [Date()]
        asked[key] = recent
        if recent.count > 3 {
            lock.unlock()
            AutoTest.log("youtube: hand-over: \(key) asked \(recent.count) times in 30 s, refusing it")
            request.finishLoading(with: URLError(.resourceUnavailable))
            return true
        }
        let alt = src.itag.flatMap { alternates[$0] }
        let refused = primaryRefusedAt != nil
        var link = src.url
        var delay: TimeInterval = 0
        if let alt {
            let wait = alt.from.timeIntervalSinceNow
            if wait <= 0 { link = alt.url }
            else if refused { link = alt.url; delay = wait + 0.5 }
        }
        let first = link != src.url && handedOver.insert(track).inserted
        lock.unlock()
        if first { AutoTest.log("youtube: hand-over: \(track) now from the TV source's copy (segment \(part)\(delay > 0 ? ", waited \(Int(delay)) s for its release" : ""))") }
        guard var c = URLComponents(url: link, resolvingAgainstBaseURL: false) else { return false }
        c.queryItems = (c.queryItems ?? []).filter { $0.name != "range" } + [URLQueryItem(name: "range", value: "\(range.0)-\(range.1)")]
        guard let target = c.url else { return false }
        let send = {
            request.redirect = URLRequest(url: target)
            request.response = HTTPURLResponse(url: target, statusCode: 302, httpVersion: nil, headerFields: nil)
            request.finishLoading()
        }
        if delay > 0 { queue.asyncAfter(deadline: .now() + delay, execute: send) } else { send() }
        return true
    }

    // MARK: Segment index

    struct Index {
        let initLength: Int
        let segments: [(offset: Int, size: Int, duration: Double)]
    }

    /// `name` set (hand-over mode): segments point back at this loader instead of
    /// at byte ranges of the YouTube link.
    static func mediaPlaylist(url: URL, index: Index, name: String? = nil) -> String {
        let target = Int((index.segments.map(\.duration).max() ?? 5).rounded(.up))
        var s = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-PLAYLIST-TYPE:VOD\n"
        if let name {
            s += "#EXT-X-MAP:URI=\"\(scheme)://local/seg/\(name)/init\"\n"
            for (i, seg) in index.segments.enumerated() {
                s += "#EXTINF:\(String(format: "%.3f", seg.duration)),\n\(scheme)://local/seg/\(name)/\(i)\n"
            }
            return s + "#EXT-X-ENDLIST\n"
        }
        s += "#EXT-X-MAP:URI=\"\(url.absoluteString)\",BYTERANGE=\"\(index.initLength)@0\"\n"
        for seg in index.segments {
            s += "#EXTINF:\(String(format: "%.3f", seg.duration)),\n#EXT-X-BYTERANGE:\(seg.size)@\(seg.offset)\n\(url.absoluteString)\n"
        }
        return s + "#EXT-X-ENDLIST\n"
    }

    /// Reads the start of the file, growing the read until the `sidx` box is complete.
    static func loadIndex(_ url: URL) async throws -> Index {
        var want = 16 * 1024
        while want <= 4 * 1024 * 1024 {
            var req = URLRequest(url: url)
            req.setValue("bytes=0-\(want - 1)", forHTTPHeaderField: "Range")
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 206 || code == 200 else { throw Failure.http(code) }
            if let index = try parseIndex([UInt8](data)) { return index }
            if data.count < want { throw Failure.noIndex }
            want *= 4
        }
        throw Failure.noIndex
    }

    /// Walks top-level MP4 boxes. Init section = everything before `sidx` (ftyp + moov).
    /// Returns nil when more bytes are needed.
    static func parseIndex(_ b: [UInt8]) throws -> Index? {
        func u16(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
        func u32(_ i: Int) -> Int { u16(i) << 16 | u16(i + 2) }
        func u64(_ i: Int) -> Int { u32(i) << 32 | u32(i + 4) }

        var pos = 0
        while pos + 8 <= b.count {
            var size = u32(pos)
            var header = 8
            if size == 1 {
                guard pos + 16 <= b.count else { return nil }
                size = u64(pos + 8); header = 16
            }
            guard size >= header else { throw Failure.noIndex }
            let type = String(bytes: b[(pos + 4)..<(pos + 8)], encoding: .ascii) ?? ""

            if type == "sidx" {
                guard pos + size <= b.count else { return nil }
                var p = pos + header
                let version = b[p]; p += 4          // version + flags
                p += 4                               // reference ID
                let timescale = Double(u32(p)); p += 4
                let firstOffset: Int
                if version == 0 { p += 4; firstOffset = u32(p); p += 4 }
                else { p += 8; firstOffset = u64(p); p += 8 }
                p += 2                               // reserved
                let count = u16(p); p += 2

                var offset = pos + size + firstOffset
                var segments: [(Int, Int, Double)] = []
                for _ in 0..<count {
                    let ref = u32(p)
                    if ref & 0x8000_0000 != 0 { throw Failure.nestedIndex }
                    let refSize = ref & 0x7FFF_FFFF
                    segments.append((offset, refSize, Double(u32(p + 4)) / timescale))
                    offset += refSize
                    p += 12
                }
                return Index(initLength: pos, segments: segments.map { (offset: $0.0, size: $0.1, duration: $0.2) })
            }
            if type == "moof" || type == "mdat" { throw Failure.noIndex }  // fragments began, no index
            pos += size
        }
        return nil
    }
}
