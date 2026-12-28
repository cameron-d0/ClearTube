//
//  YouTube.swift
//  YouTubeKit
//
//  Created by Alexander Eichhorn on 04.09.21.
//

import Foundation
@preconcurrency import os.log

@available(iOS 13.0, watchOS 6.0, tvOS 13.0, macOS 10.15, *)
public class YouTube {
    
    private var _js: String?
    private var _jsURL: URL?
    
#if swift(>=5.10)
    nonisolated(unsafe) private static var __js: String? // caches js between calls
    nonisolated(unsafe) private static var __jsURL: URL?
#else
    private static var __js: String? // caches js between calls
    private static var __jsURL: URL?
#endif
    
    private var _videoInfos: [InnerTube.VideoInfo]?
    
    private var _watchHTML: String?
    private var _embedHTML: String?
    private var playerConfigArgs: [String: Any]?
    private var _ageRestricted: Bool?
    private var _signatureTimestamp: Int?
    private var _ytcfg: Extraction.YtCfg?
    
    private var _fmtStreams: [Stream]?
    
    private var initialData: Data?

    /// Represents a property that provides metadata for a YouTube video.
    ///
    /// This property allows you to retrieve metadata for a YouTube video asynchronously.
    /// - Note: Currently doesn't respect `method` set. It always uses `.local`
    public var metadata: YouTubeMetadata? {
        get async throws {
            return .metadata(from: try await videoDetails)
        }
    }

    public let videoID: String
    
    // ClearTube patch (fix61): www. directly, not a redirect from youtube.com.
    var watchURL: URL {
        URL(string: "https://www.youtube.com/watch?v=\(videoID)")!
    }
    
    private var extendedWatchURL: URL {
        URL(string: "https://www.youtube.com/watch?v=\(videoID)&bpctr=9999999999&has_verified=1")!
    }
    
    var embedURL: URL {
        URL(string: "https://www.youtube.com/embed/\(videoID)")!
    }
    
    // stream monostate TODO
    
    private var author: String?
    private var title: String?
    private var publishDate: String?
    
    let useOAuth: Bool
    let allowOAuthCache: Bool
    
    let methods: [ExtractionMethod]
    
    private let log = OSLog(YouTube.self)
    
    /// - parameter methods: Methods used to extract streams from the video - ordered by priority (Default: `local` on iOS, macOS, tvOS, visionOS; `remote` on watchOS)
    public init(videoID: String, proxies: [String: URL] = [:], useOAuth: Bool = false, allowOAuthCache: Bool = false, methods: [ExtractionMethod] = .default) {
        self.videoID = videoID
        self.useOAuth = useOAuth
        self.allowOAuthCache = allowOAuthCache
        // TODO: install proxies if needed
        
        if methods.isEmpty {
#if canImport(JavaScriptCore)
            self.methods = [.local]
#else
            self.methods = [.remote]
#endif
        } else {
            self.methods = methods.removeDuplicates()
        }
    }
    
    /// - parameter methods: Methods used to extract streams from the video - ordered by priority (Default: `local` on iOS, macOS, tvOS, visionOS; `remote` on watchOS)
    public convenience init(url: URL, proxies: [String: URL] = [:], useOAuth: Bool = false, allowOAuthCache: Bool = false, methods: [ExtractionMethod] = .default) {
        let videoID = Extraction.extractVideoID(from: url.absoluteString) ?? ""
        self.init(videoID: videoID, proxies: proxies, useOAuth: useOAuth, allowOAuthCache: allowOAuthCache, methods: methods)
    }
    
    
    private var watchHTML: String {
        get async throws {
            if let cached = _watchHTML {
                return cached
            }
            var request = URLRequest(url: extendedWatchURL)
            request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            request.setValue("en-US,en", forHTTPHeaderField: "accept-language")
            request.httpShouldHandleCookies = false
            let (data, response) = try await URLSession.shared.data(for: request)
            if response.url?.host?.hasSuffix("youtube.com") == false {
                // Rate-limited IPs get redirected to a captcha page (google.com/sorry), while the embed page
                // still provides the player JS URL and ytcfg
                os_log("Watch page blocked, falling back to embed page", log: log, type: .info)
                _watchHTML = try await embedHTML
            } else {
                _watchHTML = String(data: data, encoding: .utf8) ?? ""
            }
            return _watchHTML!
        }
    }
    
