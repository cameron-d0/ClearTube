import SwiftUI
#if canImport(UIKit)
import CoreImage
import CoreImage.CIFilterBuiltins
#endif

/// ClearTube's TV look: dark background, a slim icon rail on the left that opens
/// out when you move onto it, and thumbnails that grow with a white outline when
/// highlighted. Laid out the way people expect a video app on a TV to work.
enum TVStyle {
    static let background = Color(red: 0.06, green: 0.06, blue: 0.07)
    static let railCollapsed: CGFloat = 130
    static let railExpanded: CGFloat = 430   // L2: best estimate, ~430 pt measured from May 2026 Google TV photos (not an Apple TV photo)
    static let accent = Color(red: 0.13, green: 0.62, blue: 0.75)   // ClearTube teal
}

// MARK: Backdrop

/// The highlighted video's picture, shown large and soft behind the page.
@MainActor
final class Backdrop: ObservableObject {
    @Published var video: VideoItem?
}

private struct BackdropKey: EnvironmentKey {
    static let defaultValue: (VideoItem) -> Void = { _ in }
}

extension EnvironmentValues {
    /// Cards call this when they're highlighted.
    var showBackdrop: (VideoItem) -> Void {
        get { self[BackdropKey.self] }
        set { self[BackdropKey.self] = newValue }
    }
}

private struct BackdropView: View {
    @ObservedObject var backdrop: Backdrop
    var body: some View {
        let _ = AutoTest.trace("backdrop body for \(backdrop.video?.id ?? "none")")
        ZStack(alignment: .topTrailing) {
            TVStyle.background
            if let v = backdrop.video {
                // fix57: a small picture blurred once off the main thread (BackdropBlur),
                // not a live blur of radius 50 on 1300x731 (main blocked 2.1 s per move).
                BackdropPicture(video: v)
                    .frame(width: 1300, height: 731)
                    .opacity(0.32)
                    .mask(
                        LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                    )
                    .mask(
                        LinearGradient(colors: [.black.opacity(0), .black], startPoint: .leading, endPoint: .center)
                    )
                    .id(v.id)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.45), value: backdrop.video?.id)
        .ignoresSafeArea()
    }
}

// MARK: App-wide overlays (gap6)

/// gap6: a channel opened from a long-press menu or the player, over everything,
/// and short confirmations ("Saved to Watch later"). One shared object, watched only
/// by OverlayHost, so a toast doesn't re-render the pages.
@MainActor
final class Overlays: ObservableObject {
    static let shared = Overlays()
    @Published var channel: Channel?
    @Published private(set) var toast: String?

    func show(_ text: String) {
        toast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            MainActor.assumeIsolated { if self?.toast == text { self?.toast = nil } }
        }
    }

    /// From inside the player: close it first, then open the channel once the player has gone.
    func openChannelFromPlayer(_ c: Channel) {
        Playback.shared?.current = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            MainActor.assumeIsolated { self?.channel = c }
        }
    }
}

/// gap6: the channel layer and the toast, over the rail and page. A layer, not a
/// full-screen cover, so a video pressed on the channel can still open the player
/// cover (SwiftUI shows one presentation at a time).
struct OverlayHost: View {
    @ObservedObject var overlays: Overlays
    var body: some View {
        ZStack(alignment: .top) {
            Color.clear.allowsHitTesting(false)
            if let c = overlays.channel {
                NavigationStack { ChannelScreen(channel: c) }
                    .background(TVStyle.background.ignoresSafeArea())
                    .focusSection()
                    .onExitCommand { overlays.channel = nil }   // Back closes the channel
                    .id(c.id)
                    .transition(.opacity)
            }
            if let t = overlays.toast {
                Text(t)
                    .font(.system(size: 28, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 36).padding(.vertical, 18)
                    .background(Capsule().fill(Color(white: 0.16)))
                    .shadow(color: .black.opacity(0.5), radius: 20)
                    .padding(.top, 50)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.25), value: overlays.toast)
        .animation(.easeOut(duration: 0.2), value: overlays.channel?.id)
    }
}

/// gap6: watches Overlays so RailRoot doesn't: a toast or channel re-renders only this,
/// not the rail and its pages. Disables everything under an open channel layer.
struct OverlayGate<Content: View>: View {
    let content: Content
    @ObservedObject private var overlays = Overlays.shared
    var body: some View {
        content
            .disabled(overlays.channel != nil)   // nothing under the channel layer takes focus
            .overlay(OverlayHost(overlays: overlays))
    }
}

/// gap6: the long-press menu on a video tile: Go to channel, Save to Watch later.
struct VideoMenu: ViewModifier {
    let video: VideoItem
    /// Signed in, or the channel is known: otherwise there'd be nothing in the menu.
    private var hasItems: Bool {
        (video.channelID?.hasPrefix("UC") ?? false) || (Account.shared?.isSignedIn == true && AccountActions.writesOn)   // gap5b
    }

