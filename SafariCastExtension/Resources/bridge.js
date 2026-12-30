(() => {
  const EVENT_OUT = "safaricast:candidate:v1";
  const EVENT_CMD = "safaricast:cmd:v1";
  const isTopFrame = window === window.top;
  const host = location.hostname.toLowerCase();

  // Cosmetic uBO-style CSS hiding for common ad slots & pop-up overlays
  const COSMETIC_CSS = `
    .adsbygoogle,
    ins.adsbygoogle,
    [id^="google_ads_iframe"],
    [id^="div-gpt-ad"],
    .taboola-container,
    #taboola-below-article-thumbnails,
    .OUTBRAIN,
    .mgid-widget,
    .ima-ad-container,
    .vjs-ad-overlay,
    .ad-overlay-banner,
    .popunder-overlay,
    iframe[src*="doubleclick.net"],
    iframe[src*="googlesyndication.com"],
    iframe[src*="exoclick.com"],
    iframe[src*="juicyads.com"],
    iframe[src*="adsterra.com"] {
      display: none !important;
      visibility: hidden !important;
      pointer-events: none !important;
    }
  `;

  let styleEl = null;

  function applyShield(enabled) {
    window.dispatchEvent(new CustomEvent(EVENT_CMD, { detail: { type: "SET_SHIELD", enabled } }));
    if (enabled) {
      if (!styleEl) {
        styleEl = document.createElement("style");
        styleEl.id = "safaricast-ubo-cosmetic";
        styleEl.textContent = COSMETIC_CSS;
        (document.head || document.documentElement).appendChild(styleEl);
      }
    } else if (styleEl) {
      styleEl.remove();
      styleEl = null;
    }
  }

  // Notify background when a subframe mounts or unloads so stale Sub/Dub iframe tracks are pruned
  if (!isTopFrame) {
    browser.runtime.sendMessage({ type: "FRAME_INIT", frameUrl: location.href }).catch(() => {});
    window.addEventListener("pagehide", () => {
      browser.runtime.sendMessage({ type: "FRAME_UNLOAD", frameUrl: location.href }).catch(() => {});
    }, { once: true });
  }

  // Ask background if Shield is active for this site
  browser.runtime.sendMessage({ type: "GET_SHIELD_STATE", host }).then((resp) => {
    if (resp && typeof resp.enabled === "boolean") {
      applyShield(resp.enabled);
    } else {
      applyShield(true);
    }
  }).catch(() => {
    applyShield(true);
  });

  function getBestPageTitle() {
    // Prefer document.title over og:title because SPAs update document.title on route/episode changes
    // while server-rendered <meta property="og:title"> stays stuck on the initial episode!
    const docTitle = (document.title || "").trim();
    if (docTitle) return docTitle;
    const og = document.querySelector('meta[property="og:title"]');
    if (og && og.content && og.content.trim()) return og.content.trim();
    return "";
  }

  function toAbsHttpUrl(raw) {
    if (!raw || typeof raw !== "string") return "";
    const s = raw.trim();
    if (!s || s.startsWith("data:") || s.startsWith("blob:")) return "";
    try {
      const u = new URL(s, location.href);
      if (u.protocol !== "http:" && u.protocol !== "https:") return "";
      return u.href;
    } catch (_) {
      return "";
    }
  }

  function getBestPageMeta() {
    if (!isTopFrame) return null;
    const meta = {};
    const externalIds = {};

    const extractIdsFromUrl = (raw) => {
      if (!raw || typeof raw !== "string") return;
      if (!externalIds.imdbId) {
        const m = raw.match(/imdb\.com\/title\/(tt\d{6,10})/i);
        if (m) externalIds.imdbId = m[1].toLowerCase();
      }
      if (!externalIds.malId) {
        const m = raw.match(/myanimelist\.net\/anime\/(\d+)/i);
        if (m) externalIds.malId = Number(m[1]);
      }
      if (!externalIds.aniListId) {
        const m = raw.match(/anilist\.co\/anime\/(\d+)/i);
        if (m) externalIds.aniListId = Number(m[1]);
      }
    };

    // 1. Canonical URL (only keep if non-root so homepage canonicals don't erase episode paths)
    const canonEl = document.querySelector('link[rel="canonical"]');
    const canonHref = canonEl ? toAbsHttpUrl(canonEl.getAttribute("href")) : "";
    if (canonHref) {
      try {
        const cu = new URL(canonHref);
        if (cu.pathname && cu.pathname !== "/") {
          meta.canonicalURL = canonHref;
        }
      } catch (_) {}
    }

    // 2. JSON-LD structured metadata (TVEpisode / Episode / TVSeries / Movie)
    const ldScripts = document.querySelectorAll('script[type="application/ld+json"]');
    for (let i = 0; i < ldScripts.length && i < 8; i++) {
      const txt = (ldScripts[i].textContent || "").trim();
      if (!txt || txt.length > 100000) continue;
      try {
        const parsed = JSON.parse(txt);
        const nodes = Array.isArray(parsed) ? parsed : (Array.isArray(parsed["@graph"]) ? parsed["@graph"] : [parsed]);
        for (const n of nodes) {
          if (!n || typeof n !== "object") continue;
          const t = String(n["@type"] || "").toLowerCase();
          if (typeof n.sameAs === "string") extractIdsFromUrl(n.sameAs);
          if (Array.isArray(n.sameAs)) n.sameAs.forEach(extractIdsFromUrl);
          if (typeof n.url === "string") extractIdsFromUrl(n.url);

          if (t.includes("episode") || t.includes("series") || t.includes("movie")) {
            if (!meta.mediaType) {
              meta.mediaType = t.includes("movie") ? "movie" : "tv";
            }
            if (n.partOfSeries && typeof n.partOfSeries === "object") {
              if (!meta.seriesName && typeof n.partOfSeries.name === "string") meta.seriesName = n.partOfSeries.name.trim();
              extractIdsFromUrl(n.partOfSeries.sameAs || n.partOfSeries.url);
            }
            if (n.partOfSeason && typeof n.partOfSeason === "object") {
              const sNum = Number(n.partOfSeason.seasonNumber);
              if (Number.isInteger(sNum) && sNum > 0 && !meta.season) meta.season = sNum;
            }
            const epNum = Number(n.episodeNumber);
            if (Number.isInteger(epNum) && epNum > 0 && !meta.episode) meta.episode = epNum;
            const sDirect = Number(n.seasonNumber);
            if (Number.isInteger(sDirect) && sDirect > 0 && !meta.season) meta.season = sDirect;
            if (!meta.seriesName && (t.includes("series") || t.includes("movie")) && typeof n.name === "string") {
              meta.seriesName = n.name.trim();
            }
            if (!meta.year && typeof n.datePublished === "string") {
              const ym = n.datePublished.match(/\b(19\d{2}|20\d{2})\b/);
              if (ym) meta.year = Number(ym[1]);
            }
          }
        }
      } catch (_) {}
    }

    // 3. Generic public external ID links (IMDb / MAL / AniList) in the page DOM
    const links = document.querySelectorAll('a[href*="imdb.com/title/tt"], a[href*="myanimelist.net/anime/"], a[href*="anilist.co/anime/"]');
    for (let i = 0; i < links.length && i < 20; i++) {
      extractIdsFromUrl(links[i].getAttribute("href"));
    }

    if (Object.keys(externalIds).length) {
      meta.externalIds = externalIds;
    }
    return Object.keys(meta).length ? meta : null;
  }

  function getBestArtworkURL() {
    // 1. Active <video poster="...">
    const videos = document.querySelectorAll("video[poster]");
    for (const v of videos) {
      const u = toAbsHttpUrl(v.getAttribute("poster"));
      if (u) return u;
    }
    // 2. Prominent poster/cover image in the page (helps on SPAs whose SSR og:image may be stale)
    if (isTopFrame) {
      const imgs = document.querySelectorAll("img[src]");
      let best = "";
      let bestScore = 0;
      for (let i = 0; i < imgs.length && i < 60; i++) {
        const img = imgs[i];
        const rect = img.getBoundingClientRect();
        if (rect.width < 90 || rect.height < 90) continue;
        if (rect.top > window.innerHeight * 1.4 || rect.bottom < 0) continue;
        const src = toAbsHttpUrl(img.currentSrc || img.getAttribute("src"));
        if (!src || /avatar|logo|icon|badge|emoji|sprite|flag/i.test(`${src} ${img.className || ""} ${img.alt || ""}`)) continue;
        const area = rect.width * rect.height;
        const aspect = rect.width / Math.max(1, rect.height);
        // Favor movie/anime posters (portrait ~0.65-0.8) or landscape 16:9 thumbnails (~1.5-1.9)
        const isPosterLike = (aspect >= 0.55 && aspect <= 0.85) || (aspect >= 1.4 && aspect <= 2.0);
        const sc = area * (isPosterLike ? 1.5 : 0.7) * (rect.top < window.innerHeight * 0.6 ? 1.3 : 1.0);
        if (sc > bestScore) {
          bestScore = sc;
          best = src;
        }
      }
      if (best) return best;
    }
    // 3. OpenGraph / Twitter card metadata
    const metaSelectors = [
      'meta[property="og:image"]',
      'meta[property="og:image:secure_url"]',
      'meta[name="twitter:image"]',
      'meta[name="twitter:image:src"]'
    ];
    for (const sel of metaSelectors) {
      const el = document.querySelector(sel);
      const u = el ? toAbsHttpUrl(el.getAttribute("content")) : "";
      if (u) return u;
    }
    return "";
  }

  // Relay detected video/subtitle/playback telemetry from MAIN world to background.js
  window.addEventListener(EVENT_OUT, (e) => {
    const detail = e && e.detail;
    if (!detail || typeof detail !== "object") return;

    if (detail.kind === "shield_block") {
      browser.runtime.sendMessage({
        type: "SHIELD_BLOCKED",
        host,
        reason: detail.reason
      }).catch(() => {});
      return;
    }

    if (detail.kind === "video") {
      if (typeof detail.url !== "string" || !/^https?:\/\//i.test(detail.url)) return;
      browser.runtime.sendMessage({
        type: "VIDEO_CANDIDATE",
        candidate: {
          ...detail,
          frameUrl: location.href,
          referer: location.href,
          userAgent: navigator.userAgent,
          cookies: (() => { try { return document.cookie || ""; } catch (_) { return ""; } })(),
          pageTitle: isTopFrame ? getBestPageTitle() : "",
          artworkUrl: getBestArtworkURL(),
          isTopFrame
        }
      }).catch(() => {});
      return;
    }

    if (detail.kind === "decrypted_audio") {
      browser.runtime.sendMessage({
        type: "AUDIO_MANIFEST",
        audio: {
          url: detail.url,
          baseUrl: detail.baseUrl || location.href,
          audioManifest: detail.audioManifest || "",
          duration: detail.duration || 0,
          prefetched: !!detail.prefetched,
          decrypted: !!detail.decrypted,
          observedAt: detail.observedAt || Date.now(),
          frameUrl: location.href
        }
      }).catch(() => {});
      return;
    }

    if (detail.kind === "audio_track_ref") {
      browser.runtime.sendMessage({
        type: "AUDIO_TRACK_REF",
        audioRef: {
          url: detail.url,
          label: detail.label || "Audio",
          language: detail.language || "",
          isDefault: !!detail.isDefault,
          masterUrl: detail.masterUrl || "",
          groupId: detail.groupId || "",
          frameUrl: location.href
        }
      }).catch(() => {});
      return;
    }

    if (detail.kind === "encrypted_audio_ref" && detail.url) {
      browser.runtime.sendMessage({
        type: "ENCRYPTED_AUDIO_REF",
        url: detail.url,
        frameUrl: location.href
      }).catch(() => {});
      return;
    }

    if (detail.kind === "subtitle") {
      if (typeof detail.url !== "string" || !/^https?:\/\//i.test(detail.url)) return;
      browser.runtime.sendMessage({
        type: "SUBTITLE_CANDIDATE",
        subtitle: {
          url: detail.url,
          label: detail.label || "",
          language: detail.language || "und",
          source: detail.source || "network",
          hasExplicitMeta: !!detail.hasExplicitMeta,
          frameUrl: location.href
        }
      }).catch(() => {});
      return;
    }

    if (detail.kind === "skip_segments" && Array.isArray(detail.segments)) {
      browser.runtime.sendMessage({
        type: "SKIP_SEGMENTS",
        segments: detail.segments,
        frameUrl: location.href
      }).catch(() => {});
      return;
    }

    if (detail.kind === "chapter_track" && typeof detail.url === "string" && /^https?:\/\//i.test(detail.url)) {
      browser.runtime.sendMessage({
        type: "CHAPTER_TRACK",
        url: detail.url,
        frameUrl: location.href
      }).catch(() => {});
      return;
    }

    if (detail.kind === "spa_nav" && isTopFrame && typeof detail.url === "string" && detail.url) {
      browser.runtime.sendMessage({
        type: "SPA_NAV",
        url: detail.url
      }).catch(() => {});
      return;
    }

    if (detail.kind === "frame_playback") {
      browser.runtime.sendMessage({
        type: "FRAME_PLAYBACK",
        playback: {
          ...detail,
          frameUrl: location.href
        }
      }).catch(() => {});
    }
  });

  // -------------------------------------------------------
  // On-Video Floating 1-Tap Cast Button (Top Frame Only)
  // -------------------------------------------------------
  let overlayDismissedForPage = false;
  let overlayState = { topStream: null, subtitles: [], embeddedSegments: [], chapterTrackUrl: "", device: null };
  let preparedOverlayDeepLink = "";
  let preparedOverlayKey = "";
  let overlayBuildSeq = 0;
  let overlayHostEl = null;
  let overlayBtnEl = null;
  let overlayLabelEl = null;
  let overlayDimTimer = null;

  function bytesToBase64URL(bytes) {
    let bin = "";
    for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
    return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  }

  async function encodeOverlayPayloadParam(obj) {
    const jsonStr = JSON.stringify(obj);
    if (typeof CompressionStream !== "undefined") {
      try {
        const compressPromise = (async () => {
          const inputBytes = new TextEncoder().encode(jsonStr);
          const cs = new CompressionStream("deflate-raw");
          const reader = cs.readable.getReader();
          const writer = cs.writable.getWriter();
          const readAll = (async () => {
            const chunks = [];
            let total = 0;
            while (true) {
              const { value, done } = await reader.read();
              if (done) break;
              chunks.push(value);
              total += value.byteLength;
            }
            const merged = new Uint8Array(total);
            let offset = 0;
            for (const c of chunks) {
              merged.set(c, offset);
              offset += c.byteLength;
            }
            return merged;
          })();
          await writer.write(inputBytes);
          await writer.close();
          const out = await readAll;
          return `z=${bytesToBase64URL(out)}`;
        })();
        const timeoutPromise = new Promise((_, reject) =>
          setTimeout(() => reject(new Error("timeout")), 800)
        );
        return await Promise.race([compressPromise, timeoutPromise]);
      } catch (_) {}
    }
    return `p=${bytesToBase64URL(new TextEncoder().encode(jsonStr))}`;
  }

  function triggerDeepLinkSync(url) {
    if (!url || !url.startsWith("safaricast://")) return;
    try {
      const a = document.createElement("a");
      a.href = url;
      a.style.display = "none";
      (document.body || document.documentElement).appendChild(a);
      a.click();
      setTimeout(() => a.remove(), 500);
    } catch (_) {
      window.location.href = url;
    }
  }

  async function rebuildOverlayDeepLink() {
    const s = overlayState.topStream;
    if (!s) {
      overlayBuildSeq += 1;
      preparedOverlayDeepLink = "";
      preparedOverlayKey = "";
      return;
    }
    const title = getBestPageTitle() || s.title || "Web Video";
    const artwork = getBestArtworkURL() || s.artworkUrl || "";
    const dev = overlayState.device;
    const subs = Array.isArray(overlayState.subtitles) ? overlayState.subtitles.slice(0, 12) : [];
    const embeddedSegments = Array.isArray(overlayState.embeddedSegments) ? overlayState.embeddedSegments.slice(0, 16) : [];
    const chapterTrackUrl = overlayState.chapterTrackUrl || "";
    const domMeta = getBestPageMeta();
    let pageMeta = domMeta ? { ...domMeta } : {};
    if (embeddedSegments.length) pageMeta.embeddedSegments = embeddedSegments;
    if (chapterTrackUrl) pageMeta.chapterTrackURL = chapterTrackUrl;
    if (!Object.keys(pageMeta).length) pageMeta = null;

    const subSig = subs.map((x) => `${x.url}|${x.language || ""}|${x.label || ""}`).join(",");
    const audioSig = Array.isArray(s.audioTracks)
      ? s.audioTracks.map((t) => `${t ? t.url : ""}:${t ? t.label : ""}:${(t && t.inlineManifest) ? t.inlineManifest.length : 0}`).join(",")
      : "";
    const key = `${s.url}|${title}|${artwork}|${dev ? dev.id : ""}|${subSig}|${embeddedSegments.length}|${chapterTrackUrl}|${(s.inlineManifest || "").length}|${(s.inlineAudioManifest || "").length}|${audioSig}`;
    if (key === preparedOverlayKey && preparedOverlayDeepLink) return;
    // Invalidate previous video's cached deep link immediately before async compression
    // so an immediate tap cannot launch the previous video, and discard out-of-order builds.
    preparedOverlayDeepLink = "";
    preparedOverlayKey = "";
    const buildSeq = ++overlayBuildSeq;
    try {
      const payload = {
        url: s.url,
        title,
        artworkURL: artwork || null,
        contentType: s.contentType,
        referer: s.referer,
        userAgent: s.userAgent,
        cookies: s.cookies,
        subtitles: subs,
        audioTracks: Array.isArray(s.audioTracks) && s.audioTracks.length ? s.audioTracks.slice(0, 6) : null,
        duration: s.duration || null,
        resolution: s.resolution || null,
        deviceId: dev ? dev.id : null,
        deviceName: dev ? dev.name : null,
        inlineManifest: s.inlineManifest || null,
        inlineAudioManifest: s.inlineAudioManifest || null,
        audioBaseURL: s.audioBaseUrl || null,
        audioPlaylistURL: s.audioPlaylistUrl || null,
        pageMeta
      };
      const param = await encodeOverlayPayloadParam(payload);
      if (buildSeq !== overlayBuildSeq) return;
      preparedOverlayDeepLink = `safaricast://cast?${param}`;
      preparedOverlayKey = key;
    } catch (_) {
      if (buildSeq === overlayBuildSeq) {
        preparedOverlayDeepLink = "";
        preparedOverlayKey = "";
      }
    }
  }

  function findBestPlayerRect() {
    const vw = window.innerWidth || 0;
    const vh = window.innerHeight || 0;
    if (!vw || !vh) return null;

    // 1. Largest visible <video> in the top frame
    let bestRect = null;
    let bestArea = 0;
    const videos = document.querySelectorAll("video");
    for (let i = 0; i < videos.length && i < 20; i++) {
      const r = videos[i].getBoundingClientRect();
      if (r.width < 200 || r.height < 120) continue;
      if (r.bottom < 48 || r.top > vh - 48 || r.right < 48 || r.left > vw - 48) continue;
      const area = r.width * r.height;
      if (area > bestArea) {
        bestArea = area;
        bestRect = r;
      }
    }
    if (bestRect) return bestRect;

    // 2. Video player <iframe> (matches winning stream's frame host first, else largest player-sized iframe)
    let streamFrameHost = "";
    try {
      const f = overlayState.topStream && (overlayState.topStream.referer || overlayState.topStream.url);
      if (f) streamFrameHost = new URL(f).hostname.toLowerCase();
    } catch (_) {}

    const iframes = document.querySelectorAll("iframe");
    let matchedRect = null;
    let matchedArea = 0;
    for (let i = 0; i < iframes.length && i < 30; i++) {
      const fr = iframes[i];
      const r = fr.getBoundingClientRect();
      if (r.width < 240 || r.height < 140) continue;
      if (r.bottom < 48 || r.top > vh - 48 || r.right < 48 || r.left > vw - 48) continue;
      const src = (fr.getAttribute("src") || "").toLowerCase();
      if (/doubleclick|googlesyndication|adnxs|exoclick|recaptcha|challenges\.cloudflare|disqus|comments/i.test(src)) continue;
      const area = r.width * r.height;
      if (streamFrameHost && src.includes(streamFrameHost) && area > matchedArea) {
        matchedArea = area;
        matchedRect = r;
      } else if (area > bestArea) {
        bestArea = area;
        bestRect = r;
      }
    }
    return matchedRect || bestRect;
  }

  function bumpOverlayOpacity() {
    if (!overlayBtnEl) return;
    overlayBtnEl.classList.remove("dimmed");
    clearTimeout(overlayDimTimer);
    overlayDimTimer = setTimeout(() => {
      if (overlayBtnEl) overlayBtnEl.classList.add("dimmed");
    }, 4500);
  }

  function ensureOverlayMounted() {
    if (overlayHostEl || !document.documentElement) return;
    const hostEl = document.createElement("div");
    hostEl.id = "safaricast-video-overlay-host";
    hostEl.style.cssText = "position:fixed;top:0;left:0;width:0;height:0;z-index:2147483647;pointer-events:none;";
    const shadow = hostEl.attachShadow({ mode: "closed" });

    const style = document.createElement("style");
    style.textContent = `
      .sc-wrap {
        position: fixed;
        display: none;
        align-items: center;
        gap: 0;
        border-radius: 999px;
        background: rgba(15, 23, 42, 0.84);
        -webkit-backdrop-filter: blur(12px);
        backdrop-filter: blur(12px);
        border: 1px solid rgba(255, 255, 255, 0.18);
        box-shadow: 0 6px 20px rgba(0, 0, 0, 0.35);
        color: #F8FAFC;
        font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
        pointer-events: auto;
        transition: opacity 0.25s ease, transform 0.15s ease;
        user-select: none;
        -webkit-user-select: none;
        overflow: hidden;
      }
      .sc-wrap.visible { display: inline-flex; }
      .sc-wrap.dimmed { opacity: 0.62; }
      .sc-wrap:hover, .sc-wrap:active { opacity: 1 !important; }
      .sc-cast-btn {
        display: inline-flex;
        align-items: center;
        gap: 6px;
        background: transparent;
        border: none;
        color: #F8FAFC;
        font-size: 13px;
        font-weight: 600;
        line-height: 1;
        padding: 8px 10px 8px 11px;
        cursor: pointer;
        -webkit-tap-highlight-color: transparent;
      }
      .sc-cast-btn:active { background: rgba(59, 130, 246, 0.35); }
      .sc-icon { width: 16px; height: 16px; flex-shrink: 0; fill: #60A5FA; }
      .sc-close {
        display: inline-flex;
        align-items: center;
        justify-content: center;
        background: transparent;
        border: none;
        border-left: 1px solid rgba(255, 255, 255, 0.14);
        color: rgba(248, 250, 252, 0.68);
        font-size: 13px;
        font-weight: 600;
        padding: 8px 9px;
        cursor: pointer;
        -webkit-tap-highlight-color: transparent;
      }
      .sc-close:active { background: rgba(255, 255, 255, 0.14); color: #fff; }
    `;

    const wrap = document.createElement("div");
    wrap.className = "sc-wrap";

    const castBtn = document.createElement("button");
    castBtn.className = "sc-cast-btn";
    castBtn.type = "button";
    castBtn.setAttribute("aria-label", "Cast video to TV with SafariCast");
    castBtn.innerHTML = `<svg class="sc-icon" viewBox="0 0 24 24" aria-hidden="true"><path d="M1 18v3h3c0-1.66-1.34-3-3-3zm0-4v2c2.76 0 5 2.24 5 5h2c0-3.87-3.13-7-7-7zm0-4v2c4.97 0 9 4.03 9 9h2c0-6.08-4.93-11-11-11zm20-7H3c-1.1 0-2 .9-2 2v3h2V5h18v14h-7v2h7c1.1 0 2-.9 2-2V5c0-1.1-.9-2-2-2z"/></svg><span class="sc-lbl">Cast</span>`;

    const closeBtn = document.createElement("button");
    closeBtn.className = "sc-close";
    closeBtn.type = "button";
    closeBtn.setAttribute("aria-label", "Hide cast button on this page");
    closeBtn.textContent = "×";

    castBtn.addEventListener("click", (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      bumpOverlayOpacity();
      if (preparedOverlayDeepLink) {
        triggerDeepLinkSync(preparedOverlayDeepLink);
      } else {
        // Fallback if user tapped before async compression finished
        rebuildOverlayDeepLink().then(() => {
          if (preparedOverlayDeepLink) triggerDeepLinkSync(preparedOverlayDeepLink);
        });
      }
    });

    closeBtn.addEventListener("click", (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      overlayDismissedForPage = true;
      wrap.classList.remove("visible");
    });

    wrap.appendChild(castBtn);
    wrap.appendChild(closeBtn);
    shadow.appendChild(style);
    shadow.appendChild(wrap);
    document.documentElement.appendChild(hostEl);

    overlayHostEl = hostEl;
    overlayBtnEl = wrap;
    overlayLabelEl = castBtn.querySelector(".sc-lbl");
  }

  function updateOverlayPosition() {
    if (!isTopFrame) return;
    const inFullscreen = !!(document.fullscreenElement || document.webkitFullscreenElement);
    if (document.hidden || inFullscreen || overlayDismissedForPage || !overlayState.topStream) {
      if (overlayBtnEl) overlayBtnEl.classList.remove("visible");
      return;
    }
    const rect = findBestPlayerRect();
    if (!rect) {
      if (overlayBtnEl) overlayBtnEl.classList.remove("visible");
      return;
    }
    ensureOverlayMounted();
    if (!overlayBtnEl) return;

    const isLocalMode = overlayState.device && overlayState.device.id === "__local__";
    const devName = overlayState.device && overlayState.device.name ? overlayState.device.name : "";
    const shortDev = devName.length > 14 ? `${devName.slice(0, 13)}…` : devName;
    if (overlayLabelEl) {
      if (isLocalMode) {
        overlayLabelEl.textContent = "SharePlay";
      } else {
        overlayLabelEl.textContent = (rect.width >= 380 && shortDev) ? `Cast · ${shortDev}` : "Cast";
      }
    }

    const wasVisible = overlayBtnEl.classList.contains("visible");
    overlayBtnEl.classList.add("visible");
    const btnW = overlayBtnEl.offsetWidth || 96;
    const btnH = overlayBtnEl.offsetHeight || 34;

    const top = Math.min(Math.max(8, rect.top + 12), Math.max(8, window.innerHeight - btnH - 8));
    const left = Math.min(Math.max(8, rect.left + 12), Math.max(8, window.innerWidth - btnW - 8));
    overlayBtnEl.style.top = `${Math.round(top)}px`;
    overlayBtnEl.style.left = `${Math.round(left)}px`;
    if (!wasVisible) bumpOverlayOpacity();
  }

  if (isTopFrame) {
    const notifySpaNav = () => {
      browser.runtime.sendMessage({ type: "SPA_NAV", url: location.href }).catch(() => {});
    };
    window.addEventListener("hashchange", notifySpaNav, { passive: true });
    window.addEventListener("popstate", notifySpaNav, { passive: true });
    window.addEventListener("scroll", updateOverlayPosition, { passive: true, capture: true });
    window.addEventListener("resize", updateOverlayPosition, { passive: true });
    document.addEventListener("fullscreenchange", updateOverlayPosition);
    document.addEventListener("webkitfullscreenchange", updateOverlayPosition);
    setInterval(() => {
      if (!document.hidden && !overlayDismissedForPage && overlayState.topStream) {
        updateOverlayPosition();
      }
    }, 3000);
    browser.runtime.sendMessage({ type: "GET_OVERLAY_STATE" }).then((st) => {
      if (st && st.type === "OVERLAY_STATE") {
        overlayState = {
          topStream: st.topStream || null,
          subtitles: st.subtitles || [],
          embeddedSegments: Array.isArray(st.embeddedSegments) ? st.embeddedSegments : [],
          chapterTrackUrl: st.chapterTrackUrl || "",
          device: st.device || null
        };
        rebuildOverlayDeepLink();
        updateOverlayPosition();
      }
    }).catch(() => {});
  }

  // Listen for commands from popup/background
  browser.runtime.onMessage.addListener((msg) => {
    if (!msg || typeof msg !== "object") return;
    if (msg.type === "SHIELD_UPDATED") {
      applyShield(!!msg.enabled);
    } else if (msg.type === "RESCAN") {
      window.dispatchEvent(new CustomEvent(EVENT_CMD, { detail: { type: "RESCAN" } }));
      if (isTopFrame) updateOverlayPosition();
    } else if (msg.type === "SPA_RESET") {
      window.dispatchEvent(new CustomEvent(EVENT_CMD, { detail: { type: "SPA_RESET" } }));
      if (isTopFrame) {
        overlayDismissedForPage = false;
        overlayState = { topStream: null, subtitles: [], embeddedSegments: [], chapterTrackUrl: "", device: overlayState.device };
        preparedOverlayDeepLink = "";
        preparedOverlayKey = "";
        updateOverlayPosition();
      }
    } else if (msg.type === "OVERLAY_STATE" && isTopFrame) {
      overlayState = {
        topStream: msg.topStream || null,
        subtitles: Array.isArray(msg.subtitles) ? msg.subtitles : [],
        embeddedSegments: Array.isArray(msg.embeddedSegments) ? msg.embeddedSegments : [],
        chapterTrackUrl: msg.chapterTrackUrl || "",
        device: msg.device || null
      };
      rebuildOverlayDeepLink();
      updateOverlayPosition();
    } else if (msg.type === "GET_PAGE_META" && isTopFrame) {
      return Promise.resolve({
        title: getBestPageTitle(),
        artworkUrl: getBestArtworkURL(),
        pageMeta: getBestPageMeta()
      });
    } else if (msg.type === "OPEN_SAFARICAST" && isTopFrame && typeof msg.url === "string" && msg.url.startsWith("safaricast://")) {
      // Trigger synchronously (no setTimeout) so Safari preserves user activation for custom URL schemes
      triggerDeepLinkSync(msg.url);
      return Promise.resolve({ opened: true });
    }
  });
})();