    private var embedHTML: String {
        get async throws {
            if let cached = _embedHTML {
                return cached
            }
            var request = URLRequest(url: embedURL)
            request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            request.setValue("en-US,en", forHTTPHeaderField: "accept-language")
            request.setValue("https://www.reddit.com/", forHTTPHeaderField: "Referer")
            request.httpShouldHandleCookies = false
            let (data, _) = try await URLSession.shared.data(for: request)
            _embedHTML = String(data: data, encoding: .utf8) ?? ""
            return _embedHTML!
        }
    }
    
    
    /// check whether the video is available
    public func checkAvailability() async throws {
        let html = try await watchHTML
        // Skipped without an initial player response (e.g. embed page fallback), as InnerTube responses still report playability
        guard case let (status, messages)? = try? Extraction.playabilityStatus(watchHTML: html) else {
            return
        }

        switch status {
        case .unplayable:
            if messages.contains(where: { $0.starts(with: "Join this channel to get access to members-only content") }) {
                throw YouTubeKitError.membersOnly
            }
        case .loginRequired:
            if messages.contains(where: {
                $0 == "Private video" || $0.starts(with: "This is a private video") || $0.starts(with: "This video is private")
            }) {
                throw YouTubeKitError.videoPrivate
            }
        case .error:
            throw YouTubeKitError.videoUnavailable
        case .liveStream:
            let streamingData = try await videoInfos.map { $0.streamingData }
            if streamingData.allSatisfy({ $0?.hlsManifestUrl == nil }) {
                throw YouTubeKitError.liveStreamError
            }
        case .ok, .none:
            break
        }
    }
    
    public var ageRestricted: Bool {
        get async throws {
            if let cached = _ageRestricted {
                return cached
            }
            
            _ageRestricted = try await Extraction.isAgeRestricted(watchHTML: watchHTML)
            return _ageRestricted!
        }
    }
    
    var jsURL: URL {
        get async throws {
            if let cached = _jsURL {
                return cached
            }
            
            if try await ageRestricted {
                _jsURL = try await URL(string: Extraction.jsURL(html: embedHTML))!
            } else {
                _jsURL = try await URL(string: Extraction.jsURL(html: watchHTML))!
            }
            return _jsURL!
        }
    }
    
    var js: String {
        get async throws {
            if let cached = _js {
                return cached
            }
            
            let jsURL = try await jsURL
            
            if YouTube.__jsURL != jsURL {
                let (data, _) = try await URLSession.shared.data(from: jsURL)
                _js = String(data: data, encoding: .utf8) ?? ""
                YouTube.__js = _js
                YouTube.__jsURL = jsURL
            } else {
                _js = YouTube.__js
            }
            return _js!
        }
    }

    var signatureTimestamp: Int? {
        get async throws {
            if let cached = _signatureTimestamp {
                return cached
            }
            
            _signatureTimestamp = try await Extraction.extractSignatureTimestamp(fromJS: js)
            return _signatureTimestamp
        }
    }
    
    var ytcfg: Extraction.YtCfg {
        get async throws {
            if let cached = _ytcfg {
                return cached
            }
            // ClearTube patch: one watch-page download per hour, not one per video.
            // fix61 keepYtcfg: kept across launches for 24 h (no watch page on the first press).
            if YouTube.cacheYtcfg, YouTube.keepYtcfg, YouTube.__ytcfg == nil { YouTube.__ytcfg = YouTube.savedYtcfg() }
            if YouTube.cacheYtcfg, let shared = YouTube.__ytcfg, Date().timeIntervalSince(shared.at) < YouTube.ytcfgLifetime {
                _ytcfg = shared.cfg
                return shared.cfg
            }
            // fix70: an early fetch is under way: use its answer, not a second watch page.
            // If it fails, this lookup fetches its own as before.
            // fix75: but not for longer than earlyYtcfgWait: a stalled early fetch must not
            // hold a press; past that, this lookup fetches its own.
            if YouTube.cacheYtcfg, let pending = YouTube.inFlight(),
               let cfg = await YouTube.value(of: pending, within: YouTube.earlyYtcfgWait) {
                _ytcfg = cfg
                return cfg
            }
            _ytcfg = try await Extraction.extractYtCfg(from: watchHTML)
            YouTube.__ytcfg = (_ytcfg!, Date())
            if YouTube.keepYtcfg { YouTube.saveYtcfg(_ytcfg!) }
            return _ytcfg!
        }
    }
    
