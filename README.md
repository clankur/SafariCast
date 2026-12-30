# SafariCast

[![CI & Release](https://github.com/clankur/SafariCast/actions/workflows/ci.yml/badge.svg)](https://github.com/clankur/SafariCast/actions/workflows/ci.yml)

An open-source **iOS & iPadOS Safari Web Extension + Companion App** for detecting, ad-filtering, and casting web videos (`.m3u8` HLS, `.mp4`, `.webm`, subtitles) to **Chromecast** and **Google TV** devices.

SafariCast runs completely locally on your iPhone or iPad with zero external servers—combining a `MAIN`-world Safari stream sniffer, a uBlock-style ad & pop-under shield, a pure-Swift CastV2 TLS client, and a local HTTP/2 reverse proxy with 5-segment lookahead prefetching.

<p align="center">
  <img src="assets/screenshots/on-video-button.jpg" width="260" alt="1-Tap Floating Cast Button on Safari Video" />
  &nbsp;&nbsp;
  <img src="assets/screenshots/safari-popup.jpg" width="260" alt="Safari Extension Popup and TV Picker" />
  &nbsp;&nbsp;
  <img src="assets/screenshots/remote-app.jpg" width="260" alt="SafariCast Companion Remote App" />
</p>

---

## Features

### Safari Web Extension (`SafariCastExtension`)
- **1-Tap Floating Cast Button on Videos**: Floats a translucent **`Cast · <TV>`** pill in the top-left corner of webpage videos and embedded iframes—one tap straight to your TV with no Safari menu diving (auto-dims while watching and dismissible per page).
- **Generic Stream & Subtitle Sniffer**: Hooks `fetch`, `XMLHttpRequest`, `PerformanceObserver`, `<video>`/`<source>`/`<track>`, and client-side manifest decoding (`TextDecoder`, `atob`, `Blob`/`data:` URIs) across all frames.
- **Smart Video Ranking & Ad Filtering**: Parses HLS master & media playlists, collapses child variants under their master, demotes short pre-roll ads and decorative loops, excludes `/audio/`-only playlists from the video picker, and prioritizes actively playing media.
- **Separate A+V HLS Pairing & Ephemeral Token Caching**: Automatically pairs separate `#EXT-X-MEDIA:TYPE=AUDIO` renditions onto video playlists (synthesizing a clean A+V master) and inline-caches decrypted or short-lived JWT playlists so iCloud Private Relay IP mismatches and token expirations don't break casting.
- **Auto-Updating uBlock Origin Ad & Pop-up Shield**: Bundles 110 core `declarativeNetRequest` rules and silently fetches & compiles fresh **uBlock Origin** (`filters`, `badware`, `quick-fixes`) + **Peter Lowe** ad/tracking lists (up to ~4,600 rules) every 24 hours—with a per-site Shield toggle right in the popup, plus cosmetic CSS hiding, `window.open` pop-under blocking, and clickjack overlay removal.
- **In-Popup Destination Picker (TV or SharePlay)**: Pick a Chromecast / Google TV or **SharePlay (This Device)** right inside the existing Safari popup dropdown, copy stream links, or tap to hand off straight to SafariCast—automatically choosing local proxy vs. direct streaming with zero manual configuration.

### Companion iOS & iPadOS App (`SafariCast`)
- **Unified YouTube-Style Player & Cast View**: One single 16:9 top stage morphs seamlessly between a YouTube-style **TV Cast canvas** (poster backdrop, double-tap `±15s`, tap play/pause, interactive scrubber, stepped TV Volume strip) and a native **`AVPlayer` Watch / SharePlay player** (Full Screen `⤢`, landscape rotation, Picture-in-Picture, AirPlay, subtitles, and audio tracks) using one **Output ▾** destination pill.
- **FaceTime SharePlay Watch Together**: Watch any detected web video in sync with friends on iPhone or iPad via Apple `GroupActivities` (`AVPlaybackCoordinator` + `GroupSessionJournal`). Streams play locally via `127.0.0.1` loopback proxy (works over both Wi-Fi and 5G) with a 1-tap **Refresh in Safari** fallback if an upstream CDN enforces IP-locked tokens. *(Requires a paid Apple Developer account and matching Bundle ID, e.g. via TestFlight; free-account Xcode builders can remove the Group Activities capability in Signing & Capabilities.)*
- **Pure-Swift CastV2 Client**: Native Bonjour (`_googlecast._tcp`) discovery and TLS port `8009` CastV2 protocol targeting the Default Media Receiver (`CC1AD845`).
- **Local HTTP/2 Reverse Proxy (`LocalMediaProxy`)**:
  - Single persistent HTTP/2 `URLSession` pool (`TCP_NODELAY`, `.interactiveVideo` QoS) with a **5-segment lookahead prefetcher** (32 MB LRU cache, up to 48 MB single-segment delivery).
  - Rewrites HLS playlists (`#EXT-X-KEY`, `#EXT-X-MAP`, `#EXT-X-MEDIA`, `#EXT-X-PLAYLIST-TYPE:VOD`), retries `403/401/400` header fallbacks and transient `5xx/429`/truncations automatically, and strips disguised image/HTML headers before MPEG-TS sync bytes.
  - Converts `.srt` and `.ass`/`.ssa` (stripping bloated vector-drawing typesetting) to `.vtt` on the fly with permissive CORS headers.
- **Native iOS 27 Control Center / AirPlay Audio Casting to Cast Speakers (`SafariCastMediaDevice`)**: Advertises discovered Google Cast audio speakers (Nest Audio, Nest Mini, Google Home, Speaker Groups) directly inside iOS 27's native Control Center / AirPlay audio output picker using `MediaDeviceExtension` + `RealtimeSampleHandling` + CoreAudio `AudioServerPlugIn`. Captures real-time 48 kHz stereo system audio from music & audio apps (YouTube Music, Spotify, Apple Music, Podcasts, etc.) with locked-screen playback, native hardware volume buttons, zero screen recording, and 100% LAN outbound Google Cast Streaming (`85CDB22F` Opus + AES-128-CTR RTP/RTCP with NACK retransmission).
- **TV Remote & Quality-of-Life Controls**:
  - Tap-and-drag timeline scrubber, tappable **Jump to Timestamp** (`MM:SS`), customizable **Quick Skip** button (default `+85s`, configurable in Settings), and safe discrete **Mute / − / +** volume buttons (5% step).
  - **Live Audio Track Switcher & Clean Cinema Subtitles**: Switch multi-audio tracks (e.g. Sub / Dub) live on Chromecast without restarting playback, paired with clean bold sans-serif subtitles (no monospace box) and live **Cinema / Yellow / Soft Box** + **Small / Medium / Large** presets in Settings.
  - Poster/artwork previews in **Now Casting**, **Recent Casts**, **iOS Lock Screen / Control Center**, and Chromecast's TV screen.
  - **Automatic Resume Playback**: Remembers where you left off per video/episode and auto-resumes when replaying from Safari or Recent Casts (with a 1-tap **Restart** option).
  - **Lock Screen & Background Keep-Alive**: Keeps the local proxy alive while your screen is locked with native Play/Pause, ±15s skip, and scrubber controls on the Lock Screen and Control Center.

---

## Option 1: Install via AltStore / SideStore or Prebuilt `.ipa`

### AltStore / SideStore Repo (1-Tap Updates)
Add this source URL in **AltStore** or **SideStore** (**Browse → Sources → +**):
```text
https://raw.githubusercontent.com/clankur/SafariCast/main/source.json
```

### Manual `.ipa` Sideload
Prebuilt **unsigned** `.ipa` files are published on the [GitHub Releases](https://github.com/clankur/SafariCast/releases) page (automatically built by GitHub Actions CI on every release tag). Because the `.ipa` is unsigned, it contains no private certificates or provisioning profiles—sign it with your own Apple ID using your preferred sideloading tool:

1. Download `SafariCast-vX.Y.Z-unsigned.ipa` from [Releases](https://github.com/clankur/SafariCast/releases).
2. Sideload it onto your iPhone or iPad using **AltStore**, **SideStore**, **Sideloadly**, **Feather**, or **TrollStore**.
   - **Important (App Extensions)**: Make sure your sideloader signs **all** embedded extensions (`PlugIns/SafariCastExtension.appex` and `Extensions/SafariCastMediaDevice.appex`) along with `SafariCast.app`. Native Control Center Cast Speaker support (`SafariCastMediaDevice`) requires iOS/iPadOS 27.0+ and the `com.apple.developer.media-device-extension` entitlement.
3. Complete the [iOS / iPadOS Setup](#ios--ipados-setup) steps below.

---

## Option 2: Build from Source (Xcode)

### Prerequisites
- macOS with **Xcode 16+** (iOS 17.0+ deployment target)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) — optional if using the committed `SafariCast.xcodeproj`
- An Apple Developer account (free personal team works for 7-day signing; paid Apple Developer account signs for 1 year and supports multiple devices)

### 1. Clone & Generate Project
```bash
git clone https://github.com/clankur/SafariCast.git
cd SafariCast
xcodegen generate
```

### 2. Configure Signing & Bundle Identifiers

**Via Xcode (GUI):**
1. Open `SafariCast.xcodeproj` in Xcode.
2. Select the **SafariCast** target → **Signing & Capabilities** → choose your **Team** and change the **Bundle Identifier** to something unique (e.g., `com.yourname.safaricast`).
3. Select the **SafariCastExtension** target → **Signing & Capabilities** → choose the **same Team** and set its **Bundle Identifier** to match as a child of the app ID (e.g., `com.yourname.safaricast.extension`).
4. Select the **SafariCastMediaDevice** target → **Signing & Capabilities** → choose the **same Team** and set its **Bundle Identifier** to match as a child of the app ID (e.g., `com.yourname.safaricast.mediadevice`).
5. Connect your iPhone or iPad, select it as the run destination, and press **⌘R** (Run).

**Via Command Line (`xcodebuild` + `devicectl`):**
```bash
# Replace YOUR_TEAM_ID and com.yourname with your Apple Developer Team ID and bundle prefix
xcodebuild \
  -project SafariCast.xcodeproj \
  -scheme SafariCast \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath build/DerivedData \
  DEVELOPMENT_TEAM=YOUR_TEAM_ID \
  PRODUCT_BUNDLE_IDENTIFIER=com.yourname.safaricast \
  -allowProvisioningUpdates \
  build

# Find your connected device identifier
xcrun devicectl list devices

# Install onto your iPhone / iPad
xcrun devicectl device install app \
  --device YOUR_DEVICE_ID \
  build/DerivedData/Build/Products/Release-iphoneos/SafariCast.app
```

> **Note:** If you customize `PRODUCT_BUNDLE_IDENTIFIER` permanently, update `SafariCast`, `SafariCastExtension`, and `SafariCastMediaDevice` in `project.yml` (keeping the extension IDs as `<app-bundle-id>.extension` and `<app-bundle-id>.mediadevice`) and re-run `xcodegen generate`.

### 3. Build an Unsigned `.ipa` (for Sideloading / Distribution)
```bash
xcodebuild \
  -project SafariCast.xcodeproj \
  -scheme SafariCast \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath build/Unsigned \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

mkdir -p build/Payload
cp -R build/Unsigned/Build/Products/Release-iphoneos/SafariCast.app build/Payload/
(cd build && zip -qry SafariCast-unsigned.ipa Payload)
```

---

## iOS / iPadOS Setup

1. **Trust Developer Certificate** *(first-time sideloads only)*:
   - Open **Settings → General → VPN & Device Management** and trust your developer profile.
2. **Allow Local Network Access**:
   - Open **SafariCast** once and tap **Allow** when prompted for Local Network access so it can discover Chromecasts/Google TVs via Bonjour and run the local proxy on Wi-Fi.
3. **Enable the Safari Extension**:
   - Open **Settings → Apps → Safari → Extensions → SafariCast**.
   - Toggle **Allow Extension** **ON**.
   - Under **Permissions**, set **All Websites** to **Allow** (required so the extension can detect streams inside cross-origin video iframes and block pop-unders).
4. **Cast from Safari**:
   - Open any page with a video in Safari, tap the **SafariCast** extension icon in the address bar, select your TV, and tap **Cast**.

---

## Architecture

```text
SafariCast/
├── project.yml                         # XcodeGen project specification (iOS/iPadOS)
├── SafariCast/                         # Companion SwiftUI App
│   ├── Info.plist                      # safaricast:// URL scheme, Bonjour, background audio
│   └── Sources/
│       ├── SafariCastApp.swift         # App lifecycle, deep links, progress flush
│       ├── Models/CastModels.swift     # CastPayload (deflate-raw decode), SubtitleStylePreset
│       ├── Cast/
│       │   ├── CastDiscovery.swift     # NWBrowser _googlecast._tcp Bonjour discovery
│       │   ├── CastProtobuf.swift      # Zero-dependency CastV2 protobuf encoder/decoder
│       │   └── CastClient.swift        # TLS port 8009 CastV2 client (CC1AD845)
│       ├── Proxy/LocalMediaProxy.swift # Local HTTP/2 pooled reverse proxy (LAN + 127.0.0.1 loopback + AVPlayer HLS subs)
│       ├── SharePlay/
│       │   ├── WatchTogetherActivity.swift # GroupActivity + zlib-compressed GroupSessionJournal transfer
│       │   └── SharePlayCoordinator.swift  # AVPlayer + AVPlaybackCoordinator + live episode sync
│       ├── Metadata/
│       │   ├── SkipModels.swift            # Provider-agnostic skip segments & preferences
│       │   ├── MediaTitleParser.swift      # Title/episode & WebVTT chapter parser
│       │   ├── MetadataLookupService.swift # Zero-key AniList/Jikan/AniSkip & TVMaze/Cinemeta/IntroDB lookup
│       │   └── SkipPlaybackEngine.swift    # Extrapolated clock, one-shot auto-skip latch & Undo
│       ├── Audio/
│       │   └── BackgroundKeepAlive.swift   # Background keep-alive + Lock Screen / Control Center Now Playing
│       ├── ViewModels/CastController.swift # State machine, auto-recovery, resume progress
│       └── Views/
│           ├── RootView.swift              # Unified YouTube-style 16:9 Cast & SharePlay view, Settings
│           ├── SkipChaptersSheet.swift     # OP/ED/Recap chapters & manual match override sheet
│           └── WatchTogetherPlayerView.swift # Embedded AVPlayerViewController + SharePlay invite sheet
├── SafariCastMediaDevice/              # iOS 27 Control Center MediaDeviceExtension (Cast Speakers)
│   ├── Info.plist                      # com.apple.media-device-extension + UTExportedTypeDeclarations
│   ├── SafariCastMediaDeviceExtension.swift # MediaDeviceExtension + RealtimeSampleHandling
│   ├── CastAudioDriver.{h,c}           # CoreAudio AudioServerPlugIn virtual speaker driver
│   └── CastStreamingAudioSender.swift  # Outbound Cast Streaming (85CDB22F) Opus + AES-128-CTR RTP/RTCP
├── SafariCastTests/                    # Swift XCTest regression suite (KeepAlive, Cast, Proxy, Skip)
└── SafariCastExtension/                # Safari Web Extension
    ├── SafariWebExtensionHandler.swift # Native messaging: Bonjour TV discovery
    ├── Tests/extension.test.mjs        # Node vm unit tests for detector_main.js & background.js
    └── Resources/
        ├── manifest.json               # MV3 manifest + DNR ad ruleset
        ├── rules/ubo_ads.json          # 110 curated ad/VAST/pop-under DNR rules
        ├── detector_main.js            # MAIN-world fetch/XHR/manifest/decrypt sniffer
        ├── bridge.js                   # Isolated content script, cosmetic CSS, floating Cast pill
        ├── background.js               # Stream scoring, A+V pairing, 24h uBO updater, SPA reset
        └── popup.{html,css,js}         # TV picker, stream selector, Copy, per-site Shield toggle
```

---

## Troubleshooting

- **No TVs found**: Make sure your iPhone/iPad and Chromecast/Google TV are on the same Wi-Fi subnet and **Settings → Privacy & Security → Local Network → SafariCast** is enabled.
- **Stream doesn't show up**: Tap **Rescan** in the Safari extension popup, or press Play briefly on the webpage so the player fetches its media/audio playlists.
- **Diagnostics**: Open **Settings → Troubleshooting → Diagnostics** inside the SafariCast app and tap **Copy Logs** to see exact Cast receiver error codes, proxy header fallbacks, and subtitle fetches.

## License

MIT — see [LICENSE](LICENSE).
