import Foundation

/// Everything the app remembers, kept on the Apple TV in UserDefaults:
/// subscriptions, where you stopped in each video, and recent history.
/// Survives the weekly reinstall because the app's bundle ID stays the same.
@MainActor
final class Library: ObservableObject {
    struct Progress: Codable { var seconds: Double; var duration: Double; var video: VideoItem; var updated: Date }

    @Published private(set) var subscriptions: [Channel] = [] { didSet { save() } }
    @Published private(set) var progress: [String: Progress] = [:] { didSet { save() } }
    @Published var maxHeight: Int = 1080 { didSet { save() } }
    /// Twitch channel login names you follow (stored here, no Twitch account).
    @Published private(set) var twitchChannels: [String] = [] { didSet { save() } }

    private let defaults = UserDefaults.standard
    private let key = "cleartube.library.v1"

    private struct Stored: Codable {
        var subscriptions: [Channel]
        var progress: [String: Progress]
        var maxHeight: Int
        var twitchChannels: [String]?
    }

    init() {
        if let data = defaults.data(forKey: key),
           let s = try? JSONDecoder().decode(Stored.self, from: data) {
            subscriptions = s.subscriptions
            progress = s.progress
            maxHeight = s.maxHeight
            twitchChannels = s.twitchChannels ?? []
        }
    }

    private func save() {
        let s = Stored(subscriptions: subscriptions, progress: progress, maxHeight: maxHeight, twitchChannels: twitchChannels)
        if let data = try? JSONEncoder().encode(s) { defaults.set(data, forKey: key) }
    }

    // MARK: Subscriptions

    func isSubscribed(_ channelID: String) -> Bool { subscriptions.contains { $0.id == channelID } }

    func toggle(_ channel: Channel) {
        if isSubscribed(channel.id) {
            subscriptions.removeAll { $0.id == channel.id }
        } else {
            subscriptions.append(channel)
            subscriptions.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    // MARK: Continue watching

    /// Videos started but not finished, newest first.
    var continueWatching: [VideoItem] {
        progress.values
            .filter { $0.seconds > 15 && ($0.duration <= 0 || $0.seconds < $0.duration * 0.95) }
            .sorted { $0.updated > $1.updated }
            .prefix(20)
            .map(\.video)
    }

    func resumePoint(for id: String) -> Double {
        guard let p = progress[id], p.duration <= 0 || p.seconds < p.duration * 0.95 else { return 0 }
        return max(0, p.seconds - 3)   // a few seconds of context on resume
    }

    func record(_ video: VideoItem, seconds: Double, duration: Double) {
        guard seconds.isFinite, seconds > 1 else { return }
        progress[video.id] = Progress(seconds: seconds, duration: duration.isFinite ? duration : 0,
                                      video: video, updated: Date())
        if progress.count > 300 {   // keep it small
            let oldest = progress.sorted { $0.value.updated < $1.value.updated }.prefix(progress.count - 300)
            for (k, _) in oldest { progress[k] = nil }
        }
    }

    // MARK: Twitch

    func followTwitch(_ login: String) {
        let l = login.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "www.", with: "")
            .replacingOccurrences(of: "twitch.tv/", with: "")
        guard !l.isEmpty, l.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }), !twitchChannels.contains(l) else { return }
        twitchChannels.append(l)
        twitchChannels.sort()
    }

    func unfollowTwitch(_ login: String) { twitchChannels.removeAll { $0 == login } }

    func forgetEverything() {
        twitchChannels = []
        subscriptions = []
        progress = [:]
    }
}