    /// Interface to query both adaptive (DASH) and progressive streams.
    /// Returns a list of streams if they have been initialized.
    /// If the streams have not been initialized, finds all relevant streams and initializes them.
    public var streams: [Stream] {
        get async throws {
            try await checkAvailability()
            if let cached = _fmtStreams {
                return cached
            }
            
            let result = try await Task.retry(with: methods) { method in
                switch method {
#if canImport(JavaScriptCore)
                case .local:
                    // loads fallback clients if the default ones returned no streaming data
                    _ = try await self.streamingData
                    let videoInfos = try await self.videoInfos
                    
                    var streams = [Stream]()
                    var firstSource = [Stream]()
                    var existingITags = Set<Int>()
                    
                    func process(videoInfo: InnerTube.VideoInfo) async throws {
                        guard let streamingData = videoInfo.streamingData else { return }
                        
                        var streamManifest = Extraction.applyDescrambler(streamData: streamingData)
                        
                        do {
                            try await Extraction.applySignature(streamManifest: &streamManifest, videoInfo: videoInfo, js: js)
                        } catch {
                            // to force an update to the js file, we clear the cache and retry
                            _js = nil
                            _jsURL = nil
                            YouTube.__js = nil
                            YouTube.__jsURL = nil
                            try await Extraction.applySignature(streamManifest: &streamManifest, videoInfo: videoInfo, js: js)
                        }
                        
                        // filter out dubbed audio tracks
                        streamManifest = Extraction.filterOutDubbedAudio(streamManifest: streamManifest)
                        
                        let newStreams = streamManifest.compactMap { try? Stream(format: $0, availableAt: videoInfo.streamsAvailableAt) }
                        
                        // make sure only one stream per itag exists.
                        // ClearTube patch: each source's ad hold is separate, so for each
                        // format keep the copy that YouTube releases first. The first
                        // source's copies are kept too, in case a faster one won't open.
                        for stream in newStreams {
                            if existingITags.insert(stream.itag.itag).inserted {
                                streams.append(stream)
                                firstSource.append(stream)
                            } else if let i = streams.firstIndex(where: { $0.itag.itag == stream.itag.itag }),
                                      stream.availableAt < streams[i].availableAt.addingTimeInterval(-1) {
                                streams[i] = stream
                            }
                        }
                    }
                    
                    for videoInfo in videoInfos {
                        try await process(videoInfo: videoInfo)
                    }
                    
                    // if no progressive (audio+video) tracks were found, try to do one more call to maybe get them
                    if !streams.contains(where: { $0.includesVideoAndAudioTrack }) {
                        if let videoInfo = try? await loadAdditionalVideoInfos(forClient: .mediaConnectFrontend), videoInfo.streamingData != nil {
                            os_log("Found no progressive streams. Called mediaConnectFrontend client to get additional video infos", log: log, type: .info)
                            try await process(videoInfo: videoInfo)
                        }
                    }
                    
                    self.firstSourceStreams = firstSource
                    return streams
#endif
                    
                case .remote(let serverURL):
                    let remoteClient = RemoteYouTubeClient(serverURL: serverURL)
                    let remoteStreams = try await remoteClient.extractStreams(forVideoID: videoID)
                    
                    return remoteStreams.compactMap { try? Stream(remoteStream: $0) }
                }
            }
            
            _fmtStreams = result
            return result
        }
    }
    
