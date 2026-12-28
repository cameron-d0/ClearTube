import Foundation

/// Hands-free checks for the simulator, driven by launch arguments, so the app's
/// real flows can be verified from the Terminal without a remote:
///   xcrun simctl launch --console-pty booted com.example.cleartube -autosearch "lofi"
///   xcrun simctl launch --console-pty booted com.example.cleartube -autoplay dQw4w9WgXcQ
///   xcrun simctl launch --console-pty booted com.example.cleartube -autotwitch <login>
/// Every step prints a line starting with "[ClearTube]". Does nothing in normal use.
enum AutoTest {
    static func log(_ s: String) {
        let t = String(format: "%.1f", Date().timeIntervalSince(launch))
        print("[ClearTube] +\(t)s \(s)")
        fflush(stdout)
    }
    static let launch = Date()

    /// fix40: milliseconds from the last press, for every step until the picture
    /// shows. Only for 8 s after a press. Log lines only, any thread.
    /// fix45: always on, for the pause hold (Pace.suspendSeen); its log lines only in
    /// -mute runs. fix42: a background heartbeat that logs when the main
    /// thread hasn't answered for 2 s or more, to tell a blocked app from a stalled player.
    nonisolated(unsafe) private static var mainBeat = Date()
    nonisolated(unsafe) private static var mainSilentLogged = false
    nonisolated(unsafe) private static var lastTick = Date()
    nonisolated(unsafe) private static var lateAt = Date.distantPast   // fix72: watch queue last late
    static func startMainWatch() {
        let q = DispatchQueue(label: "cleartube.mainwatch", qos: .utility)
        lastTick = Date()
        @Sendable func beat() {
            // This queue's own 1 s tick late by 5 s or more: the whole process (or the
            // Mac running it) was suspended, not only the main thread.
            let gap = Date().timeIntervalSince(lastTick)
            if gap >= 5, Pace.testRun { log("mainwatch: whole app paused for \(String(format: "%.1f", gap)) s (process or machine suspended)") }
            // fix72: this queue's own 1 s tick late by 0.5 s or more (short of a pause): the
            // whole process wasn't running, so a "main blocked" line near it isn't main's doing.
            if gap >= 1.5, gap < 5 {
                lateAt = Date()
                if Pace.testRun { log("mainwatch: watch queue late \(String(format: "%.1f", gap - 1)) s (whole process not running)") }
            }
            if gap >= 30 { DispatchQueue.main.async { Pace.suspendSeen(gap) } }
            lastTick = Date()
            // fix50: a suspension isn't a main-thread block; start the main check afresh.
            if gap >= 5 {
                mainBeat = Date()
                mainSilentLogged = false
                q.asyncAfter(deadline: .now() + 1) { beat() }
                return
            }
            DispatchQueue.main.async { mainBeat = Date() }
            let silent = Date().timeIntervalSince(mainBeat)
            if silent >= 2, Pace.testRun {
                let last = wallLock.withLock { lastTrace }
                let processLate = Date().timeIntervalSince(lateAt) <= silent + 1   // fix72
                log("mainwatch: main thread blocked for \(String(format: "%.1f", silent)) s, last mark before it: \(last); watch queue \(processLate ? "also late (process stall)" : "on time (main only)")")
                mainSilentLogged = true
            } else if mainSilentLogged {
                log("mainwatch: main thread answering again")
                mainSilentLogged = false
            }
            q.asyncAfter(deadline: .now() + 1) { beat() }
        }
        q.async { beat() }
    }

    nonisolated(unsafe) static var pressAt: Date?
    /// fix49: wall-clock time (local, to the ms) on the press and every mark, so a
    /// screen recording can be lined up with the log exactly.
    private static let wallFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
    private static let wallLock = NSLock()
    static func wall(_ d: Date = Date()) -> String { wallLock.withLock { wallFormat.string(from: d) } }
    /// fix51: marks at any time (not only after a press), -mute runs only, with wall
    /// clock. The newest one is named when the main thread is reported blocked.
    nonisolated(unsafe) private static var lastTrace = "none"
    static func trace(_ s: String) {
        guard Pace.testRun else { return }
        let w = wall()
        wallLock.withLock { lastTrace = "\(s) [\(w)]" }
        log("t51: \(s) [\(w)]")
    }
    static func pressed() {
        let now = Date()
        pressAt = now
        log("t40: press at wall \(wall(now)) (epoch ms \(Int64(now.timeIntervalSince1970 * 1000)))")
    }
    static func mark(_ s: String) {
        guard let p = pressAt else { return }
        let now = Date()
        let ms = Int(now.timeIntervalSince(p) * 1000)
        if ms < 8000 { log("t40: \(s) at \(ms) ms after the press [\(wall(now))]") }
    }

    static func value(_ flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    @MainActor
    static func run(playback: Playback, library: Library, twitch: (String) -> Void) async {
        if let id = value("-probeplayer") { await PlayerProbe.run(id) }   // gap7 probe, test only
        if let id = value("-probelive") { await PlayerProbe.live(id) }   // gapV probe, test only
        if ProcessInfo.processInfo.arguments.contains("-probeguide") { await GuideProbe.run() }   // L4 probe, test only
        if let q = value("-autosearch") {
            log("search start: \(q)")
            do {
                let r = try await YouTubeSearch.search(q)
                log("search done: \(r.videos.count) videos, \(r.channels.count) channels; first: \(r.videos.first?.title ?? "-") / \(r.channels.first?.name ?? "-")")
                for v in r.videos.prefix(5) { log("  result \(v.id) [\(v.duration ?? "?")] \(v.title)") }
                if let c = r.channels.first {
                    let feed = try await ChannelFeed.latest(c)
                    log("channel feed \(c.name): \(feed.count) videos; newest: \(feed.first?.title ?? "-")")
                }
            } catch {
                log("search FAILED: \(error.localizedDescription)")
            }
        }
        if let id = value("-autoplay") {
            log("play start: \(id)")
            UpNext.clear()   // gap9 r3
            playback.play(VideoItem(id: id, title: "Auto test \(id)", channel: ""))
        }
        // -twitchwarm <login>:<seconds>: open the session early, wait, then press,
        // to check whether the opening ad has run out unseen.
        if let spec = value("-twitchwarm"), let colon = spec.lastIndex(of: ":"),
           let wait = UInt64(spec[spec.index(after: colon)...]) {
            let login = String(spec[..<colon])
            TwitchWarm.warm(login)
            log("twitch warm test: pressing \(login) in \(wait) s")
            try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            twitch(login)
        }
        if let login = value("-autotwitch") {
            log("twitch start: \(login)")
            twitch(login)
        }
    }
}

/// Whole seconds for log lines. A player's time or length can be NaN or
/// infinite (length unknown yet, live streams), and Int() of those crashes.
func wholeSeconds(_ value: Double?) -> Int {
    guard let value, value.isFinite else { return 0 }
    return Int(value)
}