    @ViewBuilder func body(content: Content) -> some View {
        if !hasItems { content } else { menu(content) }
    }

    private func menu(_ content: Content) -> some View {
        content.contextMenu {
            if let id = video.channelID, id.hasPrefix("UC") {
                Button { Overlays.shared.channel = Channel(id: id, name: video.channel.isEmpty ? "Channel" : video.channel) } label: {
                    Label("Go to channel", systemImage: "person.crop.square")
                }
            }
            if Account.shared?.isSignedIn == true, AccountActions.writesOn {   // gap5b
                Button {
                    Task { @MainActor in
                        do {
                            guard let token = try await Account.shared?.accessToken() else { return }
                            try await AccountActions.watchLater(video.id, true, token: token)
                            Overlays.shared.show("Saved to Watch later")
                        } catch {
                            Overlays.shared.show("Couldn't save to Watch later")
                        }
                    }
                } label: { Label("Save to Watch later", systemImage: "clock") }
            }
        }
    }
}

extension View {
    func videoMenu(_ video: VideoItem) -> some View { modifier(VideoMenu(video: video)) }
}

// MARK: Page state from the rail

/// gap3: what the rail tells a page: whether it's the one showing, and a count that
/// goes up each time you press its rail item while already on it (refresh, as on YouTube).
struct RailPageState: Equatable {
    var shown = true
    var reselected = 0
}

private struct RailPageKey: EnvironmentKey {
    static let defaultValue = RailPageState()
}

extension EnvironmentValues {
    var railPage: RailPageState {
        get { self[RailPageKey.self] }
        set { self[RailPageKey.self] = newValue }
    }
}

// MARK: Left rail

enum RailItem: String, CaseIterable, Identifiable {
    case search, home, subscriptions, library, twitch, settings
    /// L8 v2: up to 8 places for YouTube's own sidebar entries (channel shortcuts, topic pages)
    /// with -guiderail. Plain cases, no payload, so the focus value stays the same cheap enum;
    /// what each one shows is looked up in Guide.slots, filled once when the rail is built.
    case guide1, guide2, guide3, guide4, guide5, guide6, guide7, guide8
    var id: String { rawValue }

    var label: String {
        switch self {
        case .search: return "Search"
        case .home: return "Home"
        case .subscriptions: return "Subscriptions"
        case .library: return "Library"
        case .twitch: return "Twitch"
        case .settings: return "Settings"
        default: return Guide.slots[self]?.entry.title ?? ""
        }
    }

    /// L8 v2: a channel shortcut shows the channel's picture instead of an icon.
    var avatar: URL? {
        guard let s = Guide.slots[self], s.isChannel else { return nil }
        return s.entry.thumbnail
    }

    /// L1: drawn at the bottom of the rail, below a gap (YouTube's TV sidebar: Settings).
    var pinnedBottom: Bool { self == .settings }

