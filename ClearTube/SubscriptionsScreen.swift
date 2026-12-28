import SwiftUI

struct SubscriptionsScreen: View {
    @EnvironmentObject private var library: Library
    private let columns = [GridItem(.adaptive(minimum: 230), spacing: 40)]

    var body: some View {
        NavigationStack {
            ScrollView {
                if library.subscriptions.isEmpty {
                    Text("No subscriptions yet. Find a channel in Search and choose Subscribe.")
                        .foregroundStyle(.secondary).padding(60)
                }
                LazyVGrid(columns: columns, spacing: 40) {
                    ForEach(library.subscriptions) { c in
                        NavigationLink(value: c) { ChannelBadge(channel: c) }
                            .buttonStyle(.tvCard)
                    }
                }
                .padding(60)
            }
            .navigationDestination(for: Channel.self) { ChannelScreen(channel: $0) }
        }
    }
}
