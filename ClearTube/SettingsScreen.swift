import SwiftUI

struct SettingsScreen: View {
    @EnvironmentObject private var library: Library
    @AppStorage(Prefetch.levelKey) private var prefetchLevel = Prefetch.Level.balanced.rawValue
    @AppStorage(WatchHistory.key) private var reportHistory = false
    @AppStorage(UpNext.autoplayKey) private var autoplay = true   // gap9
    @AppStorage(Captions.key) private var captions = false   // gap15
    @AppStorage(AccountActions.writesKey) private var accountWrites = true   // gap5b-r4: default on
    @EnvironmentObject private var account: Account
    @State private var confirmReset = false
    @State private var signingIn = false

    var body: some View {
        NavigationStack {
            Form {
                Section("YouTube account") {
                    if account.isSignedIn {
                        LabeledContent("Status", value: "Signed in")
                        Toggle("Send likes, subscriptions and Watch later to my YouTube account", isOn: $accountWrites)   // gap5b
                        Button("Sign out", role: .destructive) { account.signOut() }
                    } else {
                        if let notice = account.notice {   // gap10
                            Text("You've been signed out. \(notice)").foregroundStyle(.orange)
                        }
                        Button(account.notice == nil ? "Sign in for your home feed, subscriptions and history" : "Sign in again") { signingIn = true }
                        Text("Optional. You approve a code on your phone; ClearTube never sees your password. ClearTube is not an official YouTube app, so Google could limit an account that uses it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Picker("Highest quality", selection: $library.maxHeight) {
                        Text("1080p").tag(1080)
                        Text("720p").tag(720)
                        Text("480p").tag(480)
                    }
                    Toggle("Autoplay the next video", isOn: $autoplay)   // gap9
                    Toggle("Captions on when a video has them", isOn: $captions)   // gap15
                    Picker("Get videos ready", selection: $prefetchLevel) {
                        ForEach(Prefetch.Level.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    if account.isSignedIn {
                        Toggle("Add videos I watch to my YouTube history", isOn: $reportHistory)
                    }
                } header: {
                    Text("Playback")
                } footer: {
                    Text("While you rest on a video, ClearTube asks YouTube for it so it starts at once. Gentlest asks least often, Fastest starts quickest.")
                }
                Section("About") {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")
                    Text("Plays YouTube directly on this Apple TV with no ads. ClearTube uses the copy of each video that YouTube sends without an ad; if YouTube only offers a copy held for an ad, the video starts once YouTube releases it, and the ad is never shown. Nothing leaves this Apple TV except requests to YouTube. If you sign in, your account is used only to load your feeds; videos still play signed out.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Button("Remove subscriptions and history", role: .destructive) { confirmReset = true }
                }
            }
            .fullScreenCover(isPresented: $signingIn) { SignInScreen() }
            .confirmationDialog("Remove all subscriptions and watch history from this Apple TV?",
                                isPresented: $confirmReset) {
                Button("Remove", role: .destructive) { library.forgetEverything() }
            }
        }
    }
}
