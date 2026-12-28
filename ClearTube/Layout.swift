import SwiftUI

// L6: pieces of YouTube's TV layout that aren't the rail itself.

private struct OpenRailItemKey: EnvironmentKey {
    static let defaultValue: (RailItem) -> Void = { _ in }
}

extension EnvironmentValues {
    /// Opens a rail page from inside a page (Home's search bar opens Search). Set by RailRoot.
    var openRailItem: (RailItem) -> Void {
        get { self[OpenRailItemKey.self] }
        set { self[OpenRailItemKey.self] = newValue }
    }
}

// MARK: L5b tile width per row

private struct CardWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = VideoCard.width
}

extension EnvironmentValues {
    /// L5b: how wide a VideoCard draws. YouTube's TV Home shows its first row ("Recommended")
    /// larger, about 690 pt (2025 and 2026 photos: 660 to 717), and the other rows at about 520.
    var cardWidth: CGFloat {
        get { self[CardWidthKey.self] }
        set { self[CardWidthKey.self] = newValue }
    }
}

extension VideoCard {
    static let featuredWidth: CGFloat = 690
}

// MARK: L9 grid columns per page

private struct GridColumnsKey: EnvironmentKey {
    static let defaultValue = 3
}

extension EnvironmentValues {
    /// L9: how many tiles a grid page puts in a row. 3 on a full page (3 x 520 + 2 x 36 = 1632 pt);
    /// 2 beside the Subscriptions channel column, where 3 would run about 300 pt off the screen.
    var gridColumns: Int {
        get { self[GridColumnsKey.self] }
        set { self[GridColumnsKey.self] = newValue }
    }
}

/// The rounded "Search" bar at the top of YouTube's TV Home (2026 photos: about 725 x 75 pt,
/// grey, left-aligned with the rows). A press opens the Search page; no request of its own.
struct HomeSearchBar: View {
    @Environment(\.openRailItem) private var openRailItem

    var body: some View {
        Button { openRailItem(.search) } label: { HomeSearchBarLabel() }
            .buttonStyle(.tvCard)
            .padding(.bottom, 12)
    }
}

private struct HomeSearchBarLabel: View {
    @Environment(\.isFocused) private var focused
    var body: some View {
        HStack(spacing: 18) {
            Image(systemName: "magnifyingglass").font(.system(size: 28, weight: .regular))
            Text("Search").font(.system(size: 29, weight: .medium))
            Spacer(minLength: 0)
        }
        .foregroundStyle(focused ? .black : .white.opacity(0.75))
        .padding(.horizontal, 30)
        .frame(width: 725, height: 72)
        .background(Capsule(style: .continuous).fill(focused ? Color.white : Color.white.opacity(0.12)))
        .animation(.easeOut(duration: 0.12), value: focused)
    }
}

// MARK: L7 Subscriptions

/// YouTube's TV Subscriptions page (2026 photos): a large title, a column of your channels on
/// the left ("All" first, each with its picture), and the videos on the right. "All" is the
/// usual FEsubscriptions feed; it stays loaded while you look at a channel, so coming back
/// costs nothing. A channel's videos load when you press it (one browse, a press, like any
/// page open), never on focus. The channel list comes from the same FEsubscriptions reply.
struct SubscriptionsSplit: View {
    @State private var channels: [TVFeed.ChannelTab] = []
    @State private var picked: TVFeed.ChannelTab?   // nil: All

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Subscriptions").font(.system(size: 46, weight: .bold)).foregroundStyle(.white)
                .padding(.leading, 64).padding(.top, 40)
            HStack(alignment: .top, spacing: 0) {
                if !channels.isEmpty { column }
                ZStack(alignment: .topLeading) {
                    FeedScreen(browseID: TVFeed.subscriptions,
                               onPage: { page in if !page.channels.isEmpty { channels = page.channels } },
                               showChannelStrip: false)
                        .opacity(picked == nil ? 1 : 0)
                        .disabled(picked != nil)
                    if let c = picked {
                        FeedScreen(browseID: c.browseID, params: c.params, showChannelStrip: false)
                            .id(c.id)   // a new channel gets a new page
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .environment(\.gridColumns, 2)   // L9: 2 x 520 + 36 + 64 = 1140 pt fits beside the 420 pt column
            }
        }
    }

    private var column: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                Button { pick(nil) } label: { ChannelRow(name: "All", avatar: nil, isAll: true, picked: picked == nil) }
                    .buttonStyle(RowPlainStyle())
                ForEach(channels) { c in
                    Button { pick(c) } label: { ChannelRow(name: c.name, avatar: c.avatar, isAll: false, picked: picked?.id == c.id) }
                        .buttonStyle(RowPlainStyle())
                }
            }
            .padding(.vertical, 20)
            .padding(.leading, 40)
        }
        .frame(width: 420)
        .scrollClipDisabled()
        .focusSection()
    }

    private func pick(_ c: TVFeed.ChannelTab?) {
        guard picked?.id != c?.id else { return }
        AutoTest.log("subscriptions: show \(c == nil ? "All" : "a channel")")
        picked = c
    }
}

private struct ChannelRow: View {
    let name: String
    let avatar: URL?
    let isAll: Bool
    let picked: Bool
    @Environment(\.isFocused) private var focused

    var body: some View {
        HStack(spacing: 20) {
            if isAll {
                Image(systemName: "list.bullet").font(.system(size: 26, weight: .regular)).frame(width: 52, height: 52)
            } else {
                RemoteImage(urls: avatar.map { [$0] } ?? [], aspect: 1, thumbWidth: 64)
                    .frame(width: 52, height: 52)
                    .clipShape(Circle())
                    .overlay { if avatar == nil { Text(String(name.prefix(1))).font(.system(size: 24, weight: .semibold)) } }
            }
            Text(name).font(.system(size: 27, weight: .medium)).lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(focused ? .black : .white)
        .padding(.horizontal, 18).padding(.vertical, 10)
        .frame(width: 360, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(focused ? Color.white : (picked ? Color.white.opacity(0.14) : .clear))
        )
    }
}

private struct RowPlainStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
    }
}
