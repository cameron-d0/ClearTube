import AVFoundation
import Foundation

/// gap15: captions on by default when Settings says so, in the Apple TV's language,
/// a track YouTube's uploader made before an auto-generated one.
enum Captions {
    static let key = "cleartube.captions.on"
    static var on: Bool { UserDefaults.standard.bool(forKey: key) }

    static func applyDefault(to item: AVPlayerItem) {
        guard on else { return }
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        Task { @MainActor in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else {
                AutoTest.log("captions: none on this video")
                return
            }
            let matching = group.options.filter {
                ($0.locale?.language.languageCode?.identifier ?? $0.extendedLanguageTag?.prefix(2).description) == language
            }
            let pick = matching.first { !$0.displayName.lowercased().contains("auto") } ?? matching.first
            guard let pick else { AutoTest.log("captions: no \(language) track"); return }
            item.select(pick, in: group)
            AutoTest.log("captions: on, \(pick.displayName)")
        }
    }
}