    /// Returns a list of live streams - currently only HLS supported
    /// - Note: Currently doesn't respect `method` set. It always uses `.local`
    public var livestreams: [Livestream] {
        get async throws {
            var livestreams = [Livestream]()
            let hlsURLs = try await streamingData.compactMap { $0.hlsManifestUrl }.compactMap { URL(string: $0) }
            livestreams.append(contentsOf: hlsURLs.map { Livestream(url: $0, streamType: .hls) })
            return livestreams
        }
    }

    /// streaming data from video info
    var streamingData: [InnerTube.StreamingData] {
        get async throws {
            let streamingData = try await videoInfos.compactMap { $0.streamingData }
            if !streamingData.isEmpty {
                return streamingData
            } else {
                if let videoInfo = try? await loadAdditionalVideoInfos(forClient: .webEmbed), let streamingData = videoInfo.streamingData {
                    _videoInfos = [videoInfo]
                    return [streamingData]
                }

                try await bypassAgeGate()
                let streamingData = try await videoInfos.compactMap { $0.streamingData }
                if !streamingData.isEmpty {
                    return streamingData
                } else {
                    throw YouTubeKitError.extractError
                }
            }
        }
    }

    /// Video details from video info.
    var videoDetails: [InnerTube.VideoInfo.VideoDetails] {
        get async throws {
            try await videoInfos.compactMap { $0.videoDetails }
        }
    }
    
    /// ClearTube patch: a caption track YouTube offers for the video (WebVTT link).
    public struct CaptionTrack: Sendable {
        public let name: String
        public let languageCode: String
        public let isAutomatic: Bool
        public let vttURL: URL
    }
    /// ClearTube patch: captions from the player response used for playback.
    public private(set) var captionTracks: [CaptionTrack] = []

    private func noteCaptions(_ info: InnerTube.VideoInfo) {
        guard captionTracks.isEmpty, let tracks = info.captions?.playerCaptionsTracklistRenderer?.captionTracks else { return }
        captionTracks = tracks.compactMap { t in
            guard var c = URLComponents(string: t.baseUrl) else { return nil }
            c.queryItems = (c.queryItems ?? []).filter { $0.name != "fmt" } + [URLQueryItem(name: "fmt", value: "vtt")]
            guard let url = c.url else { return nil }
            let lang = t.languageCode ?? "und"
            return CaptionTrack(name: t.name?.text.isEmpty == false ? t.name!.text : lang,
                                languageCode: lang, isAutomatic: t.kind == "asr", vttURL: url)
        }
    }

