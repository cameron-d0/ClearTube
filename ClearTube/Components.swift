import SwiftUI

/// A video card: sharp 16:9 picture that grows with a white outline when
/// highlighted; title, channel and "views · age" stay in place underneath.
struct VideoCard: View {
    let video: VideoItem
    var progress: Double? = nil   // 0...1, shown as a red bar
    @Environment(\.isFocused) private var focused
    @Environment(\.showBackdrop) private var showBackdrop
    @Environment(\.cardPressed) private var pressed   // fix69
    /// L5b: the row's tile width: VideoCard.width, or the larger first row on Home.
    @Environment(\.cardWidth) private var width

    /// L5: best estimate of YouTube's TV row tiles, ~520 pt (measured from an Apple TV photo of
    /// Nov 2025 and Google TV photos of May 2026; source lines in layout/LAYOUT-NOTES.md). Ours were 410.
    static let width: CGFloat = 520
    /// L5: the gap between tiles in a row (YouTube's is about 36 pt).
    static let gap: CGFloat = 36
    static var height: CGFloat { width * 9 / 16 }

    var body: some View {
        let _ = focused ? AutoTest.trace("card body (focused) \(video.id)") : ()
        VStack(alignment: .leading, spacing: 0) {
            RemoteImage(urls: video.pictures, thumbWidth: width)   // L5: decoded at the tile width (1x, the A8 TV is 1080p)
                .frame(width: width, height: width * 9 / 16)
                .overlay(alignment: .bottomTrailing) {
                    if video.isLive == true {   // gapL: YouTube's red LIVE badge
                        Text("LIVE").font(.system(size: 19, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(red: 0.8, green: 0, blue: 0)))
                            .padding(.trailing, 10).padding(.bottom, progress == nil ? 10 : 16)
                    } else if let d = video.duration, !d.isEmpty {
                        Text(d).font(.system(size: 19, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.black.opacity(0.78)))
                            .padding(.trailing, 10).padding(.bottom, progress == nil ? 10 : 16)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let progress {
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.white.opacity(0.35))
                            GeometryReader { g in
                                Rectangle().fill(Color(red: 1, green: 0.16, blue: 0.16))
                                    .frame(width: g.size.width * min(1, max(0.03, progress)))
                            }
                        }
                        .frame(height: 5)
                    }
                }
                .focusFrame(focused)
            // L5: as on YouTube's TV app: a two-line semibold title, then the channel and
            // "views • age" each on their own grey line.
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white.opacity(focused ? 1 : 0.92))
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                    .padding(.bottom, 4)
                if !video.channel.isEmpty {
                    Text(video.channel)
                        .font(.system(size: 23))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
                Text(detailLine)
                    .font(.system(size: 23))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
            .padding(.top, 20)
        }
        .frame(width: width, alignment: .leading)
        .onChange(of: focused) { _, now in
            if now { AutoTest.trace("focus on card \(video.id)") }
            if now { showBackdrop(video) }
            if now { AutoTest.trace("backdrop set for \(video.id)") }
            if now { Prefetch.earlyYtcfg(video.id) }   // fix70 -earlyytcfg
        }
        .onChange(of: pressed) { _, down in
            // fix69 -pressdown: the lookup starts as the button goes down, not on release.
            if down, video.isShort != true { Prefetch.pressDown(video.id) }
        }
        .task(id: focused) {
            // Resting on a video for a moment starts getting it ready.
            guard focused else { return }
            AutoTest.trace("rest started on \(video.id)")
            try? await Task.sleep(nanoseconds: Prefetch.rest)
            guard !Task.isCancelled else { return }
            Prefetch.warm(video.id, focused: true)
            // A longer rest also buffers its player, so the press only shows it.
            try? await Task.sleep(nanoseconds: Prefetch.prepareDelay)
            if !Task.isCancelled { Prefetch.prepareNow(video.id) }
        }
    }

    /// L5: the second grey line: "1.1K views • 20 minutes ago" from YouTube, or the upload age.
    private var detailLine: String {
        if let d = video.detail, !d.isEmpty { return d }
        if let p = video.published { return RelativeDateTimeFormatter().localizedString(for: p, relativeTo: Date()) }
        return " "
    }
}

/// gap11: a press on a video tile: Shorts open in the vertical Shorts player with the
/// list's other Shorts after them; everything else in the video player.
@MainActor
func pressVideo(_ v: VideoItem, in list: [VideoItem]) {
    UpNext.clear()   // gap9: not from a playlist page
    if v.isShort == true {
        Playback.shared?.playShorts(list.filter { $0.isShort == true }, from: v)
    } else {
        Playback.shared?.play(v)
    }
}

/// A horizontal shelf of videos, like the rows on the official app's home screen.
struct VideoShelf: View {
    let title: String
    let videos: [VideoItem]
    @EnvironmentObject private var library: Library

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            RowTitle(text: title)
            ScrollView(.horizontal) {
                LazyHStack(spacing: VideoCard.gap) {   // L5
                    ForEach(videos) { v in
                        Button { pressVideo(v, in: videos) } label: {
                            VideoCard(video: v, progress: fraction(v))
                        }
                        .buttonStyle(.tvCard)
                        .videoMenu(v)   // gap6
                    }
                }
                .padding(.vertical, 34)
            }
            .scrollClipDisabled()
        }
    }

    private func fraction(_ v: VideoItem) -> Double? {
        guard let p = library.progress[v.id], p.duration > 0 else { return nil }
        return p.seconds / p.duration
    }
}

/// A grid of videos for search results and channel pages.
struct VideoGrid: View {
    let videos: [VideoItem]
    private let columns = Array(repeating: GridItem(.fixed(VideoCard.width), spacing: VideoCard.gap, alignment: .leading), count: 3)   // L5: 3 of the wider tiles fit

    var body: some View {
        LazyVGrid(columns: columns, spacing: 56) {
            ForEach(videos) { v in
                Button { pressVideo(v, in: videos) } label: { VideoCard(video: v) }
                    .buttonStyle(.tvCard)
                    .videoMenu(v)   // gap6
            }
        }
    }
}

struct ChannelBadge: View {
    let channel: Channel
    @Environment(\.isFocused) private var focused

    var body: some View {
        VStack(spacing: 16) {
            RemoteImage(urls: channel.avatar.map { [$0] } ?? [], aspect: 1)
                .frame(width: 136, height: 136)
                .overlay {
                    if channel.avatar == nil {
                        Text(String(channel.name.prefix(1))).font(.system(size: 52, weight: .semibold)).foregroundStyle(.white)
                    }
                }
                .focusFrame(focused, corner: 68)
            Text(channel.name)
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(.white.opacity(focused ? 1 : 0.7))
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.center)
                .frame(width: 200)
        }
        .padding(.vertical, 12)
    }
}
