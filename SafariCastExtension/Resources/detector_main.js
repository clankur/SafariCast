(() => {
  if (window.__safariCastMainInstalled) return;
  window.__safariCastMainInstalled = true;

  // Frozen native references before page scripts can tamper with them
  const origFetch = window.fetch ? window.fetch.bind(window) : null;
  const origXHROpen = XMLHttpRequest.prototype.open;
  const origXHRSend = XMLHttpRequest.prototype.send;
  const origWindowOpen = window.open ? window.open.bind(window) : null;
  const origVideoSrcDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, "src");

  // Communication channel between MAIN world and isolated bridge.js
  const EVENT_OUT = "safaricast:candidate:v1";
  const EVENT_CMD = "safaricast:cmd:v1";

  let shieldEnabled = true;
  let lastInteractionAt = 0;
  let shieldBlockCount = 0;
  const seenUrls = new Set();

  function emit(detail) {
    try {
      window.dispatchEvent(new CustomEvent(EVENT_OUT, { detail }));
    } catch (_) {}
  }

  function recordInteraction() {
    lastInteractionAt = Date.now();
  }
  window.addEventListener("pointerdown", recordInteraction, true);
  window.addEventListener("touchstart", recordInteraction, true);
  window.addEventListener("click", recordInteraction, true);

  window.addEventListener(EVENT_CMD, (e) => {
    const d = e && e.detail;
    if (!d) return;
    if (d.type === "SET_SHIELD") {
      shieldEnabled = !!d.enabled;
    } else if (d.type === "RESCAN") {
      scanDOMVideos();
      scanPerformanceResources();
    }
  });

  // -------------------------------------------------------
  // uBO-style Anti-Popunder & Invisible Clickjack Killer
  // -------------------------------------------------------
  if (origWindowOpen) {
    try {
      window.open = function (url, target, features) {
        if (shieldEnabled) {
          const u = typeof url === "string" ? url.trim() : "";
          const isSameOrigin = (() => {
            try {
              return !u || new URL(u, location.href).origin === location.origin;
            } catch (_) {
              return false;
            }
          })();
          // Block third-party pop-unders and blank popup traps often bound to Play clicks
          if (!isSameOrigin || u === "" || u === "about:blank") {
            shieldBlockCount += 1;
            emit({ kind: "shield_block", reason: "popunder", url: u, count: shieldBlockCount });
            return null;
          }
        }
        return origWindowOpen(url, target, features);
      };
    } catch (_) {}
  }

  function removeClickjackOverlays() {
    if (!shieldEnabled || !document.body) return;
    const videos = document.querySelectorAll("video");
    if (!videos.length) return;
    const vw = window.innerWidth || 1;
    const vh = window.innerHeight || 1;

    const candidates = document.querySelectorAll("a, div, ins");
    for (let i = 0; i < candidates.length && i < 250; i++) {
      const el = candidates[i];
      if (el.contains(videos[0]) || el.tagName === "VIDEO") continue;
      const st = window.getComputedStyle(el);
      if (st.position !== "fixed" && st.position !== "absolute") continue;
      const z = parseInt(st.zIndex, 10);
      if (!Number.isFinite(z) || z < 999) continue;
      const rect = el.getBoundingClientRect();
      const coversLargeArea = rect.width >= vw * 0.55 && rect.height >= vh * 0.4;
      const looksInvisible =
        parseFloat(st.opacity) <= 0.05 ||
        ((st.backgroundColor === "rgba(0, 0, 0, 0)" || st.backgroundColor === "transparent") &&
          el.innerText.trim().length === 0 &&
          el.querySelectorAll("video, button, input, svg").length === 0);

      if (coversLargeArea && looksInvisible) {
        el.style.setProperty("pointer-events", "none", "important");
        el.style.setProperty("display", "none", "important");
        shieldBlockCount += 1;
        emit({ kind: "shield_block", reason: "clickjack_overlay", count: shieldBlockCount });
      }
    }
  }

  // -------------------------------------------------------
  // Video & Subtitle Classification + HLS Manifest Parsing
  // -------------------------------------------------------
  const SEGMENT_EXT_RE = /\.(ts|m4s|cmfv|cmfa|aac|mp3|jpg|jpeg|png|gif|webp|woff2?|css|js|svg|ico)(\?|$)/i;
  const MEDIA_EXT_RE = /\.(m3u8|mp4|mpd|webm|mov|m4v)(\?|$)/i;
  const SUB_EXT_RE = /\.(vtt|srt)(\?|$)/i;

  function toAbsURL(raw) {
    if (!raw || typeof raw !== "string") return null;
    const s = raw.trim();
    if (!s || s.startsWith("blob:") || s.startsWith("data:") || s.startsWith("javascript:")) return null;
    try {
      const u = new URL(s, location.href);
      if (u.protocol !== "http:" && u.protocol !== "https:") return null;
      return u.href;
    } catch (_) {
      return null;
    }
  }

  function parseM3U8(text, baseUrl) {
    if (!text || typeof text !== "string" || !text.includes("#EXTM3U")) return null;
    const isMaster = text.includes("#EXT-X-STREAM-INF");
    const isMedia = text.includes("#EXTINF");
    let maxHeight = 0;
    let duration = 0;
    const childUrls = [];
    let isAudioOnly = false;

    const lines = text.split(/\r?\n/);
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].trim();
      if (!line) continue;

      if (line.startsWith("#EXT-X-STREAM-INF:")) {
        const resMatch = line.match(/RESOLUTION=(\d+)x(\d+)/i);
        if (resMatch) {
          const h = parseInt(resMatch[2], 10);
          if (h > maxHeight) maxHeight = h;
        }
        // Next non-comment line is the child variant URL
        for (let j = i + 1; j < lines.length; j++) {
          const next = lines[j].trim();
          if (next && !next.startsWith("#")) {
            const abs = (() => {
              try { return new URL(next, baseUrl).href; } catch (_) { return null; }
            })();
            if (abs) childUrls.push(abs);
            break;
          }
        }
      } else if (line.startsWith("#EXTINF:")) {
        const num = parseFloat(line.slice(8).split(",")[0]);
        if (Number.isFinite(num) && num > 0) duration += num;
      } else if (line.startsWith("#EXT-X-MEDIA:") && /TYPE=SUBTITLES/i.test(line)) {
        const uriMatch = line.match(/URI="([^"]+)"/i);
        const nameMatch = line.match(/NAME="([^"]+)"/i);
        const langMatch = line.match(/LANGUAGE="([^"]+)"/i);
        if (uriMatch) {
          try {
            const subUrl = new URL(uriMatch[1], baseUrl).href;
            reportSubtitle(subUrl, nameMatch ? nameMatch[1] : "Subtitles", langMatch ? langMatch[1] : "en");
          } catch (_) {}
        }
      }
    }

    if (!isMaster && isMedia && /audio/i.test(baseUrl) && !/video/i.test(baseUrl)) {
      isAudioOnly = true;
    }

    return {
      isMaster,
      isMedia,
      isAudioOnly,
      maxHeight,
      duration: duration > 0 ? Math.round(duration) : 0,
      childUrls
    };
  }

  function reportSubtitle(rawUrl, label, language) {
    const url = toAbsURL(rawUrl);
    if (!url) return;
    emit({
      kind: "subtitle",
      url,
      label: label || "Subtitles",
      language: language || "en"
    });
  }

  function reportCandidate(rawUrl, meta = {}) {
    const url = toAbsURL(rawUrl);
    if (!url) return;
    if (SEGMENT_EXT_RE.test(url)) return;

    const isSub = SUB_EXT_RE.test(url) || (meta.contentType && /text\/vtt|subrip/i.test(meta.contentType));
    if (isSub) {
      reportSubtitle(url, meta.label || "Web Subtitles", meta.language || "en");
      return;
    }

    const ct = (meta.contentType || "").toLowerCase();
    const looksMedia =
      MEDIA_EXT_RE.test(url) ||
      ct.includes("mpegurl") ||
      ct.includes("video/") ||
      ct.includes("dash+xml") ||
      meta.fromVideoElement === true ||
      meta.isMaster === true ||
      meta.isMedia === true;

    if (!looksMedia) return;

    seenUrls.add(url);
    emit({
      kind: "video",
      url,
      contentType: meta.contentType || "",
      source: meta.source || "network",
      isMaster: !!meta.isMaster,
      isMedia: !!meta.isMedia,
      isAudioOnly: !!meta.isAudioOnly,
      childUrls: meta.childUrls || [],
      duration: meta.duration || 0,
      width: meta.width || 0,
      height: meta.height || meta.maxHeight || 0,
      isPlaying: !!meta.isPlaying,
      isMuted: !!meta.isMuted,
      isLoop: !!meta.isLoop,
      visibleArea: meta.visibleArea || 0,
      inAdContainer: !!meta.inAdContainer,
      lastInteractionAt,
      observedAt: Date.now()
    });
  }

  // -------------------------------------------------------
  // Network Hooks: fetch + XHR + PerformanceObserver
  // -------------------------------------------------------
  if (origFetch) {
    window.fetch = function (input, init) {
      const reqUrl = typeof input === "string" ? input : (input && input.url) || "";
      const p = origFetch(input, init);
      p.then((resp) => {
        try {
          const finalUrl = resp.url || reqUrl;
          const ct = (resp.headers && resp.headers.get("content-type")) || "";
          const lower = (finalUrl || "").toLowerCase();
          if (lower.includes(".m3u8") || ct.toLowerCase().includes("mpegurl")) {
            resp.clone().text().then((text) => {
              const parsed = parseM3U8(text, finalUrl);
              if (parsed) {
                reportCandidate(finalUrl, {
                  contentType: "application/x-mpegurl",
                  source: "fetch",
                  ...parsed
                });
              } else {
                reportCandidate(finalUrl, { contentType: "application/x-mpegurl", source: "fetch" });
              }
            }).catch(() => {});
          } else if (MEDIA_EXT_RE.test(finalUrl) || SUB_EXT_RE.test(finalUrl) || ct.toLowerCase().includes("video/")) {
            reportCandidate(finalUrl, { contentType: ct, source: "fetch" });
          }
        } catch (_) {}
      }).catch(() => {});
      return p;
    };
  }

  XMLHttpRequest.prototype.open = function (method, url) {
    this.__scUrl = typeof url === "string" ? url : "";
    return origXHROpen.apply(this, arguments);
  };

  XMLHttpRequest.prototype.send = function () {
    this.addEventListener("load", function () {
      try {
        const finalUrl = this.responseURL || this.__scUrl || "";
        const ct = this.getResponseHeader("content-type") || "";
        const lower = finalUrl.toLowerCase();
        if (lower.includes(".m3u8") || ct.toLowerCase().includes("mpegurl")) {
          const text = typeof this.responseText === "string" ? this.responseText : "";
          const parsed = parseM3U8(text, finalUrl);
          if (parsed) {
            reportCandidate(finalUrl, {
              contentType: "application/x-mpegurl",
              source: "xhr",
              ...parsed
            });
          } else {
            reportCandidate(finalUrl, { contentType: "application/x-mpegurl", source: "xhr" });
          }
        } else if (MEDIA_EXT_RE.test(finalUrl) || SUB_EXT_RE.test(finalUrl) || ct.toLowerCase().includes("video/")) {
          reportCandidate(finalUrl, { contentType: ct, source: "xhr" });
        }
      } catch (_) {}
    });
    return origXHRSend.apply(this, arguments);
  };

  if (origVideoSrcDesc && origVideoSrcDesc.set) {
    try {
      Object.defineProperty(HTMLMediaElement.prototype, "src", {
        configurable: true,
        enumerable: origVideoSrcDesc.enumerable,
        get: origVideoSrcDesc.get,
        set: function (val) {
          if (typeof val === "string") {
            reportCandidate(val, { fromVideoElement: true, source: "video_src" });
          }
          return origVideoSrcDesc.set.call(this, val);
        }
      });
    } catch (_) {}
  }

  function scanPerformanceResources() {
    try {
      const entries = performance.getEntriesByType("resource") || [];
      for (const entry of entries) {
        if (!entry || !entry.name) continue;
        if (MEDIA_EXT_RE.test(entry.name) || SUB_EXT_RE.test(entry.name)) {
          reportCandidate(entry.name, { source: "perf" });
        }
      }
    } catch (_) {}
  }

  try {
    const po = new PerformanceObserver((list) => {
      for (const entry of list.getEntries()) {
        if (entry && entry.name && (MEDIA_EXT_RE.test(entry.name) || SUB_EXT_RE.test(entry.name))) {
          reportCandidate(entry.name, { source: "perf" });
        }
      }
    });
    po.observe({ type: "resource", buffered: true });
  } catch (_) {}

  // -------------------------------------------------------
  // DOM <video> & <track> Scanner
  // -------------------------------------------------------
  const AD_CONTAINER_RE = /(ima-ad|ad-container|ad_container|vjs-ad|jw-flag-ads|preroll|sponsor-ad)/i;

  function isInsideAdContainer(el) {
    let cur = el;
    for (let depth = 0; cur && depth < 6; depth++) {
      const idClass = `${cur.id || ""} ${typeof cur.className === "string" ? cur.className : ""}`;
      if (AD_CONTAINER_RE.test(idClass)) return true;
      cur = cur.parentElement;
    }
    return false;
  }

  function inspectVideoElement(v) {
    const rect = v.getBoundingClientRect();
    const visibleArea = Math.max(0, Math.round(rect.width * rect.height));
    const isPlaying = !v.paused && !v.ended && v.currentTime > 0;
    const duration = Number.isFinite(v.duration) && v.duration > 0 ? Math.round(v.duration) : 0;
    const inAdContainer = isInsideAdContainer(v);

    // Emit frame playback telemetry (helps rank MSE/blob players that fetched .m3u8 via fetch/XHR)
    if (visibleArea > 0 || isPlaying || duration > 0) {
      emit({
        kind: "frame_playback",
        isPlaying,
        isMuted: !!v.muted || v.volume === 0,
        isLoop: !!v.loop,
        duration,
        width: v.videoWidth || Math.round(rect.width),
        height: v.videoHeight || Math.round(rect.height),
        visibleArea,
        inAdContainer,
        lastInteractionAt
      });
    }

    const urls = [];
    if (v.currentSrc) urls.push(v.currentSrc);
    if (v.src && v.src !== v.currentSrc) urls.push(v.src);
    v.querySelectorAll("source[src]").forEach((s) => {
      if (s.src) urls.push(s.src);
    });

    for (const u of urls) {
      reportCandidate(u, {
        fromVideoElement: true,
        source: "dom_video",
        duration,
        width: v.videoWidth || Math.round(rect.width),
        height: v.videoHeight || Math.round(rect.height),
        isPlaying,
        isMuted: !!v.muted || v.volume === 0,
        isLoop: !!v.loop,
        visibleArea,
        inAdContainer
      });
    }

    v.querySelectorAll("track[src]").forEach((t) => {
      const kind = (t.kind || "").toLowerCase();
      if (!kind || kind === "subtitles" || kind === "captions") {
        reportSubtitle(t.src, t.label || t.srclang || "Subtitles", t.srclang || "en");
      }
    });
  }

  function scanDOMVideos() {
    document.querySelectorAll("video").forEach(inspectVideoElement);
    removeClickjackOverlays();
  }

  document.addEventListener("play", (e) => {
    if (e.target && e.target.tagName === "VIDEO") inspectVideoElement(e.target);
  }, true);
  document.addEventListener("loadedmetadata", (e) => {
    if (e.target && e.target.tagName === "VIDEO") inspectVideoElement(e.target);
  }, true);
  document.addEventListener("durationchange", (e) => {
    if (e.target && e.target.tagName === "VIDEO") inspectVideoElement(e.target);
  }, true);

  document.addEventListener("DOMContentLoaded", () => {
    scanDOMVideos();
    scanPerformanceResources();
  });
  setInterval(scanDOMVideos, 2500);
})();