    /// ClearTube patch: the player settings from the watch page, shared between videos.
    nonisolated(unsafe) private static var __ytcfg: (cfg: Extraction.YtCfg, at: Date)?
    nonisolated(unsafe) public static var cacheYtcfg = true
    /// ClearTube patch (fix61, -keepytcfg): keep the watch-page settings (visitor id)
    /// for 24 h across launches instead of 1 h in memory.
    nonisolated(unsafe) public static var keepYtcfg = false
    private static var ytcfgLifetime: TimeInterval { keepYtcfg ? 24 * 3600 : 3600 }
    private static let ytcfgKey = "ClearTube.ytcfg"
    private static func savedYtcfg() -> (cfg: Extraction.YtCfg, at: Date)? {
        guard let saved = UserDefaults.standard.dictionary(forKey: ytcfgKey),
              let at = saved["at"] as? Double, let data = saved["cfg"] as? Data,
              Date().timeIntervalSince1970 - at < 24 * 3600,
              let cfg = try? JSONDecoder().decode(Extraction.YtCfg.self, from: data) else { return nil }
        return (cfg, Date(timeIntervalSince1970: at))
    }
    private static func saveYtcfg(_ cfg: Extraction.YtCfg) {
        guard let data = try? JSONEncoder().encode(cfg) else { return }
        UserDefaults.standard.set(["at": Date().timeIntervalSince1970, "cfg": data], forKey: ytcfgKey)
    }
    /// ClearTube patch (fix70): settings already at hand (memory, or the kept copy), so a
    /// lookup sends no watch page.
    public static var hasYtcfg: Bool {
        if cacheYtcfg, keepYtcfg, __ytcfg == nil { __ytcfg = savedYtcfg() }
        guard cacheYtcfg, let shared = __ytcfg else { return false }
        return Date().timeIntervalSince(shared.at) < ytcfgLifetime
    }
    /// ClearTube patch (fix70): the settings only (one watch page), ahead of the first lookup.
    public static func refreshYtcfg(videoID: String) async throws {
        let yt = YouTube(videoID: videoID, methods: [.local])
        // The watch page directly, not yt.ytcfg (that would wait on this same task).
        let task = Task { () throws -> Extraction.YtCfg in
            let cfg = try await Extraction.extractYtCfg(from: yt.watchHTML)
            __ytcfg = (cfg, Date())
            if keepYtcfg { saveYtcfg(cfg) }
            return cfg
        }
        inFlight(set: task)
        defer { inFlight(set: nil) }
        _ = try await task.value
    }
    /// fix75: written by the early fetch and read by lookups on other threads, so behind a lock.
    nonisolated(unsafe) private static var ytcfgInFlight: Task<Extraction.YtCfg, Error>?
    private static let inFlightLock = NSLock()
    private static func inFlight(set task: Task<Extraction.YtCfg, Error>?) {
        inFlightLock.lock(); ytcfgInFlight = task; inFlightLock.unlock()
    }
    private static func inFlight() -> Task<Extraction.YtCfg, Error>? {
        inFlightLock.lock(); defer { inFlightLock.unlock() }; return ytcfgInFlight
    }
    /// fix75: how long a lookup waits for an early fetch already under way (seconds).
    nonisolated(unsafe) public static var earlyYtcfgWait: Double = 1.5
    /// fix75: the task's value, or nil if it fails or takes longer than `seconds`. The task
    /// itself carries on (its answer is still kept for later lookups).
    private static func value(of task: Task<Extraction.YtCfg, Error>, within seconds: Double) async -> Extraction.YtCfg? {
        final class Once: @unchecked Sendable {
            private let lock = NSLock(); private var done = false
            func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        let once = Once()
        return await withCheckedContinuation { (c: CheckedContinuation<Extraction.YtCfg?, Never>) in
            Task { let v = try? await task.value; if once.claim() { c.resume(returning: v) } }
            Task { try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)); if once.claim() { c.resume(returning: nil) } }
        }
    }
    /// ClearTube patch (fix61): drop the kept settings (YouTube refused with them).
    public static func forgetYtcfg() {
        __ytcfg = nil
        UserDefaults.standard.removeObject(forKey: ytcfgKey)
    }

    /// ClearTube patch: each source's opening-ad hold in seconds (-1 = the source failed).
    public private(set) var prerollHolds: [(String, TimeInterval)] = []
    /// ClearTube patch: the formats as the first source sent them, held or not.
    public private(set) var firstSourceStreams: [Stream] = []
    /// ClearTube patch: YouTube's own HLS stream from the visionOS answer (no
    /// hold), kept from `quickStreams()` so playing it costs no extra request.
    public private(set) var quickHLS: URL?
    /// ClearTube patch: the video's length from the same answer, in seconds.
    public private(set) var quickLength: Double?
    /// ClearTube patch: why `tvSamsungStreams()` came back empty, for the log.
    public private(set) var lastAlternateProblem: String?

    /// ClearTube patch, tests only: how long the TV source would hold this video
    /// for its opening ad. Only the answer is read; its links are never requested.
    public func controlHold() async throws -> TimeInterval {
        let innertube = InnerTube(client: .tvSamsung, signatureTimestamp: _signatureTimestamp, ytcfg: try await ytcfg,
                                  useOAuth: useOAuth, allowCache: allowOAuthCache)
        return try await innertube.player(videoID: videoID).prerollWaitDuration
    }

    /// ClearTube patch: the TV source's own copies, each with that source's
    /// opening-ad hold in `availableAt`. For the hand-over from the visionOS copy
    /// (whose links stop after about a minute without a PO token) and for
    /// -dumplinks. Its links must not be requested before `availableAt`.
    public func tvSamsungStreams() async throws -> [Stream] {
        // The TV source's links are signed with YouTube's player code, so its
        // answer needs the player code's signature timestamp. `_signatureTimestamp`
        // is only the cache and was still empty on the fast path (P1: 0 formats).
        let innertube = InnerTube(client: .tvSamsung, signatureTimestamp: try await signatureTimestamp, ytcfg: try await ytcfg,
                                  useOAuth: useOAuth, allowCache: allowOAuthCache)
        let info = try await innertube.player(videoID: videoID)
        guard info.videoDetails?.videoId == videoID, let data = info.streamingData else {
            lastAlternateProblem = "video \(info.videoDetails?.videoId ?? "nil"), playability \(info.playabilityStatus?.status ?? "nil")\(info.playabilityStatus?.reason.map { ": \($0)" } ?? ""), streamingData \(info.streamingData == nil ? "missing" : "present")"
            return []
        }
        var manifest = Extraction.applyDescrambler(streamData: data)
#if canImport(JavaScriptCore)
        try await Extraction.applySignature(streamManifest: &manifest, videoInfo: info, js: js)
#endif
        manifest = Extraction.filterOutDubbedAudio(streamManifest: manifest)
        return manifest.compactMap { try? Stream(format: $0, availableAt: info.streamsAvailableAt) }
    }

    /// ClearTube patch: the fast way in. The visionOS source usually sends formats
    /// with no opening-ad hold and plain links. Asks only that source, without
    /// waiting for the others or for YouTube's player code. Returns nil when that
    /// source has a hold, a refusal, or links that need YouTube's player code to unlock
    /// (and that code isn't already loaded); then use `streams` as usual.
    public func quickStreams() async throws -> [Stream]? {
        let innertube = InnerTube(client: .visionOS, signatureTimestamp: _signatureTimestamp, ytcfg: try await ytcfg,
                                  useOAuth: useOAuth, allowCache: allowOAuthCache)
        let info = try await innertube.player(videoID: videoID)
        if info.videoDetails?.videoId == videoID, info.prerollWaitDuration == 0,
           let h = info.streamingData?.hlsManifestUrl {
            quickHLS = URL(string: h)
            quickLength = info.videoDetails?.lengthSeconds.flatMap(Double.init)
        }
        guard info.videoDetails?.videoId == videoID, info.prerollWaitDuration == 0,
              let data = info.streamingData else { return nil }
        noteCaptions(info)
        var manifest = Extraction.applyDescrambler(streamData: data)
        func isLocked(_ f: InnerTube.StreamingData.Format) -> Bool {
            f.s != nil || (f.url.flatMap { URLComponents(string: $0)?.queryItems?.contains { $0.name == "n" } } ?? true)
        }
#if canImport(JavaScriptCore)
        if let js = _js ?? YouTube.__js, manifest.contains(where: isLocked) {
            try Extraction.applySignature(streamManifest: &manifest, videoInfo: info, js: js)
        } else {
            manifest.removeAll(where: isLocked)   // keep only links that play as they are
        }
#else
        manifest.removeAll(where: isLocked)
#endif
        manifest = Extraction.filterOutDubbedAudio(streamManifest: manifest)
        let streams = manifest.compactMap { try? Stream(format: $0, availableAt: info.streamsAvailableAt) }
        return streams.isEmpty ? nil : streams
    }

    var videoInfos: [InnerTube.VideoInfo] {
        get async throws {
            if let cached = _videoInfos {
                return cached
            }
            
            // try extracting video infos from watch html directly as well
            // (temporarily disabled upstream: Extraction.getVideoInfo(fromHTML: watchHTML))
            let watchVideoInfoTask = Task<InnerTube.VideoInfo?, Never> { nil }

            let signatureTimestamp = try await signatureTimestamp
            let ytcfg = try await ytcfg
            
            let innertubeClients: [InnerTube.ClientType] = [.tvSamsung, .visionOS, .web]
            
            let results: [Result<InnerTube.VideoInfo, Error>] = await innertubeClients.concurrentMap { [videoID, useOAuth, allowOAuthCache] client in
                let innertube = InnerTube(client: client, signatureTimestamp: signatureTimestamp, ytcfg: ytcfg, useOAuth: useOAuth, allowCache: allowOAuthCache)
                
                do {
                    let innertubeResponse = try await innertube.player(videoID: videoID)
                    return .success(innertubeResponse)
                } catch let error {
                    return .failure(error)
                }
            }
            
            var videoInfos = [InnerTube.VideoInfo]()
            var errors = [Error]()

            // ClearTube patch: report each source's opening-ad hold, for the app's log.
            self.prerollHolds = zip(innertubeClients, results).map { client, result in
                if case .success(let info) = result { return (client.rawValue, info.prerollWaitDuration) }
                return (client.rawValue, -1)
            }
            
            for result in results {
                switch result {
                case .success(let innertubeResponse):
                    videoInfos.append(innertubeResponse)
                case .failure(let error):
                    errors.append(error)
                }
            }
            
            // append potentially extracted video info (with least priority)
            if let watchVideoInfo = await watchVideoInfoTask.value {
                videoInfos.append(watchVideoInfo)
            }
            
            // remove video infos with incorrect videoID
            for (i, videoInfo) in videoInfos.enumerated() where videoInfo.videoDetails?.videoId != videoID {
                os_log("Skipping player response from client %{public}i. Got player response for %{public}@ instead of %{public}@", log: log, type: .info, i, videoInfo.videoDetails?.videoId ?? "nil", videoID)
            }
            videoInfos = videoInfos.filter { $0.videoDetails?.videoId == videoID }
            
            if videoInfos.isEmpty {
                throw errors.first ?? YouTubeKitError.extractError
            }
            
            _videoInfos = videoInfos
            videoInfos.forEach(noteCaptions)
            return videoInfos
        }
    }
    
    private func loadAdditionalVideoInfos(forClient client: InnerTube.ClientType) async throws -> InnerTube.VideoInfo {
        let signatureTimestamp = try await signatureTimestamp
        let ytcfg = if client == .webEmbed {
            try await Extraction.extractYtCfg(from: embedHTML)
        } else {
            try await ytcfg
        }
        let innertube = InnerTube(client: client, signatureTimestamp: signatureTimestamp, ytcfg: ytcfg, useOAuth: useOAuth, allowCache: allowOAuthCache)
        let videoInfo = try await innertube.player(videoID: videoID)
        
        // ignore if incorrect videoID
        if videoInfo.videoDetails?.videoId != videoID {
            os_log("Skipping player response from %{public}@ client. Got player response for %{public}@ instead of %{public}@", log: log, type: .info, client.rawValue, videoInfo.videoDetails?.videoId ?? "nil", videoID)
            throw YouTubeKitError.extractError
        }
        
        return videoInfo
    }
    
    private func bypassAgeGate() async throws {
        let signatureTimestamp = try await signatureTimestamp
        let ytcfg = try await ytcfg
        let innertube = InnerTube(client: .webCreator, signatureTimestamp: signatureTimestamp, ytcfg: ytcfg, useOAuth: useOAuth, allowCache: allowOAuthCache)
        let innertubeResponse = try await innertube.player(videoID: videoID)

        if innertubeResponse.playabilityStatus?.status == "UNPLAYABLE" || innertubeResponse.playabilityStatus?.status == "LOGIN_REQUIRED" {
            throw YouTubeKitError.videoAgeRestricted
        }

        if innertubeResponse.videoDetails?.videoId != videoID {
            os_log("Skipping player response from webCreator client. Got player response for %{public}@ instead of %{public}@", log: log, type: .info, innertubeResponse.videoDetails?.videoId ?? "nil", videoID)
            throw YouTubeKitError.extractError
        }

        _videoInfos = [innertubeResponse]
    }
    
    /// Interface to query both adaptive (DASH) and progressive streams.
    /*public var streams: StreamQuery {
        get async throws {
            //try await checkAvailability()
            return StreamQuery(fmtStreams: try await fmtStreams)
        }
    }*/
    
}
