# SafariCast

An iOS & iPadOS Safari Web Extension + Companion App for discovering, ranking, and casting web videos (`.m3u8`, `.mp4`, `.mpd`, subtitles) directly to Chromecast and Google TV devices.

## Planned Architecture

1. **Safari Web Extension (`SafariCastExtension`)**
   - `MAIN`-world `fetch` / `XHR` / `PerformanceObserver` + `<video>` DOM inspection across frames (`all_frames: true`).
   - Smart ad filtering, HLS master/variant collapsing, duration & resolution parsing, and active-playback ranking so the real video is #1.
   - Isolated toolbar popup with Top Pick card, routing toggle (`Auto` / `Proxy` / `Direct`), and collapsible drawer for fallback streams & filtered ads.

2. **Companion iOS/iPadOS App (`SafariCast`)**
   - Bonjour (`_googlecast._tcp`) discovery + pure-Swift CastV2 client (TLS port `8009`, Default Media Receiver `CC1AD845`).
   - Built-in local HTTP reverse proxy (`NWListener`) for rewriting `.m3u8` playlists and injecting `Referer`, `Cookie`, `User-Agent`, and CORS headers, plus on-the-fly `.srt` → `.vtt` subtitle conversion.
   - Live playback remote controls + Lock Screen / Control Center (`MPNowPlayingInfoCenter`) integration with background keep-alive while proxying.