    /// L2: YouTube's open sidebar has thin lines between its groups: Search and Home; your
    /// channels, Subscriptions and Library; then the topic pages (our Twitch sits there).
    var group: Int {
        switch self {
        case .search, .home: return 0
        case .subscriptions, .library: return 1
        case .twitch: return 2
        case .settings: return 3
        default: return Guide.slots[self]?.isChannel == true ? 1 : 2
        }
    }

    var icon: String {
        switch self {
        // L2: outline icons, as in YouTube's TV sidebar.
        case .search: return "magnifyingglass"
        case .home: return "house"
        case .subscriptions: return "play.square.stack"
        case .library: return "play.rectangle.on.rectangle"
        case .twitch: return "play.tv"
        case .settings: return "gearshape"
        default: return GuideEntry.symbol(for: Guide.slots[self]?.entry.iconType)
        }
    }
}

/// The whole screen: rail plus the selected page. Pages stay alive once opened
/// (except Twitch and Settings), so going back to one keeps your place, as on the official app.
struct RailRoot<Page: View>: View {
    let items: [RailItem]
    @ViewBuilder let page: (RailItem) -> Page
    @State private var selected: RailItem = .home
    @State private var opened: Set<RailItem> = [.home]
    @State private var reselected: [RailItem: Int] = [:]   // gap3
    @FocusState private var railFocus: RailItem?
    @State private var pendingSwitch: Task<Void, Never>?
    @StateObject private var backdrop = Backdrop()

    private var expanded: Bool { railFocus != nil }

