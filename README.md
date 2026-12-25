# SafariCast

An iOS & iPadOS Safari Web Extension + Companion App for discovering, ad-filtering, ranking, and casting web videos (`.m3u8`, `.mp4`, `.mpd`, subtitles) directly to Chromecast and Google TV devices.

## Features

1. **Safari Web Extension (`SafariCastExtension`)**
   - **`MAIN`-world stream sniffer:** Hooks `fetch`, `XMLHttpRequest`, `PerformanceObserver`, and `<video>`/`<source>`/`<track>` across all frames (`all_frames: true`).
   - **Smart video ranking:** Parses `.m3u8` master & media playlists for resolution and duration, collapses redundant HLS variants under their master playlist, demotes short pre-roll ads and decorative muted loops, and prioritizes the actively playing video on screen.
   - **Built-in uBO-style Ad & Pop-up Shield:** Bundles 110 curated `declarativeNetRequest` ad/VAST/pop-under rules, cosmetic CSS ad-hiding, pop-under `window.open` blocking, and invisible clickjack overlay removal—with a 1-tap per-site toggle in the Safari popup.

2. **Companion iOS & iPadOS App (`SafariCast`)**
   - **Pure-Swift CastV2 client:** Bonjour (`_googlecast._tcp`) discovery and TLS port `8009` CastV2 protocol targeting the Default Media Receiver (`CC1AD845`).
   - **Local HTTP Reverse Proxy (`LocalMediaProxy`):** Rewrites `.m3u8` playlists (including `#EXT-X-KEY`, `#EXT-X-MAP`, `#EXT-X-MEDIA`), converts `.srt` → `.vtt` on the fly, injects `Referer`/`Origin`/`Cookie`/`User-Agent`, adds permissive CORS headers, and streams binary chunks with HTTP `Range` support.
   - **Background keep-alive & Lock Screen remote:** Keeps the local proxy alive while locked and exposes Play/Pause/±15s/Seek controls via `MPNowPlayingInfoCenter`.

## Build

```bash
xcodegen generate
xcodebuild -project SafariCast.xcodeproj -scheme SafariCast -configuration Release -destination "generic/platform=iOS" -allowProvisioningUpdates build
```
