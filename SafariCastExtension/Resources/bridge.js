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
    // 1. Active <video poster="..."> (prefer active modal <dialog> first so obscured background videos don't override)
    const modalDialog = isTopFrame ? findActiveModalDialog() : null;
    if (modalDialog && typeof modalDialog.querySelectorAll === "function") {
      const modalVideos = modalDialog.querySelectorAll("video[poster]");
      for (const v of modalVideos) {
        const u = toAbsHttpUrl(v.getAttribute("poster"));
        if (u) return u;
      }
    }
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

    if (detail.kind === "quality_variants" && Array.isArray(detail.variants)) {
      browser.runtime.sendMessage({
        type: "QUALITY_VARIANTS",
        group: {
          anchorUrl: detail.anchorUrl || "",
          variants: detail.variants,
          frameUrl: location.href
        }
      }).catch(() => {});
      return;
    }

    if (detail.kind === "quality_manifest" && detail.url && detail.inlineManifest) {
      browser.runtime.sendMessage({
        type: "QUALITY_MANIFEST",
        manifest: {
          url: detail.url,
          finalUrl: detail.finalUrl || detail.url,
          label: detail.label || "",
          width: detail.width || 0,
          height: detail.height || 0,
          duration: detail.duration || 0,
          inlineManifest: detail.inlineManifest,
          frameUrl: location.href
        }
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
  // On-Video Floating Cast Button + Device Confirmation Modal (Top Frame Only)
  // -------------------------------------------------------
  const LOCAL_DEVICE_ID = "__local__";
  const LOCAL_DEVICE_NAME = "SharePlay (This Device)";

  let overlayDismissedForPage = false;
  let overlayState = { topStream: null, subtitles: [], embeddedSegments: [], chapterTrackUrl: "", device: null };
  let overlayHostEl = null;
  let overlayBtnEl = null;
  let overlayLabelEl = null;
  let overlayDimTimer = null;

  // Confirmation modal state
  let modalBackdropEl = null;
  let modalTitleEl = null;
  let modalMetaEl = null;
  let modalStatusDotEl = null;
  let modalStatusTextEl = null;
  let modalDeviceListEl = null;
  let modalConfirmBtnEl = null;
  let modalOpen = false;
  let modalSnapshot = null;
  let modalDevices = [];
  let modalLastDeviceId = "";
  let modalScanning = false;
  let modalDiscoveryError = "";
  let modalDevicesFromCache = false;
  let modalScanSeq = 0;
  let modalFreshScanResolved = false;
  let modalChosenDevice = null;
  let modalUserPickedDevice = false;
  let preparedModalDeepLink = "";
  let preparedModalKey = "";
  let modalBuildSeq = 0;

  function formatOverlayDuration(sec) {
    if (!sec || !Number.isFinite(sec) || sec <= 0) return "";
    const total = Math.round(sec);
    const h = Math.floor(total / 3600);
    const m = Math.floor((total % 3600) / 60);
    const s = String(total % 60).padStart(2, "0");
    return h > 0 ? `${h}:${String(m).padStart(2, "0")}:${s}` : `${m}:${s}`;
  }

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
          setTimeout(() => reject(new Error("timeout")), 1500)
        );
        return await Promise.race([compressPromise, timeoutPromise]);
      } catch (_) {}
    }
    let fallbackJson = jsonStr;
    if (fallbackJson.length > 60000 && obj && typeof obj === "object") {
      const stripped = { ...obj, inlineManifest: null, inlineAudioManifest: null };
      if (Array.isArray(stripped.audioTracks)) {
        stripped.audioTracks = stripped.audioTracks.map((t) => (t && typeof t === "object" ? { ...t, inlineManifest: null } : t));
      }
      if (Array.isArray(stripped.qualityTracks)) {
        stripped.qualityTracks = stripped.qualityTracks.map((q) => (q && typeof q === "object" ? { ...q, inlineManifest: null } : q));
      }
      fallbackJson = JSON.stringify(stripped);
    }
    return `p=${bytesToBase64URL(new TextEncoder().encode(fallbackJson))}`;
  }

  function triggerDeepLinkSync(url) {
    if (!url || !url.startsWith("safaricast://")) return;
    try {
      const a = document.createElement("a");
      a.href = url;
      a.hidden = true;
      a.style.display = "none";
      // Append inside active modal <dialog> when one is open so anchor activation is never blocked by modal inertness
      const container = findActiveModalDialog() || document.body || document.documentElement;
      container.appendChild(a);
      a.click();
      setTimeout(() => a.remove(), 500);
    } catch (_) {
      window.location.href = url;
    }
  }

  function snapshotOverlayStream() {
    const s = overlayState.topStream;
    if (!s) return null;
    const title = getBestPageTitle() || s.title || "Web Video";
    const artwork = getBestArtworkURL() || s.artworkUrl || "";
    const subtitles = Array.isArray(overlayState.subtitles) ? overlayState.subtitles.slice(0, 12) : [];
    const embeddedSegments = Array.isArray(overlayState.embeddedSegments) ? overlayState.embeddedSegments.slice(0, 16) : [];
    const chapterTrackUrl = overlayState.chapterTrackUrl || "";
    const domMeta = getBestPageMeta();
    let pageMeta = domMeta ? { ...domMeta } : {};
    if (embeddedSegments.length) pageMeta.embeddedSegments = embeddedSegments;
    if (chapterTrackUrl) pageMeta.chapterTrackURL = chapterTrackUrl;
    if (!Object.keys(pageMeta).length) pageMeta = null;
    return {
      stream: s,
      title,
      artwork,
      subtitles,
      embeddedSegments,
      chapterTrackUrl,
      pageMeta
    };
  }

  function modalDeepLinkKey(snap, device) {
    if (!snap || !snap.stream) return "";
    const s = snap.stream;
    const devId = device ? device.id : "";
    const subSig = snap.subtitles.map((x) => `${x.url}|${x.language || ""}|${x.label || ""}`).join(",");
    const audioSig = Array.isArray(s.audioTracks)
      ? s.audioTracks.map((t) => `${t ? t.url : ""}:${t ? t.label : ""}:${(t && t.inlineManifest) ? t.inlineManifest.length : 0}`).join(",")
      : "";
    const qualSig = Array.isArray(s.qualityTracks)
      ? s.qualityTracks.map((q) => `${q ? q.url : ""}:${q ? q.label : ""}:${(q && q.inlineManifest) ? q.inlineManifest.length : 0}`).join(",")
      : "";
    return `${s.url}|${snap.title}|${snap.artwork}|${s.resolution || ""}|${devId}|${subSig}|${snap.embeddedSegments.length}|${snap.chapterTrackUrl}|${(s.inlineManifest || "").length}|${(s.inlineAudioManifest || "").length}|${audioSig}|${qualSig}`;
  }

  async function buildModalDeepLink(snap, device) {
    const s = snap.stream;
    const payload = {
      url: s.url,
      title: snap.title,
      artworkURL: snap.artwork || null,
      contentType: s.contentType,
      referer: s.referer,
      userAgent: s.userAgent,
      cookies: s.cookies,
      subtitles: snap.subtitles,
      audioTracks: Array.isArray(s.audioTracks) && s.audioTracks.length ? s.audioTracks.slice(0, 6) : null,
      qualityTracks: Array.isArray(s.qualityTracks) && s.qualityTracks.length > 1 ? s.qualityTracks.slice(0, 6) : null,
      duration: s.duration || null,
      resolution: s.resolution || null,
      deviceId: device ? device.id : null,
      deviceName: device ? device.name : null,
      inlineManifest: s.inlineManifest || null,
      inlineAudioManifest: s.inlineAudioManifest || null,
      audioBaseURL: s.audioBaseUrl || null,
      audioPlaylistURL: s.audioPlaylistUrl || null,
      pageMeta: snap.pageMeta
    };
    const param = await encodeOverlayPayloadParam(payload);
    return `safaricast://cast?${param}`;
  }

  async function prebuildModalDeepLink(snap, device) {
    if (!snap || !device) {
      modalBuildSeq += 1;
      preparedModalDeepLink = "";
      preparedModalKey = "";
      return;
    }
    const key = modalDeepLinkKey(snap, device);
    if (key === preparedModalKey && preparedModalDeepLink) return;
    preparedModalDeepLink = "";
    preparedModalKey = "";
    const buildSeq = ++modalBuildSeq;
    try {
      const built = await buildModalDeepLink(snap, device);
      if (buildSeq !== modalBuildSeq) return;
      preparedModalDeepLink = built;
      preparedModalKey = key;
    } catch (_) {
      if (buildSeq === modalBuildSeq) {
        preparedModalDeepLink = "";
        preparedModalKey = "";
      }
    }
  }

  const HOST_CSS_RESET = "all:initial !important;display:block !important;position:fixed !important;margin:0 !important;padding:0 !important;border:0 !important;min-width:0 !important;min-height:0 !important;max-width:none !important;max-height:none !important;background:transparent !important;box-shadow:none !important;opacity:1 !important;visibility:visible !important;transform:none !important;filter:none !important;backdrop-filter:none !important;-webkit-backdrop-filter:none !important;clip-path:none !important;overflow:visible !important;z-index:2147483647 !important;pointer-events:none !important;";
  const HOST_CSS_BASE = `${HOST_CSS_RESET}top:0 !important;left:0 !important;width:0 !important;height:0 !important;`;
  const HOST_CSS_TOP_LAYER = `${HOST_CSS_RESET}inset:0 !important;width:100% !important;height:100% !important;`;
  const OVERLAY_BACKDROP_SUPPRESS_CSS = `
    #safaricast-video-overlay-host::backdrop {
      display: none !important;
      background: transparent !important;
      backdrop-filter: none !important;
      -webkit-backdrop-filter: none !important;
      pointer-events: none !important;
    }
  `;

  let overlayHostStyleMode = "";
  let overlayBackdropStyleEl = null;
  const modalOpenOrder = typeof WeakMap !== "undefined" ? new WeakMap() : null;
  let modalOpenSeq = 0;

  function ensureOverlayBackdropStyle() {
    if (overlayBackdropStyleEl && overlayBackdropStyleEl.isConnected !== false) return;
    const container = document.head || document.documentElement;
    if (!container || typeof document.createElement !== "function" || typeof container.appendChild !== "function") return;
    const st = document.createElement("style");
    st.id = "safaricast-overlay-host-style";
    st.textContent = OVERLAY_BACKDROP_SUPPRESS_CSS;
    container.appendChild(st);
    overlayBackdropStyleEl = st;
  }

  function applyOverlayHostStyle(mode) {
    if (!overlayHostEl || overlayHostStyleMode === mode) return;
    overlayHostStyleMode = mode;
    overlayHostEl.style.cssText = mode === "top" ? HOST_CSS_TOP_LAYER : HOST_CSS_BASE;
  }

  function pickTopmostDialog(list) {
    if (!list || !list.length) return null;
    if (list.length === 1) return list[0];
    let best = list[list.length - 1];
    let bestSeq = (modalOpenOrder && modalOpenOrder.get(best)) || 0;
    for (let i = 0; i < list.length; i++) {
      const d = list[i];
      const seq = (modalOpenOrder && modalOpenOrder.get(d)) || 0;
      if (seq > bestSeq) {
        bestSeq = seq;
        best = d;
      }
    }
    return best;
  }

  function findActiveModalDialog() {
    if (!document || typeof document.querySelectorAll !== "function") return null;
    try {
      const modals = document.querySelectorAll("dialog:modal");
      if (modals && modals.length > 0) {
        return pickTopmostDialog(modals);
      }
      return null;
    } catch (_) {
      // Fallback only for engines/mocks that throw on :modal pseudo-class
      try {
        const openDialogs = document.querySelectorAll("dialog[open]");
        if (openDialogs && openDialogs.length > 0) {
          return pickTopmostDialog(openDialogs);
        }
      } catch (_) {}
      return null;
    }
  }

  function syncOverlayHostMount(shouldPromoteTopLayer = false, forceRepromote = false) {
    if (!overlayHostEl || !document.documentElement) return;
    const modalDialog = findActiveModalDialog();
    const useModalMount = Boolean(modalDialog && shouldPromoteTopLayer);
    const desiredRoot = useModalMount ? modalDialog : document.documentElement;
    const needsMove = overlayHostEl.parentNode !== desiredRoot || overlayHostEl.isConnected === false;

    if (useModalMount) {
      ensureOverlayBackdropStyle();
      if (needsMove && typeof desiredRoot.appendChild === "function") {
        desiredRoot.appendChild(overlayHostEl);
      }
      if (typeof overlayHostEl.showPopover === "function") {
        try {
          if (typeof overlayHostEl.setAttribute === "function" && overlayHostEl.getAttribute("popover") !== "manual") {
            overlayHostEl.setAttribute("popover", "manual");
          }
          applyOverlayHostStyle("top");
          let isOpen = false;
          try { isOpen = typeof overlayHostEl.matches === "function" && overlayHostEl.matches(":popover-open"); } catch (_) {}
          if (isOpen && forceRepromote && typeof overlayHostEl.hidePopover === "function") {
            try { overlayHostEl.hidePopover(); isOpen = false; } catch (_) {}
          }
          if (!isOpen) {
            overlayHostEl.showPopover();
          }
          return;
        } catch (_) {
          // Never leave [popover] set if showPopover() failed, or UA CSS hides the host with display:none
          try { if (typeof overlayHostEl.removeAttribute === "function") overlayHostEl.removeAttribute("popover"); } catch (_) {}
        }
      }
      applyOverlayHostStyle("base");
      return;
    }

    if (typeof overlayHostEl.hidePopover === "function") {
      try {
        let isOpen = false;
        try { isOpen = typeof overlayHostEl.matches === "function" && overlayHostEl.matches(":popover-open"); } catch (_) {}
        if (isOpen) overlayHostEl.hidePopover();
      } catch (_) {}
    }
    try {
      if (typeof overlayHostEl.hasAttribute === "function" && overlayHostEl.hasAttribute("popover")) {
        overlayHostEl.removeAttribute("popover");
      }
    } catch (_) {}
    applyOverlayHostStyle("base");
    if (needsMove && typeof desiredRoot.appendChild === "function") {
      desiredRoot.appendChild(overlayHostEl);
    }
  }

  function findBestPlayerRectInRoot(root, vw, vh) {
    if (!root || typeof root.querySelectorAll !== "function") return null;

    // 1. Largest visible <video> in this root
    let bestRect = null;
    let bestArea = 0;
    const videos = root.querySelectorAll("video");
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

    const iframes = root.querySelectorAll("iframe");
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

  function findBestPlayerRect() {
    const vw = window.innerWidth || 0;
    const vh = window.innerHeight || 0;
    if (!vw || !vh) return null;

    // When a modal <dialog> is open (e.g., showModal() streaming players), search inside it first
    // so obscured background promo videos cannot steal the Cast button from the active modal player.
    const modalDialog = findActiveModalDialog();
    if (modalDialog) {
      const modalRect = findBestPlayerRectInRoot(modalDialog, vw, vh);
      if (modalRect) return modalRect;
    }
    return findBestPlayerRectInRoot(document, vw, vh);
  }

  function bumpOverlayOpacity() {
    if (!overlayBtnEl) return;
    overlayBtnEl.classList.remove("dimmed");
    clearTimeout(overlayDimTimer);
    overlayDimTimer = setTimeout(() => {
      if (overlayBtnEl && !modalOpen) overlayBtnEl.classList.add("dimmed");
    }, 4500);
  }

  function updateModalConfirmButton() {
    if (!modalConfirmBtnEl) return;
    if (!modalChosenDevice) {
      modalConfirmBtnEl.disabled = true;
      modalConfirmBtnEl.classList.remove("local-mode");
      modalConfirmBtnEl.textContent = "Select a Device";
      return;
    }
    modalConfirmBtnEl.disabled = false;
    const isLocal = modalChosenDevice.id === LOCAL_DEVICE_ID;
    modalConfirmBtnEl.classList.toggle("local-mode", isLocal);
    if (isLocal) {
      modalConfirmBtnEl.textContent = "Watch with SharePlay";
    } else {
      modalConfirmBtnEl.textContent = `Cast to ${modalChosenDevice.name}`;
    }
  }

  function renderModalDeviceList() {
    if (!modalDeviceListEl || !modalStatusDotEl || !modalStatusTextEl) return;

    modalStatusDotEl.className = modalScanning ? "sc-dot scanning" : "sc-dot ready";
    if (modalScanning) {
      modalStatusTextEl.textContent = modalDevices.length
        ? "Refreshing TVs on Wi-Fi…"
        : "Scanning Wi-Fi for TVs…";
    } else if (modalDiscoveryError) {
      modalStatusTextEl.textContent = modalDevices.length
        ? "Local Network unavailable — showing saved TVs"
        : "Open SafariCast once to allow Local Network";
    } else if (modalDevices.length > 0 && modalDevicesFromCache) {
      modalStatusTextEl.textContent = "Showing saved TVs — tap ↻ to rescan";
    } else if (modalDevices.length > 0) {
      modalStatusTextEl.textContent = "Choose a device, then confirm to open SafariCast";
    } else {
      modalStatusTextEl.textContent = "No TVs found on Wi-Fi yet";
    }

    const targets = [
      ...modalDevices.map((d) => ({
        id: d.id,
        name: d.name,
        sub: d.model || "Chromecast / Google TV",
        isLocal: false
      })),
      {
        id: LOCAL_DEVICE_ID,
        name: LOCAL_DEVICE_NAME,
        sub: "Watch on this device or with FaceTime",
        isLocal: true
      }
    ];

    if (modalChosenDevice && !targets.some((t) => t.id === modalChosenDevice.id)) {
      modalChosenDevice = null;
      preparedModalDeepLink = "";
      preparedModalKey = "";
    }

    // Pre-select last-used device if available (never overriding an explicit tap)
    if (!modalUserPickedDevice && !modalChosenDevice && modalLastDeviceId) {
      const match = targets.find((t) => t.id === modalLastDeviceId);
      if (match) {
        modalChosenDevice = { id: match.id, name: match.name };
        if (modalSnapshot) {
          prebuildModalDeepLink(modalSnapshot, modalChosenDevice);
        }
      }
    }

    modalDeviceListEl.innerHTML = "";
    for (const target of targets) {
      const isSelected = Boolean(modalChosenDevice && modalChosenDevice.id === target.id);
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = `sc-dev-opt${isSelected ? " selected" : ""}${target.isLocal ? " local-option" : ""}`;
      btn.setAttribute("role", "radio");
      btn.setAttribute("aria-checked", isSelected ? "true" : "false");

      const radio = document.createElement("span");
      radio.className = "sc-dev-radio";
      radio.textContent = isSelected ? "✓" : "";

      const meta = document.createElement("span");
      meta.className = "sc-dev-meta";

      const nameRow = document.createElement("span");
      nameRow.className = "sc-dev-name-row";

      const nameEl = document.createElement("span");
      nameEl.className = "sc-dev-name";
      nameEl.textContent = target.name;
      nameRow.appendChild(nameEl);

      if (modalLastDeviceId && target.id === modalLastDeviceId) {
        const badge = document.createElement("span");
        badge.className = "sc-last-badge";
        badge.textContent = "Last used";
        nameRow.appendChild(badge);
      }

      const subEl = document.createElement("span");
      subEl.className = "sc-dev-sub";
      subEl.textContent = target.sub;

      meta.appendChild(nameRow);
      meta.appendChild(subEl);
      btn.appendChild(radio);
      btn.appendChild(meta);

      btn.addEventListener("click", (ev) => {
        ev.preventDefault();
        ev.stopPropagation();
        modalUserPickedDevice = true;
        modalChosenDevice = { id: target.id, name: target.name };
        renderModalDeviceList();
        if (modalSnapshot) {
          prebuildModalDeepLink(modalSnapshot, modalChosenDevice);
        }
      });

      modalDeviceListEl.appendChild(btn);
    }

    updateModalConfirmButton();
  }

  function renderModalStreamHeader(snap) {
    if (modalTitleEl) modalTitleEl.textContent = snap.title || "Web Video";
    if (modalMetaEl) {
      modalMetaEl.innerHTML = "";
      const s = snap.stream;
      const pills = [];
      if (s.format) pills.push(s.format);
      if (s.resolution) pills.push(s.resolution);
      const dur = formatOverlayDuration(s.duration);
      if (dur) pills.push(dur);
      if (snap.subtitles.length > 0) pills.push(`CC (${snap.subtitles.length})`);
      for (const label of pills) {
        const span = document.createElement("span");
        span.className = "sc-pill";
        span.textContent = label;
        modalMetaEl.appendChild(span);
      }
    }
  }

  function refreshModalDevices() {
    const seq = ++modalScanSeq;
    modalScanning = true;
    modalDiscoveryError = "";
    renderModalDeviceList();
    browser.runtime.sendMessage({ type: "DISCOVER_DEVICES" }).then((resp) => {
      if (seq !== modalScanSeq) return;
      modalFreshScanResolved = true;
      if (resp && Array.isArray(resp.devices)) {
        modalDevices = resp.devices;
      }
      if (resp && resp.lastDevice && resp.lastDevice.id) {
        modalLastDeviceId = resp.lastDevice.id;
      }
      modalDevicesFromCache = Boolean(resp && resp.fromCache);
      modalDiscoveryError = (resp && resp.error) ? String(resp.error) : "";
      modalScanning = false;
      if (modalOpen) renderModalDeviceList();
    }).catch(() => {
      if (seq !== modalScanSeq) return;
      modalScanning = false;
      if (modalOpen) renderModalDeviceList();
    });
  }

  function closeConfirmModal() {
    modalOpen = false;
    modalSnapshot = null;
    modalChosenDevice = null;
    modalUserPickedDevice = false;
    modalScanSeq += 1;
    modalScanning = false;
    modalBuildSeq += 1;
    preparedModalDeepLink = "";
    preparedModalKey = "";
    if (modalBackdropEl) modalBackdropEl.classList.remove("open");
    syncOverlayHostMount(Boolean(overlayBtnEl && overlayBtnEl.classList.contains("visible")));
  }

  function openConfirmModal() {
    const snap = snapshotOverlayStream();
    if (!snap) return;
    ensureOverlayMounted();
    if (!modalBackdropEl) return;
    syncOverlayHostMount(true, true);

    modalOpen = true;
    modalSnapshot = snap;
    modalChosenDevice = null;
    modalUserPickedDevice = false;
    modalFreshScanResolved = false;
    modalBuildSeq += 1;
    preparedModalDeepLink = "";
    preparedModalKey = "";

    renderModalStreamHeader(snap);

    modalBackdropEl.classList.add("open");
    renderModalDeviceList();

    const openScanBaseline = modalScanSeq;
    browser.runtime.sendMessage({ type: "GET_CAST_DEVICES" }).then((cached) => {
      if (!modalOpen || modalFreshScanResolved || modalScanSeq !== openScanBaseline + 1) return;
      if (cached && Array.isArray(cached.devices) && cached.devices.length > 0) {
        modalDevices = cached.devices;
        modalDevicesFromCache = true;
      }
      if (cached && cached.lastDevice && cached.lastDevice.id) {
        modalLastDeviceId = cached.lastDevice.id;
      }
      renderModalDeviceList();
    }).catch(() => {});

    refreshModalDevices();
  }

  function handleModalConfirm(ev) {
    ev.preventDefault();
    ev.stopPropagation();
    if (!modalSnapshot || !modalChosenDevice) return;
    const snap = modalSnapshot;
    const dev = modalChosenDevice;
    const key = modalDeepLinkKey(snap, dev);
    const readyLink = (key === preparedModalKey && preparedModalDeepLink) ? preparedModalDeepLink : "";

    modalLastDeviceId = dev.id;
    browser.runtime.sendMessage({
      type: "SAVE_LAST_DEVICE",
      device: { id: dev.id, name: dev.name }
    }).catch(() => {});

    closeConfirmModal();

    if (readyLink) {
      // Synchronous call preserves iOS Safari user activation for safaricast://
      triggerDeepLinkSync(readyLink);
    } else {
      buildModalDeepLink(snap, dev).then((link) => {
        if (link) triggerDeepLinkSync(link);
      }).catch(() => {});
    }
  }

  function ensureOverlayMounted() {
    if (overlayHostEl || !document.documentElement) return;
    const hostEl = document.createElement("safaricast-overlay-host");
    hostEl.id = "safaricast-video-overlay-host";
    hostEl.style.cssText = HOST_CSS_BASE;
    overlayHostStyleMode = "base";
    const shadow = hostEl.attachShadow({ mode: "closed" });

    const style = document.createElement("style");
    style.textContent = `
      * { box-sizing: border-box; }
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

      .sc-backdrop {
        position: fixed;
        inset: 0;
        display: none;
        align-items: center;
        justify-content: center;
        padding: 16px;
        background: rgba(0, 0, 0, 0.56);
        -webkit-backdrop-filter: blur(5px);
        backdrop-filter: blur(5px);
        pointer-events: auto;
        font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
        color: #F3F4F6;
        z-index: 2147483647;
      }
      .sc-backdrop.open { display: flex; }
      .sc-modal {
        width: min(360px, calc(100vw - 32px));
        max-height: min(84vh, 580px);
        background: #171922;
        border: 1px solid rgba(255, 255, 255, 0.14);
        border-radius: 18px;
        box-shadow: 0 20px 50px rgba(0, 0, 0, 0.55);
        padding: 14px;
        display: flex;
        flex-direction: column;
        gap: 10px;
        color: #F3F4F6;
      }
      .sc-m-head {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 8px;
      }
      .sc-m-title {
        font-size: 15px;
        font-weight: 700;
        letter-spacing: -0.01em;
      }
      .sc-m-head-btns {
        display: inline-flex;
        align-items: center;
        gap: 6px;
      }
      .sc-m-icon-btn {
        border: 1px solid rgba(255, 255, 255, 0.14);
        background: rgba(255, 255, 255, 0.06);
        color: #E5E7EB;
        border-radius: 8px;
        font-size: 14px;
        font-weight: 700;
        width: 30px;
        height: 28px;
        display: inline-flex;
        align-items: center;
        justify-content: center;
        cursor: pointer;
      }
      .sc-m-stream {
        border: 1px solid rgba(255, 255, 255, 0.1);
        background: rgba(255, 255, 255, 0.04);
        border-radius: 12px;
        padding: 9px 11px;
        display: flex;
        flex-direction: column;
        gap: 6px;
      }
      .sc-m-stream-title {
        font-size: 13px;
        font-weight: 600;
        line-height: 1.3;
        display: -webkit-box;
        -webkit-line-clamp: 2;
        -webkit-box-orient: vertical;
        overflow: hidden;
      }
      .sc-m-pills {
        display: flex;
        flex-wrap: wrap;
        gap: 5px;
      }
      .sc-pill {
        font-size: 10px;
        font-weight: 700;
        padding: 2px 6px;
        border-radius: 6px;
        background: rgba(255, 255, 255, 0.08);
        border: 1px solid rgba(255, 255, 255, 0.1);
        font-family: ui-monospace, SFMono-Regular, monospace;
        color: #D1D5DB;
      }
      .sc-status-row {
        display: flex;
        align-items: center;
        gap: 7px;
        padding: 0 2px;
      }
      .sc-dot {
        width: 8px;
        height: 8px;
        border-radius: 50%;
        background: #9CA3AF;
        flex-shrink: 0;
      }
      .sc-dot.ready { background: #22C55E; }
      .sc-dot.scanning { background: #3B82F6; }
      .sc-status-text {
        font-size: 11px;
        font-weight: 600;
        color: #9CA3AF;
      }
      .sc-dev-list {
        display: flex;
        flex-direction: column;
        gap: 7px;
        flex: 1;
        min-height: 0;
        overflow-y: auto;
        max-height: 290px;
        padding-right: 1px;
      }
      .sc-dev-opt {
        width: 100%;
        text-align: left;
        border: 1.5px solid rgba(255, 255, 255, 0.12);
        background: rgba(255, 255, 255, 0.05);
        color: #F3F4F6;
        border-radius: 12px;
        padding: 10px 11px;
        display: flex;
        align-items: center;
        gap: 10px;
        cursor: pointer;
        font-family: inherit;
        transition: border-color 0.14s ease, background 0.14s ease;
      }
      .sc-dev-opt.selected {
        border-color: #3B82F6;
        background: rgba(59, 130, 246, 0.16);
      }
      .sc-dev-opt.selected.local-option {
        border-color: #22C55E;
        background: rgba(34, 197, 94, 0.14);
      }
      .sc-dev-radio {
        width: 18px;
        height: 18px;
        border-radius: 50%;
        border: 1.5px solid #9CA3AF;
        display: inline-flex;
        align-items: center;
        justify-content: center;
        flex-shrink: 0;
        font-size: 11px;
        font-weight: 800;
        color: #FFFFFF;
      }
      .sc-dev-opt.selected .sc-dev-radio {
        border-color: #3B82F6;
        background: #3B82F6;
      }
      .sc-dev-opt.selected.local-option .sc-dev-radio {
        border-color: #22C55E;
        background: #22C55E;
      }
      .sc-dev-meta {
        min-width: 0;
        flex: 1;
        display: flex;
        flex-direction: column;
        gap: 2px;
      }
      .sc-dev-name-row {
        display: flex;
        align-items: center;
        gap: 6px;
      }
      .sc-dev-name {
        font-size: 13px;
        font-weight: 700;
        white-space: nowrap;
        overflow: hidden;
        text-overflow: ellipsis;
      }
      .sc-last-badge {
        font-size: 10px;
        font-weight: 700;
        padding: 1px 6px;
        border-radius: 999px;
        background: rgba(255, 255, 255, 0.12);
        color: #D1D5DB;
        flex-shrink: 0;
      }
      .sc-dev-sub {
        font-size: 11px;
        color: #9CA3AF;
        white-space: nowrap;
        overflow: hidden;
        text-overflow: ellipsis;
      }
      .sc-m-actions {
        display: flex;
        gap: 8px;
        margin-top: 2px;
      }
      .sc-btn-cancel {
        border: 1px solid rgba(255, 255, 255, 0.16);
        border-radius: 10px;
        background: rgba(255, 255, 255, 0.06);
        color: #F3F4F6;
        font-size: 13px;
        font-weight: 600;
        padding: 10px 14px;
        cursor: pointer;
        font-family: inherit;
      }
      .sc-btn-confirm {
        flex: 1;
        border: none;
        border-radius: 10px;
        background: #3B82F6;
        color: #FFFFFF;
        font-size: 13px;
        font-weight: 700;
        padding: 10px 12px;
        cursor: pointer;
        font-family: inherit;
        white-space: nowrap;
        overflow: hidden;
        text-overflow: ellipsis;
      }
      .sc-btn-confirm.local-mode { background: #16A34A; }
      .sc-btn-confirm:disabled { opacity: 0.42; cursor: not-allowed; }

      @media (prefers-color-scheme: light) {
        .sc-modal {
          background: #FFFFFF;
          border-color: rgba(0, 0, 0, 0.12);
          color: #111318;
        }
        .sc-m-icon-btn {
          border-color: rgba(0, 0, 0, 0.12);
          background: #F4F5F8;
          color: #111318;
        }
        .sc-m-stream {
          border-color: rgba(0, 0, 0, 0.1);
          background: #F4F5F8;
        }
        .sc-pill {
          background: #FFFFFF;
          border-color: rgba(0, 0, 0, 0.12);
          color: #374151;
        }
        .sc-status-text, .sc-dev-sub { color: #5C6370; }
        .sc-dev-opt {
          border-color: rgba(0, 0, 0, 0.12);
          background: #F4F5F8;
          color: #111318;
        }
        .sc-dev-opt.selected {
          border-color: #2563EB;
          background: rgba(37, 99, 235, 0.08);
        }
        .sc-dev-opt.selected.local-option {
          border-color: #16A34A;
          background: rgba(22, 163, 74, 0.08);
        }
        .sc-last-badge {
          background: rgba(0, 0, 0, 0.08);
          color: #5C6370;
        }
        .sc-btn-cancel {
          border-color: rgba(0, 0, 0, 0.14);
          background: #F4F5F8;
          color: #111318;
        }
        .sc-btn-confirm { background: #2563EB; }
      }
    `;

    const wrap = document.createElement("div");
    wrap.className = "sc-wrap";

    const castBtn = document.createElement("button");
    castBtn.className = "sc-cast-btn";
    castBtn.type = "button";
    castBtn.setAttribute("aria-label", "Choose a device to cast this video with SafariCast");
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
      openConfirmModal();
    });

    closeBtn.addEventListener("click", (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      overlayDismissedForPage = true;
      wrap.classList.remove("visible");
      closeConfirmModal();
    });

    wrap.appendChild(castBtn);
    wrap.appendChild(closeBtn);

    // Confirmation modal elements
    const backdrop = document.createElement("div");
    backdrop.className = "sc-backdrop";
    for (const evtName of ["pointerdown", "pointerup", "mousedown", "mouseup", "touchstart", "touchend"]) {
      backdrop.addEventListener(evtName, (ev) => ev.stopPropagation());
    }
    backdrop.addEventListener("click", (ev) => {
      if (ev.target === backdrop) {
        ev.preventDefault();
        ev.stopPropagation();
        closeConfirmModal();
      }
    });

    const modal = document.createElement("div");
    modal.className = "sc-modal";
    modal.setAttribute("role", "dialog");
    modal.setAttribute("aria-modal", "true");
    modal.setAttribute("aria-label", "Choose a device to cast to");
    modal.addEventListener("click", (ev) => ev.stopPropagation());

    const head = document.createElement("div");
    head.className = "sc-m-head";
    const heading = document.createElement("div");
    heading.className = "sc-m-title";
    heading.textContent = "Cast to Device";

    const headBtns = document.createElement("div");
    headBtns.className = "sc-m-head-btns";
    const scanBtn = document.createElement("button");
    scanBtn.className = "sc-m-icon-btn";
    scanBtn.type = "button";
    scanBtn.title = "Rescan TVs on Wi-Fi";
    scanBtn.setAttribute("aria-label", "Rescan TVs on Wi-Fi");
    scanBtn.textContent = "↻";
    scanBtn.addEventListener("click", (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      refreshModalDevices();
    });

    const modalCloseBtn = document.createElement("button");
    modalCloseBtn.className = "sc-m-icon-btn";
    modalCloseBtn.type = "button";
    modalCloseBtn.setAttribute("aria-label", "Close cast prompt");
    modalCloseBtn.textContent = "×";
    modalCloseBtn.addEventListener("click", (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      closeConfirmModal();
    });

    headBtns.appendChild(scanBtn);
    headBtns.appendChild(modalCloseBtn);
    head.appendChild(heading);
    head.appendChild(headBtns);

    const streamBox = document.createElement("div");
    streamBox.className = "sc-m-stream";
    const streamTitle = document.createElement("div");
    streamTitle.className = "sc-m-stream-title";
    streamTitle.textContent = "Web Video";
    const streamMeta = document.createElement("div");
    streamMeta.className = "sc-m-pills";
    streamBox.appendChild(streamTitle);
    streamBox.appendChild(streamMeta);

    const statusRow = document.createElement("div");
    statusRow.className = "sc-status-row";
    const statusDot = document.createElement("span");
    statusDot.className = "sc-dot scanning";
    const statusText = document.createElement("span");
    statusText.className = "sc-status-text";
    statusText.textContent = "Scanning Wi-Fi for TVs…";
    statusRow.appendChild(statusDot);
    statusRow.appendChild(statusText);

    const devList = document.createElement("div");
    devList.className = "sc-dev-list";
    devList.setAttribute("role", "radiogroup");
    devList.setAttribute("aria-label", "Available Cast Devices");

    const actions = document.createElement("div");
    actions.className = "sc-m-actions";
    const cancelBtn = document.createElement("button");
    cancelBtn.className = "sc-btn-cancel";
    cancelBtn.type = "button";
    cancelBtn.textContent = "Cancel";
    cancelBtn.addEventListener("click", (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      closeConfirmModal();
    });

    const confirmBtn = document.createElement("button");
    confirmBtn.className = "sc-btn-confirm";
    confirmBtn.type = "button";
    confirmBtn.disabled = true;
    confirmBtn.textContent = "Select a Device";
    confirmBtn.addEventListener("click", handleModalConfirm);

    actions.appendChild(cancelBtn);
    actions.appendChild(confirmBtn);

    modal.appendChild(head);
    modal.appendChild(streamBox);
    modal.appendChild(statusRow);
    modal.appendChild(devList);
    modal.appendChild(actions);
    backdrop.appendChild(modal);

    shadow.appendChild(style);
    shadow.appendChild(wrap);
    shadow.appendChild(backdrop);

    overlayHostEl = hostEl;
    overlayBtnEl = wrap;
    overlayLabelEl = castBtn.querySelector(".sc-lbl");
    modalBackdropEl = backdrop;
    modalTitleEl = streamTitle;
    modalMetaEl = streamMeta;
    modalStatusDotEl = statusDot;
    modalStatusTextEl = statusText;
    modalDeviceListEl = devList;
    modalConfirmBtnEl = confirmBtn;
    syncOverlayHostMount(true);
  }

  function updateOverlayPosition(forceRepromote = false) {
    if (!isTopFrame) return;
    const inFullscreen = !!(document.fullscreenElement || document.webkitFullscreenElement);
    if (inFullscreen && modalOpen) closeConfirmModal();
    if (document.hidden || inFullscreen || overlayDismissedForPage || !overlayState.topStream) {
      if (overlayBtnEl) overlayBtnEl.classList.remove("visible");
      syncOverlayHostMount(modalOpen, forceRepromote && modalOpen);
      return;
    }
    const rect = findBestPlayerRect();
    if (!rect) {
      if (overlayBtnEl) overlayBtnEl.classList.remove("visible");
      syncOverlayHostMount(modalOpen, forceRepromote && modalOpen);
      return;
    }
    ensureOverlayMounted();
    if (!overlayBtnEl) return;
    syncOverlayHostMount(true, forceRepromote);

    if (overlayLabelEl) {
      overlayLabelEl.textContent = "Cast";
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
    const onOverlayReposition = () => updateOverlayPosition(false);
    window.addEventListener("hashchange", () => {
      browser.runtime.sendMessage({ type: "SPA_NAV", url: location.href }).catch(() => {});
    }, { passive: true });
    window.addEventListener("keydown", (ev) => {
      if (modalOpen && ev.key === "Escape") {
        if (typeof ev.preventDefault === "function") ev.preventDefault();
        if (typeof ev.stopImmediatePropagation === "function") ev.stopImmediatePropagation();
        else if (typeof ev.stopPropagation === "function") ev.stopPropagation();
        closeConfirmModal();
      }
    }, true);
    document.addEventListener("cancel", (ev) => {
      if (modalOpen) {
        if (typeof ev.preventDefault === "function") ev.preventDefault();
        closeConfirmModal();
      }
    }, true);
    window.addEventListener("scroll", onOverlayReposition, { passive: true, capture: true });
    window.addEventListener("resize", onOverlayReposition, { passive: true });
    document.addEventListener("fullscreenchange", onOverlayReposition);
    document.addEventListener("webkitfullscreenchange", onOverlayReposition);
    document.addEventListener("close", onOverlayReposition, true);
    if (typeof MutationObserver === "function" && document.documentElement) {
      try {
        const dialogObserver = new MutationObserver((mutations) => {
          let dialogToggled = false;
          let dialogOpened = false;
          for (let i = 0; i < mutations.length; i++) {
            const target = mutations[i] && mutations[i].target;
            if (!target || typeof target.tagName !== "string" || target.tagName.toUpperCase() !== "DIALOG") continue;
            dialogToggled = true;
            if (typeof target.hasAttribute === "function" && target.hasAttribute("open")) {
              dialogOpened = true;
              if (modalOpenOrder) modalOpenOrder.set(target, ++modalOpenSeq);
            }
          }
          if (dialogToggled) updateOverlayPosition(dialogOpened);
        });
        dialogObserver.observe(document.documentElement, {
          subtree: true,
          attributes: true,
          attributeFilter: ["open"]
        });
      } catch (_) {}
    }
    setInterval(() => {
      if (overlayHostEl && overlayHostEl.isConnected === false) {
        syncOverlayHostMount(modalOpen || Boolean(overlayBtnEl && overlayBtnEl.classList.contains("visible")));
      }
      if (!document.hidden && !overlayDismissedForPage && overlayState.topStream) {
        updateOverlayPosition(false);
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
        closeConfirmModal();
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
      if (modalOpen) {
        if (!overlayState.topStream) {
          closeConfirmModal();
        } else if (modalSnapshot && modalSnapshot.stream.url === overlayState.topStream.url) {
          const updatedSnap = snapshotOverlayStream();
          if (updatedSnap) {
            modalSnapshot = updatedSnap;
            renderModalStreamHeader(updatedSnap);
            if (modalChosenDevice) {
              prebuildModalDeepLink(modalSnapshot, modalChosenDevice);
            }
          }
        }
      }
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
