import Foundation

/// Keeps ClearTube's own background requests to YouTube (rows loading ahead,
/// videos getting ready while you rest on them) at a human pace.
/// In silent test runs (-mute) nothing automatic is asked within 3 minutes of
/// the last request, so tests keep the agreed spacing; presses always go through.
enum Pace {
    static let testRun = CommandLine.arguments.contains("-mute")
    // Only touched from the main thread (views, presses).
    nonisolated(unsafe) private static var last = Date.distantPast

    /// Records a request the person asked for (a press, opening a page).
    static func note() { last = Date() }

    /// fix45: false while the scene isn't .active (TV asleep, app in the background).
    nonisolated(unsafe) static var appActive = true
    /// fix45 backup: after the whole app was paused 30 s or more (a host sleep the
    /// scene didn't see, like the simulator's dark wakes), automatic requests wait 60 s.
    nonisolated(unsafe) static var holdUntil = Date.distantPast
    /// Posted on the main thread when automatic work may start again.
    static let resumed = Notification.Name("ClearTubeAutomaticResumed")
    /// fix50: when the scene phase last changed. A pause that the scene saw (it went
    /// inactive or background) is handled by becameActive, not held again here.
    nonisolated(unsafe) static var phaseChangedAt = Date.distantPast
    static func suspendSeen(_ gap: TimeInterval) {
        if Date().timeIntervalSince(phaseChangedAt) < gap + 5 {
            AutoTest.log("pace: app was paused \(Int(gap)) s, but the scene saw it (\(appActive ? "active again" : "not active")): no extra hold")
            return
        }
        holdUntil = Date().addingTimeInterval(60)
        AutoTest.log("pace: app was paused \(Int(gap)) s, automatic requests held for 60 s")
        DispatchQueue.main.asyncAfter(deadline: .now() + 60.5) {
            guard Date() >= holdUntil else { return }
            AutoTest.log("pace: hold after the pause over")
            NotificationCenter.default.post(name: resumed, object: nil)
        }
    }
    /// The scene came back to .active: the person is there, so the hold ends too.
    static func becameActive(_ active: Bool) {
        appActive = active
        phaseChangedAt = Date()
        guard active else { return }
        holdUntil = .distantPast
        NotificationCenter.default.post(name: resumed, object: nil)
    }

    /// Seconds until an automatic request may go (test spacing in -mute runs).
    static func waitLeft(gap: TimeInterval = 3) -> TimeInterval {
        max(0, (testRun ? 180 : gap) - Date().timeIntervalSince(last))
    }

    /// Whether an automatic request may go now; records it if so.
    /// visible: a recovery the person would see on screen (fix45): goes through the
    /// hold after a pause, never while the app isn't active.
    static func allowAutomatic(_ what: String, gap: TimeInterval = 3, inTests: Bool = false, visible: Bool = false) -> Bool {
        guard appActive else { AutoTest.log("pace: held \(what) while inactive"); return false }
        guard visible || Date() >= holdUntil else { AutoTest.log("pace: held \(what) after a pause"); return false }
        let needed = testRun && !inTests ? 180 : gap
        guard Date().timeIntervalSince(last) >= needed else {
            AutoTest.log("pace: held back \(what)")
            return false
        }
        last = Date()
        return true
    }

    /// fix62: on the main thread, like every other use of Pace.last. Waits until an
    /// automatic request may go (3 s gap; 180 s in -mute
    /// runs), then records it, as allowAutomatic does. Cancelled with its task (the
    /// screen going away). False if cancelled or still held after `limit` seconds.
    @MainActor static func waitForTurn(_ what: String, limit: TimeInterval = 240) async -> Bool {
        let start = Date()
        var logged = false
        while !Task.isCancelled {
            let away = !appActive || Date() < holdUntil
            if !away, waitLeft() <= 0, allowAutomatic(what) { return true }
            // fix74: one last try at the limit (above), and no sleep past it (below).
            let left = limit - Date().timeIntervalSince(start)
            if left <= 0 { return false }
            if !logged {
                logged = true
                AutoTest.log("\(what): held by pace \(Int(waitLeft().rounded(.up))) s\(away ? " (app away)" : "")")
            }
            let wait = min(away ? 5 : max(waitLeft() + 0.2, 0.5), max(left, 0.05))
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
        return false
    }
}