    var body: some View {
        OverlayGate(content: ZStack(alignment: .leading) {
            ZStack {
                ForEach(items) { item in
                    if opened.contains(item) {
                        page(item)
                            .opacity(selected == item ? 1 : 0)
                            .disabled(selected != item)
                            .environment(\.railPage, RailPageState(shown: selected == item, reselected: reselected[item] ?? 0))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .focusSection()   // Right from anywhere on the rail lands in the page
            .padding(.leading, TVStyle.railCollapsed)
            // L3: the open rail slides the page right, as YouTube's TV sidebar does ("your current tab
            // slides off the right"). An offset only moves the drawn page; the old animated padding
            // re-laid-out every visible row on the focus move onto the rail.
            .offset(x: expanded ? TVStyle.railExpanded - TVStyle.railCollapsed : 0)
            .animation(.easeOut(duration: 0.18), value: expanded)
            .onExitCommand { railFocus = selected }   // Back from a page goes to the rail

            rail
        })   // gap6
        .background(BackdropView(backdrop: backdrop))
        .environment(\.showBackdrop, { [backdrop] v in backdrop.video = v })
        .environment(\.openRailItem, { item in if items.contains(item) { select(item) } })   // L6
        .preferredColorScheme(.dark)
    }

    private var rail: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 18) {
                LogoMark()
                if expanded {
                    Text("ClearTube").font(.system(size: 32, weight: .bold, design: .rounded)).foregroundStyle(.white)
                        .transition(.opacity)
                }
            }
            .padding(.leading, 30)
            .padding(.bottom, 44)
            // L1: YouTube's TV sidebar keeps Settings at the bottom, apart from the pages.
            ForEach(items.filter { !$0.pinnedBottom }) { item in
                if expanded, let i = items.firstIndex(of: item), i > 0, items[i - 1].group != item.group {
                    Rectangle().fill(.white.opacity(0.18)).frame(width: TVStyle.railExpanded - 72, height: 2)
                        .padding(.leading, 14).padding(.vertical, 12)
                        .transition(.opacity)
                }
                railButton(item)
            }
            Spacer()
            ForEach(items.filter(\.pinnedBottom)) { railButton($0) }
        }
        .padding(.top, 70)
        .padding(.bottom, 60)
        .padding(.horizontal, 16)
        .frame(width: expanded ? TVStyle.railExpanded : TVStyle.railCollapsed, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(
            ZStack {
                if expanded {
                    Rectangle().fill(Color(white: 0.09))
                        .shadow(color: .black.opacity(0.6), radius: 40, x: 20)
                } else {
                    // Rows slide under the closed menu and fade out behind it.
                    LinearGradient(stops: [.init(color: TVStyle.background, location: 0), .init(color: TVStyle.background, location: 0.7),
                                           .init(color: TVStyle.background.opacity(0), location: 1)],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: TVStyle.railCollapsed + 70)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .ignoresSafeArea()
        )
        .focusSection()
        .defaultFocus($railFocus, .home)
        .animation(.easeOut(duration: 0.18), value: expanded)
        .onChange(of: railFocus) { old, item in
            // Entering the rail always lands on the page you're on.
            if old == nil, let item, item != selected {
                railFocus = selected
                return
            }
            // Resting on an item for a moment opens it; passing over it doesn't.
            pendingSwitch?.cancel()
            guard let item, item != selected else { return }
            pendingSwitch = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 600_000_000)
                if !Task.isCancelled, railFocus == item { select(item) }
            }
        }
    }

    private func railButton(_ item: RailItem) -> some View {
        Button { select(item) } label: {
            RailLabel(item: item, selected: selected == item, expanded: expanded)
        }
        .buttonStyle(RailButtonStyle())
        .focused($railFocus, equals: item)
    }

    private func select(_ item: RailItem) {
        pendingSwitch?.cancel()
        if item == selected { reselected[item, default: 0] += 1 }   // gap3: pressed again: the page refreshes
        // gap13: pages you've visited stay alive, so Search keeps its query and results and
        // Library and Subscriptions keep their place. Twitch and Settings are rebuilt each
        // time (Twitch's Live now list should be fresh, and both are cheap to rebuild).
        opened = opened.filter { $0 != .twitch && $0 != .settings }
        opened.insert(item)
        opened.insert(.home)
        selected = item
    }
}

/// ClearTube's mark: a teal rounded square with a play sign.
struct LogoMark: View {
    var size: CGFloat = 46
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(LinearGradient(colors: [TVStyle.accent, Color(red: 0.07, green: 0.42, blue: 0.62)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay(Image(systemName: "play.fill").font(.system(size: size * 0.42, weight: .bold)).foregroundStyle(.white).offset(x: size * 0.03))
    }
}

private struct RailLabel: View {
    let item: RailItem
    let selected: Bool
    let expanded: Bool
    @Environment(\.isFocused) private var focused

    var body: some View {
        HStack(spacing: 24) {
            if let avatar = item.avatar {   // L8 v2: channel shortcut
                RemoteImage(urls: [avatar], aspect: 1, thumbWidth: 64)
                    .frame(width: 44, height: 44)
                    .clipShape(Circle())
            } else {
                Image(systemName: item.icon)
                    .font(.system(size: 28, weight: .regular))
                    .symbolRenderingMode(.monochrome)
                    .frame(width: 44, height: 44)
            }
            if expanded {
                Text(item.label).font(.system(size: 29, weight: .medium)).lineLimit(1)
                    .transition(.opacity.combined(with: .move(edge: .leading)))
            }
        }
        // L2: YouTube's open sidebar shows every label in white; only the focused one is a light pill.
        .foregroundStyle(focused ? .black : (selected || expanded ? .white : .white.opacity(0.6)))
        .padding(.vertical, 14)
        .padding(.horizontal, 30)
        .frame(width: expanded ? TVStyle.railExpanded - 40 : 98, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(focused ? Color.white : (selected ? Color.white.opacity(0.1) : .clear))
        )
        .scaleEffect(focused ? 1.04 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: focused)
    }
}

private struct RailButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
    }
}

// MARK: Cards

/// Buttons for cards: no system effect; each card draws its own focus look
/// (the picture grows and gets a white outline, the text stays put).
struct TVCardStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .environment(\.cardPressed, configuration.isPressed)   // fix69: VideoCard sees the press go down
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// fix69: true while the select button is held down on a card (TVCardStyle sets it).
private struct CardPressedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var cardPressed: Bool {
        get { self[CardPressedKey.self] }
        set { self[CardPressedKey.self] = newValue }
    }
}

/// The focus look shared by every card picture.
struct FocusFrame: ViewModifier {
    /// fix57 -lightfocus (A/B): a shadow drawn once into a stretchable picture instead
    /// of a live 28 px shadow animated on every focus move (main blocked 2.3 s).
    /// fix71: on by default (arm B: 0 main-thread blocks in 3 landings, arm A: 3 of 6);
    /// -heavyfocus brings back the live shadow for A/B runs.
    private static let light = !CommandLine.arguments.contains("-heavyfocus")
    let focused: Bool
    var corner: CGFloat = 16
    func body(content: Content) -> some View {
        let _ = focused ? AutoTest.trace("focus frame body (focused)\(Self.light ? " light" : "")") : ()
        content
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(.white, lineWidth: focused ? 4 : 0)
            }
            .background {
                if Self.light, focused, corner <= 20 { FocusShadow.view.offset(y: 16).opacity(0.55) }
            }
            .scaleEffect(focused ? 1.1 : 1, anchor: .center)
            .shadow(color: .black.opacity(focused && !Self.light ? 0.55 : 0), radius: focused && !Self.light ? 28 : 0, y: focused && !Self.light ? 16 : 0)
            .zIndex(focused ? 1 : 0)
            .animation(.spring(response: 0.28, dampingFraction: 0.82), value: focused)
    }
}

