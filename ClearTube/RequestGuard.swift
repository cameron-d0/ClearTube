import AVFoundation
import Foundation

/// A stuck player must never keep asking YouTube or Twitch for pieces (P2,
/// 11 Dec: 26 requests in 27 s while frozen). Every 2 s this compares the
/// player's media request count and position over the last 10 s; more than 10
/// new requests with under 0.5 s of movement, while not paused, trips it once.
/// Armed only once the picture has moved (a slow first buffer is not a freeze),
/// and idle while `suspended` says so (a Twitch break holds the frame on purpose).
/// fix42: what the player last saw, for a stall line. Hosts only, never full links.
enum StallReport {
    static func lines(_ item: AVPlayerItem?) -> String {
        func host(_ s: String?) -> String { s.flatMap { URL(string: $0)?.host } ?? "-" }
        let errors = (item?.errorLog()?.events ?? []).suffix(5).map {
            "\($0.errorStatusCode) \($0.errorDomain) \(host($0.uri))"
        }
        let access = (item?.accessLog()?.events ?? []).suffix(5).map {
            "\(host($0.uri)) \($0.numberOfBytesTransferred) B, \($0.numberOfMediaRequests) req, \($0.numberOfStalls) stalls"
        }
        return "errors [\(errors.joined(separator: "; "))] access [\(access.joined(separator: "; "))]"
    }
    static func state(_ p: AVPlayer) -> String {
        let status = ["paused", "waiting", "playing"][p.timeControlStatus.rawValue]
        return "\(status) (\(p.reasonForWaitingToPlay?.rawValue ?? "-")), rate \(p.rate)"
    }
}

@MainActor
final class RequestGuard {
    private var timer: Timer?
    private struct Sample { let t: Date; let requests: Int; let position: Double }
    private var samples: [Sample] = []
    private var startPosition: Double?
    private var armed = false

    func start(_ player: AVPlayer, label: String, suspended: @escaping @MainActor () -> Bool = { false },
               onTrip: @escaping @MainActor () -> Void) {
        stop()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self, weak player] t in
            MainActor.assumeIsolated {
                // Owner or player gone without stop(): end the timer too.
                guard let self, let player else { t.invalidate(); return }
                guard let item = player.currentItem else { return }
                let p = player.currentTime().seconds
                let position = p.isFinite ? p : 0
                if !self.armed {
                    guard let s = self.startPosition else { self.startPosition = position; return }
                    guard abs(position - s) > 0.05 else { return }
                    self.armed = true
                    AutoTest.log("\(label): request guard armed (picture moving)")
                }
                if player.timeControlStatus == .paused || suspended() { self.samples.removeAll(); return }
                let requests = item.accessLog()?.events.reduce(0) { $0 + $1.numberOfMediaRequests } ?? 0
                let now = Date()
                self.samples.append(Sample(t: now, requests: requests, position: position))
                self.samples.removeAll { now.timeIntervalSince($0.t) > 10.5 }
                guard let first = self.samples.first, now.timeIntervalSince(first.t) >= 9.5 else { return }
                let grew = requests - first.requests
                if grew > 10, abs(position - first.position) < 0.5 {
                    AutoTest.log("\(label): request guard: \(grew) media requests in 10 s with no movement, stopping the player")
                    self.stop()
                    onTrip()
                }
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        samples.removeAll()
        startPosition = nil
        armed = false
    }
}
