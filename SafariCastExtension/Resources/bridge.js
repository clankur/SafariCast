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
          frameUrl: location.href
        }
      }).catch(() => {});
      return;
    }

    if (detail.kind === "subtitle") {
      if (typeof detail.url !== "string" || !/^https?:\/\//i.test(detail.url)) return;
      browser.runtime.sendMessage({
        type: "SUBTITLE_CANDIDATE",
        subtitle: {
          url: detail.url,
          label: detail.label || "Subtitles",
          language: detail.language || "en",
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

  // Listen for commands from popup/background
  browser.runtime.onMessage.addListener((msg) => {
    if (!msg || typeof msg !== "object") return;
    if (msg.type === "SHIELD_UPDATED") {
      applyShield(!!msg.enabled);
    } else if (msg.type === "RESCAN") {
      window.dispatchEvent(new CustomEvent(EVENT_CMD, { detail: { type: "RESCAN" } }));
    } else if (msg.type === "SPA_RESET") {
      window.dispatchEvent(new CustomEvent(EVENT_CMD, { detail: { type: "SPA_RESET" } }));
    } else if (msg.type === "OPEN_SAFARICAST" && isTopFrame && typeof msg.url === "string" && msg.url.startsWith("safaricast://")) {
      // Trigger synchronously (no setTimeout) so Safari preserves user activation for custom URL schemes
      try {
        const a = document.createElement("a");
        a.href = msg.url;
        a.style.display = "none";
        (document.body || document.documentElement).appendChild(a);
        a.click();
        setTimeout(() => a.remove(), 500);
      } catch (_) {
        window.location.href = msg.url;
      }
      return Promise.resolve({ opened: true });
    }
  });
})();