extension View {
    func focusFrame(_ focused: Bool, corner: CGFloat = 16) -> some View { modifier(FocusFrame(focused: focused, corner: corner)) }
}

extension ButtonStyle where Self == TVCardStyle {
    static var tvCard: TVCardStyle { TVCardStyle() }
}

/// A row heading in the TV style.
struct RowTitle: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 31, weight: .bold)).foregroundStyle(.white.opacity(0.92))
            .padding(.bottom, 2)
    }
}

// MARK: Pictures

/// Thumbnails that load once, stay in memory, fade in, and fall back to the next
/// source if one is missing. Scrolling back never flashes a placeholder.
#if canImport(UIKit)
struct RemoteImage: View {
    let urls: [URL]
    var aspect: CGFloat = 16 / 9
    /// fix57: decode to about this width (cards), not the full 1280 px picture.
    var thumbWidth: CGFloat? = nil
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Rectangle().fill(Color.white.opacity(0.06))
            if let image {
                Image(uiImage: image).resizable().aspectRatio(aspect, contentMode: .fill)
                    .transition(.opacity)
            }
        }
        .task(id: urls.first) {
            if let cached = urls.lazy.compactMap({ ImageStore.cached($0, thumbWidth: thumbWidth) }).first { image = cached; return }
            for url in urls {
                if let loaded = await ImageStore.load(url, thumbWidth: thumbWidth) {
                    AutoTest.trace("picture ready \(url.lastPathComponent) \(Int(loaded.size.width))x\(Int(loaded.size.height))")
                    withAnimation(.easeOut(duration: 0.2)) { image = loaded }
                    return
                }
            }
        }
    }
}

enum ImageStore {
    /// -a8caps (A/B on the Apple TV HD, 2 GB): a byte budget as well as a count.
    /// A 1280x720 picture is about 3.7 MB once drawn, so 400 could reach 1.4 GB.
    static let a8caps = CommandLine.arguments.contains("-a8caps")
    private static let memory: NSCache<NSURL, UIImage> = {
        let c = NSCache<NSURL, UIImage>()
        c.countLimit = 400
        if a8caps { c.totalCostLimit = 120 * 1024 * 1024 }
        return c
    }()

    /// A picture decoded to a smaller width is cached under its own key.
    private static func key(_ url: URL, _ width: CGFloat?) -> NSURL {
        guard let width else { return url as NSURL }
        return (URL(string: url.absoluteString + "#w\(Int(width))") ?? url) as NSURL
    }

    static func cached(_ url: URL, thumbWidth: CGFloat? = nil) -> UIImage? { memory.object(forKey: key(url, thumbWidth)) }

