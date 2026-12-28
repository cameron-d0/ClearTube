import Foundation
import Network
import Combine   // NotificationCenter.Publisher

/// gapN: tells screens when the network comes back after being down (an Apple TV that
/// wakes before its Wi-Fi does, a router restart). A screen showing a load failure then
/// tries once more, through Pace (so no burst, and nothing while the app is away).
/// One notice per down → up change; nothing on launch if the network was never down.
enum Reconnect {
    static let name = Notification.Name("ClearTubeNetworkBack")
    // Only touched on the main thread.
    nonisolated(unsafe) private static var monitor: NWPathMonitor?
    nonisolated(unsafe) private static var wasDown = false

    /// Starts watching on first use (the first screen that listens).
    static var back: NotificationCenter.Publisher {
        start()
        return NotificationCenter.default.publisher(for: name)
    }

    private static func start() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { path in
            let up = path.status == .satisfied
            DispatchQueue.main.async { changed(up) }
        }
        m.start(queue: DispatchQueue(label: "cleartube.reconnect", qos: .utility))
        monitor = m
    }

    /// gapN v2: a failure that means "not online yet" (the path can say online before DNS
    /// works); such a load gets one more try 5 s later, paced.
    static func isOffline(_ error: Error) -> Bool {
        guard let e = error as? URLError else { return false }
        return [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed].contains(e.code)
    }

    /// gapN v2: a retry owned by a screen: waits `delay`, then its turn with Pace (nothing
    /// while the app is away), then runs. The screen keeps the task, cancels it when it
    /// goes, and replaces any older one, so at most one is queued per screen.
    static func paced(_ what: String, after delay: TimeInterval = 0,
                                 _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, await Pace.waitForTurn(what), !Task.isCancelled else { return }
            AutoTest.log("network: \(what)")
            await work()
        }
    }

    private static func changed(_ up: Bool) {
        if !up {
            if !wasDown { AutoTest.log("network: down") }
            wasDown = true
            return
        }
        guard wasDown else { return }
        wasDown = false
        AutoTest.log("network: back, pages with a failed load try once more")
        NotificationCenter.default.post(name: name, object: nil)
    }
}
