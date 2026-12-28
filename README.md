# ClearTube

A YouTube app for Apple TV (tvOS 17 and later), written in Swift and SwiftUI. It is built to work like YouTube on a TV: press a video, it plays, with no ads. It runs on the Apple TV itself, with no computer or server needed while you watch. A Twitch section is included, but it is less finished.

> **Status: work in progress.** This version builds for the Apple TV simulator and for real Apple TV hardware (unsigned). It has only been run in the simulator so far, not on a real Apple TV.

## Features

**Playback**
- Plays YouTube videos in the system player at up to 1080p, using the copy of each video that YouTube sends without ads
- Gets a video ready while you rest on it, so it starts quickly when pressed
- Up next and autoplay
- Captions, playback speed and quality choices
- Description, Up next and comments in the swipe-down panel
- Shorts player: down for the next Short, up for the previous one
- Live streams (not fully tested yet)

**Browsing**
- Home, Subscriptions, Library and channel pages, with a side menu
- Search with suggestions
- Continue watching

**Your account (optional)**
- Sign in with a code on your phone or computer. The app never sees your password.
- Shows your own Home feed, subscriptions, playlists, history, Watch later and Liked videos
- Like, subscribe and save to Watch later (can be turned off in Settings)
- Watch history reporting to YouTube (off by default)

**Twitch**
- Follow channels by name, see what's live, and watch live streams

## What I want to improve

- Install it on a real Apple TV and measure it there. All timings so far are from the simulator.
- Fix a freeze of 1 to 2 seconds that can happen when moving down past the Shorts row in search results
- Make videos start faster when pressed straight away, without resting on them first
- Finish testing live streams, autoplay, Shorts and recovery after a network drop
- Compare the layout with YouTube's own TV app and close the gaps
- Finish the Twitch section. Ads during a stream are not reliably handled yet.
- Build and test the changes waiting in `later-changes.patch` (see below)

## Build it

You need a Mac with Xcode. It was last built with Xcode 27.2 (tvOS 27.2 SDK); other versions are untested.

1. Open `ClearTube.xcodeproj`.
2. To try it in the simulator, choose an Apple TV simulator and press Run.
3. To put it on an Apple TV, select the ClearTube target, open **Signing & Capabilities**, choose your own team, and change the bundle identifier from `com.example.cleartube` to one of your own.
4. Pair the Apple TV with Xcode, select it and press Run.

With a free Apple ID, apps stop opening after 7 days and need to be installed again.

## What's in here

| Path | What it is |
|---|---|
| `ClearTube/` | The app |
| `ClearTube.xcodeproj` | The Xcode project |
| `Packages/YouTubeKit/` | A modified copy of YouTubeKit, which finds the video streams |
| `Package.swift` | Only for checking that the code compiles on a Mac. Not needed to build the app. |
| `make_icons.py` | Draws the app icon |
| `later-changes.patch` | Newer changes that have only been syntax-checked and partly tested offline, never compiled into the app: a safer sign-in refresh, clearer bot-check errors, resuming at the exact spot if you come back within an hour, and test tools. Apply with `patch -p1 < later-changes.patch`. |

## Licence

ClearTube is open source under the [MIT License](LICENSE). Code by other people keeps its own licence: see [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

## Please note

ClearTube is an independent personal project. It is not made or approved by YouTube, Google, Twitch or Apple, whose names belong to them. It uses interfaces that YouTube and Twitch do not offer for this purpose, so it can stop working at any time, and using it may break their terms of service. An account used with it could be limited.