    static func load(_ url: URL, thumbWidth: CGFloat? = nil) async -> UIImage? {
        if let hit = cached(url, thumbWidth: thumbWidth) { return hit }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let raw = UIImage(data: data),
              raw.size.width > 130 else { return nil }   // YouTube's "no picture" stand-in is 120 px wide
        // fix46: decode now, off the main thread. Left lazy, each picture was decoded on
        // the main thread when first drawn (main blocked 2.1 s opening search results).
        let image: UIImage
        if let w = thumbWidth, raw.size.width > w {
            // fix57: decoded straight to the shown size, off the main thread.
            let size = CGSize(width: w, height: (w * raw.size.height / raw.size.width).rounded())
            image = await raw.byPreparingThumbnail(ofSize: size) ?? raw
        } else {
            image = await raw.byPreparingForDisplay() ?? raw
        }
        let pixels = Int(image.size.width * image.scale) * Int(image.size.height * image.scale)
        memory.setObject(image, forKey: key(url, thumbWidth), cost: pixels * 4)
        return image
    }
}
/// fix57: the backdrop picture, blurred once per video off the main thread and cached.
enum BackdropBlur {
    private static let cache = NSCache<NSString, UIImage>()
    static func cached(_ id: String) -> UIImage? { cache.object(forKey: id as NSString) }
    static func image(for video: VideoItem) async -> UIImage? {
        if let hit = cached(video.id) { return hit }
        for url in video.pictures {
            guard let small = await ImageStore.load(url, thumbWidth: 320) else { continue }
            let started = Date()
            let blurred = await Task.detached(priority: .userInitiated) { render(small) }.value
            AutoTest.trace("backdrop blurred for \(video.id) off main in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            if let blurred { cache.setObject(blurred, forKey: video.id as NSString) }
            return blurred ?? small
        }
        return nil
    }
    /// Gaussian blur 12.5 px on the 320 px picture (the old 50 px on 1300 px, scaled).
    nonisolated private static func render(_ image: UIImage) -> UIImage? {
        guard let input = CIImage(image: image) else { return nil }
        let filter = CIFilter.gaussianBlur()
        filter.inputImage = input.clampedToExtent()
        filter.radius = 12.5
        guard let output = filter.outputImage?.cropped(to: input.extent),
              let cg = CIContext().createCGImage(output, from: input.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

struct BackdropPicture: View {
    let video: VideoItem
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(16 / 9, contentMode: .fill)
                    .transition(.opacity)
            }
        }
        .task(id: video.id) {
            if let hit = BackdropBlur.cached(video.id) { image = hit; return }
            let made = await BackdropBlur.image(for: video)
            withAnimation(.easeOut(duration: 0.3)) { image = made }
        }
    }
}

/// fix57 -lightfocus: a soft rounded shadow drawn once, stretched to each card.
enum FocusShadow {
    @MainActor static let image: UIImage = {
        let size = CGSize(width: 200, height: 200)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let c = ctx.cgContext
            c.setShadow(offset: .zero, blur: 28, color: UIColor.black.cgColor)
            UIColor.black.setFill()
            UIBezierPath(roundedRect: CGRect(x: 50, y: 50, width: 100, height: 100), cornerRadius: 16).fill()
        }
    }()
    @MainActor static var view: some View {
        Image(uiImage: image)
            .resizable(capInsets: EdgeInsets(top: 66, leading: 66, bottom: 66, trailing: 66))
            .padding(-50)
    }
}
#else
enum FocusShadow { static var view: some View { Color.clear } }
struct BackdropPicture: View {   // macOS compile-check stand-in
    let video: VideoItem
    var body: some View { RemoteImage(urls: video.pictures).blur(radius: 50) }
}
struct RemoteImage: View {   // macOS compile-check stand-in
    let urls: [URL]
    var aspect: CGFloat = 16 / 9
    var body: some View {
        AsyncImage(url: urls.first) { $0.resizable().aspectRatio(aspect, contentMode: .fill) } placeholder: { Color.gray.opacity(0.1) }
    }
}
#endif
