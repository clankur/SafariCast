(() => {
  if (window.__safariCastMainInstalled) return;
  window.__safariCastMainInstalled = true;

  // Frozen native references before page scripts can tamper with them
  const origFetch = window.fetch ? window.fetch.bind(window) : null;
  const origXHROpen = XMLHttpRequest.prototype.open;
  const origXHRSend = XMLHttpRequest.prototype.send;
  const origWindowOpen = window.open ? window.open.bind(window) : null;
  const origVideoSrcDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, "src");
  const origCreateObjectURL = URL.createObjectURL ? URL.createObjectURL.bind(URL) : null;
  const origTextDecode = typeof TextDecoder !== "undefined" ? TextDecoder.prototype.decode : null;
  const origAtob = window.atob ? window.atob.bind(window) : null;
  const origDecodeURIComponent = window.decodeURIComponent;

  let lastEncryptedManifestUrl = "";
  let lastMediaRequestUrl = "";
  let activeDecryptSourceUrl = "";
  let activeDecryptSourceAt = 0;
  const seenDecryptedHashes = new Set();
  const masterAudioUrls = new Set();
  const masterVideoUrls = new Set();
  const prefetchedAudioUrls = new Set();
  const pendingEncryptedQueue = [];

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
    } else if (d.type === "SPA_RESET") {
      seenUrls.clear();
      seenDecryptedHashes.clear();
      masterAudioUrls.clear();
      masterVideoUrls.clear();
      prefetchedAudioUrls.clear();
      pendingEncryptedQueue.length = 0;
      lastEncryptedManifestUrl = "";
      lastMediaRequestUrl = "";
      activeDecryptSourceUrl = "";
      activeDecryptSourceAt = 0;
      lastPlaybackSig = "";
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
  const SEGMENT_EXT_RE = /\.(ts|m4s|cmfv|cmfa|aac|mp3|jpg|jpeg|png|gif|webp|woff2?|css|js|svg|ico|bin|dat|mp4|webm)(\?|$)/i;
  const SEGMENT_PATH_RE = /(?:^|[\/_-])(seg|segment|chunk|frag|part|media)[_-]?\d+/i;
  const MEDIA_EXT_RE = /\.(m3u8|mp4|mpd|webm|mov|m4v)(\?|$)/i;
  const SUB_EXT_RE = /\.(vtt|srt|ass|ssa)(\?|$)/i;
  const SUB_CT_RE = /(text\/vtt|subrip|x-subrip|text\/x-ssa|text\/x-ass|application\/x-subrip)/i;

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

  function urlNoQuery(u) {
    if (!u || typeof u !== "string") return "";
    return u.split("#")[0].split("?")[0];
  }

  function matchesUrlSet(set, url) {
    if (!url || !set.size) return false;
    if (set.has(url)) return true;
    const stripped = urlNoQuery(url);
    if (!stripped) return false;
    for (const entry of set) {
      if (urlNoQuery(entry) === stripped) return true;
    }
    return false;
  }

  function parseM3U8(text, baseUrl) {
    if (!text || typeof text !== "string" || !text.includes("#EXTM3U")) return null;
    const isMaster = text.includes("#EXT-X-STREAM-INF");
    const isMedia = text.includes("#EXTINF");
    let maxHeight = 0;
    let duration = 0;
    const childUrls = [];
    let isAudioOnly = false;
    let mapUri = "";

    const lines = text.split(/\r?\n/);
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].trim();
      if (!line) continue;

      if (line.startsWith("#EXT-X-MAP:")) {
        const m = line.match(/URI="([^"]+)"/i);
        if (m) mapUri = m[1];
      } else if (line.startsWith("#EXT-X-STREAM-INF:")) {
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
      } else if (line.startsWith("#EXT-X-MEDIA:") && /TYPE=AUDIO/i.test(line)) {
        const uriMatch = line.match(/URI="([^"]+)"/i);
        const nameMatch = line.match(/NAME="([^"]+)"/i);
        const langMatch = line.match(/LANGUAGE="([^"]+)"/i);
        const isDefault = /DEFAULT=YES/i.test(line);
        if (uriMatch) {
          try {
            const audUrl = new URL(uriMatch[1], baseUrl).href;
            masterAudioUrls.add(audUrl);
            emit({
              kind: "audio_track_ref",
              url: audUrl,
              label: nameMatch ? nameMatch[1] : "Audio",
              language: langMatch ? langMatch[1] : "",
              isDefault
            });
            // Pre-cache alternate tokenized/IP-bound audio playlists right from Safari's browser IP
            // (e.g. iCloud Private Relay) so switching to Dub on Chromecast never hits IP-mismatch ciphertext!
            if (origFetch && (hasEphemeralTokenURL(audUrl) || hasEphemeralTokenURL(baseUrl))) {
              prefetchTokenizedAudioTrack(audUrl);
            }
          } catch (_) {}
        }
      } else if (line.startsWith("#EXT-X-MEDIA:") && /TYPE=SUBTITLES/i.test(line)) {
        const uriMatch = line.match(/URI="([^"]+)"/i);
        const nameMatch = line.match(/NAME="([^"]+)"/i);
        const langMatch = line.match(/LANGUAGE="([^"]+)"/i);
        if (uriMatch && !/\.m3u8(\?|$)/i.test(uriMatch[1])) {
          try {
            const subUrl = new URL(uriMatch[1], baseUrl).href;
            reportSubtitle(subUrl, nameMatch ? nameMatch[1] : "Subtitles", langMatch ? langMatch[1] : "en");
          } catch (_) {}
        }
      }
    }

    if (!isMaster && isMedia) {
      // Check URL, #EXT-X-MAP, and first segment for audio-only indicators (e.g. -v0-a1, -a0/-a1 without -v1, /audio/, .aac/.m4a)
      const firstSeg = lines.find((l) => l.trim() && !l.trim().startsWith("#")) || "";
      const segSample = `${mapUri} ${firstSeg}`.toLowerCase();
      const fullSample = `${baseUrl} ${segSample}`.toLowerCase();
      const segHasVideoToken = /[-_/]v[1-9](?:[-_/.]|$)/.test(segSample);
      if (
        (matchesUrlSet(masterAudioUrls, baseUrl) && !segHasVideoToken) ||
        /[-_/]v0[-_/.]/.test(fullSample) ||
        (/[-_/]a\d+(?:[-_/.]|$)/.test(fullSample) && !/[-_/]v[1-9](?:[-_/.]|$)/.test(fullSample)) ||
        (/\b(audio|aac|m4a|opus|mp4a)\b/.test(fullSample) && !/\b(video|avc|h264|hevc|1080|720|480)\b/.test(fullSample))
      ) {
        isAudioOnly = true;
      }
    }

    if (isMaster) {
      for (const cu of childUrls) masterVideoUrls.add(cu);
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

  function prefetchTokenizedAudioTrack(audUrl) {
    if (!origFetch || !audUrl || prefetchedAudioUrls.has(audUrl) || prefetchedAudioUrls.size >= 6) return;
    prefetchedAudioUrls.add(audUrl);
    origFetch(audUrl).then((resp) => {
      if (!resp || !resp.ok) return;
      return resp.text();
    }).then((text) => {
      if (!text || text.length > 180000) return;
      if (text.trimStart().startsWith("#EXTM3U") && text.includes("#EXTINF:")) {
        let dur = 0;
        const lines = text.split(/\r?\n/);
        for (const raw of lines) {
          const l = raw.trim();
          if (l.startsWith("#EXTINF:")) {
            const n = parseFloat(l.slice(8).split(",")[0]);
            if (Number.isFinite(n) && n > 0) dur += n;
          }
        }
        emit({
          kind: "decrypted_audio",
          url: audUrl,
          baseUrl: audUrl.split("#")[0],
          audioManifest: text,
          duration: dur > 0 ? Math.round(dur) : 0
        });
      }
    }).catch(() => {});
  }

  function reportSubtitle(rawUrl, label, language) {
    const url = toAbsURL(rawUrl);
    if (!url) return;
    if (/thumb|sprite|preview|bif|storyboard|chapter|seek/i.test(url) && !/sub|cap|eng|en\b/i.test(url)) return;
    emit({
      kind: "subtitle",
      url,
      label: label || inferSubtitleLabel(url),
      language: language || inferSubtitleLang(url, label)
    });
  }

  function inferSubtitleLabel(url) {
    const low = (url || "").toLowerCase();
    if (/(^|[_\-/.])(eng|english|en)([_\-/.0-9]|$)/i.test(low)) return "English";
    if (/(^|[_\-/.])(spa|spanish|es)([_\-/.0-9]|$)/i.test(low)) return "Spanish";
    if (/(^|[_\-/.])(fre|fra|french|fr)([_\-/.0-9]|$)/i.test(low)) return "French";
    if (/(^|[_\-/.])(ger|deu|german|de)([_\-/.0-9]|$)/i.test(low)) return "German";
    if (/(^|[_\-/.])(jpn|japanese|ja)([_\-/.0-9]|$)/i.test(low)) return "Japanese";
    if (/(^|[_\-/.])(por|portuguese|pt)([_\-/.0-9]|$)/i.test(low)) return "Portuguese";
    if (/(^|[_\-/.])(ara|arabic|ar)([_\-/.0-9]|$)/i.test(low)) return "Arabic";
    if (/(^|[_\-/.])(ita|italian|it)([_\-/.0-9]|$)/i.test(low)) return "Italian";
    try {
      const seg = new URL(url).pathname.split("/").pop() || "Subtitles";
      return seg.replace(/\.(vtt|srt|ass|ssa)$/i, "");
    } catch (_) {
      return "Subtitles";
    }
  }

  function inferSubtitleLang(url, label) {
    const s = `${label || ""} ${url || ""}`.toLowerCase();
    if (/english|\beng\b|[_\-/.]en([_\-/.0-9]|$)/.test(s)) return "en";
    if (/spanish|\bspa\b|[_\-/.]es([_\-/.0-9]|$)/.test(s)) return "es";
    if (/french|\bfra\b|\bfre\b|[_\-/.]fr([_\-/.0-9]|$)/.test(s)) return "fr";
    if (/german|\bdeu\b|\bger\b|[_\-/.]de([_\-/.0-9]|$)/.test(s)) return "de";
    if (/japanese|\bjpn\b|[_\-/.]ja([_\-/.0-9]|$)/.test(s)) return "ja";
    return "en";
  }

  function extractSubtitlesFromJSON(text, baseUrl) {
    if (!text || text.length > 300000) return;
    if (!/\.(vtt|srt|ass|ssa)/i.test(text) && !/"tracks"|"subtitles"|"captions"/i.test(text)) return;
    try {
      const obj = JSON.parse(text);
      const visit = (node, depth) => {
        if (!node || depth > 6) return;
        if (Array.isArray(node)) {
          for (const item of node) visit(item, depth + 1);
          return;
        }
        if (typeof node === "object") {
          const fileUrl = node.file || node.url || node.src || node.uri;
          const kind = String(node.kind || node.type || "").toLowerCase();
          if (typeof fileUrl === "string" && (SUB_EXT_RE.test(fileUrl) || kind === "captions" || kind === "subtitles")) {
            if (kind !== "thumbnails" && kind !== "metadata") {
              try {
                const abs = new URL(fileUrl, baseUrl).href;
                reportSubtitle(abs, node.label || node.name || node.title || "", node.lang || node.language || node.srclang || "");
              } catch (_) {}
            }
          }
          for (const k of Object.keys(node)) {
            visit(node[k], depth + 1);
          }
        }
      };
      visit(obj, 0);
    } catch (_) {
      // Fallback regex scan for quoted subtitle URLs inside JS/JSON payloads
      const re = /https?:\/\/[^\s"'<>\\]+\.(?:vtt|srt|ass|ssa)(?:\?[^\s"'<>\\]*)?/gi;
      const matches = text.match(re) || [];
      for (const m of matches.slice(0, 12)) {
        reportSubtitle(m, "", "");
      }
    }
  }

  function maybeDecodeDataURI(raw) {
    if (!raw || typeof raw !== "string" || !raw.startsWith("data:")) return false;
    const commaIdx = raw.indexOf(",");
    if (commaIdx === -1) return false;
    const header = raw.slice(5, commaIdx).toLowerCase();
    const body = raw.slice(commaIdx + 1);
    try {
      const decoded = header.includes(";base64")
        ? (origAtob ? origAtob(body) : atob(body))
        : origDecodeURIComponent(body);
      if (decoded && decoded.indexOf("#EXTM3U") !== -1) {
        handleDecryptedManifest(decoded);
        return true;
      }
    } catch (_) {}
    return false;
  }

  function looksAudioOnlyURL(url) {
    if (!url || typeof url !== "string") return false;
    if (matchesUrlSet(masterAudioUrls, url)) return true;
    const clean = urlNoQuery(url).toLowerCase();
    return /(?:^|[\/_-])audio(?:[\/_.-]|$)/.test(clean) && !/(video|1080|720|480)/.test(clean);
  }

  function hasEphemeralTokenURL(url) {
    if (!url || typeof url !== "string") return false;
    return /[?&](?:token|sig|signature|expires|exp|auth|key)=|eyJ[A-Za-z0-9_-]{10,}/i.test(url);
  }

  function reportCandidate(rawUrl, meta = {}) {
    if (maybeDecodeDataURI(rawUrl)) return;
    const url = toAbsURL(rawUrl);
    if (!url) return;
    if (SEGMENT_EXT_RE.test(url)) return;

    const isSub = SUB_EXT_RE.test(url) || (meta.contentType && SUB_CT_RE.test(meta.contentType));
    if (isSub) {
      reportSubtitle(url, meta.label || "", meta.language || "");
      return;
    }

    // Never let audio-only playlists (e.g. /audio/native.m3u8 from PerformanceObserver/fetch) pollute the video picker!
    if (!meta.isMaster && (meta.isAudioOnly || looksAudioOnlyURL(url))) {
      emit({
        kind: "audio_track_ref",
        url,
        label: "Audio",
        language: ""
      });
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
      isEncryptedManifest: !!meta.isEncryptedManifest,
      inlineManifest: meta.inlineManifest || "",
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

  function handleDecryptedManifest(text) {
    if (!text || text.length < 20 || text.length > 250000) return;
    if (text.indexOf("#EXTM3U") === -1) return;
    if (text.indexOf("#EXT-X-STREAM-INF") === -1 && text.indexOf("#EXTINF:") === -1) return;

    const hash = `${text.length}:${text.slice(0, 64)}:${text.slice(-48)}`;
    if (seenDecryptedHashes.has(hash)) return;
    seenDecryptedHashes.add(hash);

    const freshActive = (activeDecryptSourceUrl && Date.now() - activeDecryptSourceAt < 2500) ? activeDecryptSourceUrl : "";
    if (freshActive) {
      activeDecryptSourceUrl = "";
      activeDecryptSourceAt = 0;
    }
    const queuedUrl = !freshActive && pendingEncryptedQueue.length > 0 ? pendingEncryptedQueue.shift() : "";
    const baseUrl = freshActive || queuedUrl || lastEncryptedManifestUrl || lastMediaRequestUrl || location.href;
    const parsed = parseM3U8(text, baseUrl);
    if (!parsed) return;

    const anchorBase = baseUrl.split("#")[0];

    // If this decrypted playlist is an audio-only HLS rendition (e.g. #EXT-X-MEDIA:TYPE=AUDIO or -v0-a1 segments),
    // report it as a separate audio track so LocalMediaProxy can mux it with the video playlist via a synthesized master!
    if (parsed.isMedia && parsed.isAudioOnly) {
      emit({
        kind: "decrypted_audio",
        url: `${anchorBase}#safaricast-audio-${seenDecryptedHashes.size}.m3u8`,
        baseUrl: anchorBase,
        audioManifest: text,
        duration: parsed.duration || 0
      });
      return;
    }

    // Create a stable synthetic key tied to the real CDN URL (so relative segment URIs resolve cleanly)
    const syntheticUrl = `${anchorBase}#safaricast-decrypted-${seenDecryptedHashes.size}.m3u8`;

    reportCandidate(syntheticUrl, {
      contentType: "application/x-mpegurl",
      source: "decrypted_m3u8",
      inlineManifest: text,
      ...parsed
    });
  }

  // Generic hooks for client-side decrypted HLS manifests (e.g. WebCrypto / JS decrypted .m3u8)
  if (origTextDecode) {
    try {
      TextDecoder.prototype.decode = function () {
        const out = origTextDecode.apply(this, arguments);
        if (typeof out === "string" && out.length >= 20 && out.length <= 250000 && out.indexOf("#EXTM3U") !== -1) {
          handleDecryptedManifest(out);
        }
        return out;
      };
    } catch (_) {}
  }

  if (origAtob) {
    try {
      window.atob = function (s) {
        const out = origAtob(s);
        if (typeof out === "string" && out.length >= 20 && out.length <= 250000 && out.indexOf("#EXTM3U") !== -1) {
          handleDecryptedManifest(out);
        }
        return out;
      };
    } catch (_) {}
  }

  if (origDecodeURIComponent) {
    try {
      window.decodeURIComponent = function (s) {
        const out = origDecodeURIComponent(s);
        if (typeof out === "string" && out.length >= 20 && out.length <= 250000 && out.indexOf("#EXTM3U") !== -1) {
          handleDecryptedManifest(out);
        }
        return out;
      };
    } catch (_) {}
  }

  if (origCreateObjectURL) {
    try {
      URL.createObjectURL = function (obj) {
        const res = origCreateObjectURL(obj);
        try {
          if (obj && typeof obj.text === "function" && obj.size >= 20 && obj.size <= 250000) {
            const t = (obj.type || "").toLowerCase();
            if (!t || t.includes("mpegurl") || t.includes("text") || t.includes("octet-stream")) {
              obj.text().then((txt) => {
                if (txt && txt.indexOf("#EXTM3U") !== -1) {
                  handleDecryptedManifest(txt);
                }
              }).catch(() => {});
            }
          }
        } catch (_) {}
        return res;
      };
    } catch (_) {}
  }

  function notePlaylistResponseRead(rawUrl) {
    const abs = toAbsURL(rawUrl);
    if (!abs) return;
    if (SEGMENT_EXT_RE.test(abs)) return;
    if (
      /\.m3u8(\?|$)/i.test(abs) ||
      matchesUrlSet(masterAudioUrls, abs) ||
      matchesUrlSet(masterVideoUrls, abs)
    ) {
      activeDecryptSourceUrl = abs;
      activeDecryptSourceAt = Date.now();
    }
  }

  // Hook XHR response/responseText getters so we know the EXACT URL being read right before client-side decryption
  try {
    const respDesc = Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, "response");
    if (respDesc && respDesc.get) {
      Object.defineProperty(XMLHttpRequest.prototype, "response", {
        configurable: true,
        enumerable: respDesc.enumerable,
        get: function () {
          try { notePlaylistResponseRead(this.responseURL || this.__scUrl || ""); } catch (_) {}
          return respDesc.get.call(this);
        }
      });
    }
    const respTextDesc = Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, "responseText");
    if (respTextDesc && respTextDesc.get) {
      Object.defineProperty(XMLHttpRequest.prototype, "responseText", {
        configurable: true,
        enumerable: respTextDesc.enumerable,
        get: function () {
          try { notePlaylistResponseRead(this.responseURL || this.__scUrl || ""); } catch (_) {}
          return respTextDesc.get.call(this);
        }
      });
    }
  } catch (_) {}

  // -------------------------------------------------------
  // Network Hooks: fetch + XHR + PerformanceObserver
  // -------------------------------------------------------
  if (origFetch) {
    window.fetch = function (input, init) {
      const reqUrl = typeof input === "string" ? input : (input && input.url) || "";
      const absReq = toAbsURL(reqUrl);
      if (absReq && (/\.m3u8(\?|$)/i.test(absReq) || matchesUrlSet(masterAudioUrls, absReq) || matchesUrlSet(masterVideoUrls, absReq))) {
        lastMediaRequestUrl = absReq;
      }
      const p = origFetch(input, init).then((resp) => {
        try {
          const finalUrl = resp.url || reqUrl;
          const lower = (finalUrl || "").toLowerCase();
          const ct = (resp.headers && resp.headers.get("content-type")) || "";
          const ctLower = ct.toLowerCase();
          const isKnownChildPlaylist = matchesUrlSet(masterAudioUrls, finalUrl) || matchesUrlSet(masterVideoUrls, finalUrl);
          const isLikelyPlaylistURL = lower.includes(".m3u8") || ctLower.includes("mpegurl") || isKnownChildPlaylist;
          const isLikelySegment = !isLikelyPlaylistURL && (SEGMENT_EXT_RE.test(finalUrl) || SEGMENT_PATH_RE.test(finalUrl));

          // Only wrap resp.text()/arrayBuffer() on playlist-like URLs (never allocate wrappers on every video segment!)
          if (finalUrl && isLikelyPlaylistURL) {
            try {
              const origText = resp.text ? resp.text.bind(resp) : null;
              if (origText) {
                resp.text = function () {
                  return origText().then((val) => {
                    notePlaylistResponseRead(finalUrl);
                    return val;
                  });
                };
              }
            } catch (_) {}
            try {
              const origBuf = resp.arrayBuffer ? resp.arrayBuffer.bind(resp) : null;
              if (origBuf) {
                resp.arrayBuffer = function () {
                  return origBuf().then((val) => {
                    notePlaylistResponseRead(finalUrl);
                    return val;
                  });
                };
              }
            } catch (_) {}
          }

          if (isLikelyPlaylistURL) {
            const cl = parseInt((resp.headers && resp.headers.get("content-length")) || "0", 10);
            if (!cl || cl <= 300000) {
              resp.clone().text().then((text) => {
                if (!text || text.length > 300000) return;
                const parsed = parseM3U8(text, finalUrl);
                if (parsed) {
                  if (parsed.isMedia && (parsed.isAudioOnly || looksAudioOnlyURL(finalUrl))) {
                    emit({
                      kind: "decrypted_audio",
                      url: finalUrl,
                      baseUrl: finalUrl.split("#")[0],
                      audioManifest: text,
                      duration: parsed.duration || 0
                    });
                  } else {
                    const shouldInline = parsed.isMedia && !parsed.isMaster && hasEphemeralTokenURL(finalUrl) && text.length <= 160000;
                    reportCandidate(finalUrl, {
                      contentType: "application/x-mpegurl",
                      source: "fetch",
                      inlineManifest: shouldInline ? text : "",
                      ...parsed
                    });
                  }
                } else {
                  // Non-#EXTM3U body (often client-side encrypted manifest) -> remember base URL and demote raw URL
                  lastEncryptedManifestUrl = finalUrl;
                  pendingEncryptedQueue.push(finalUrl);
                  if (pendingEncryptedQueue.length > 12) pendingEncryptedQueue.shift();
                  reportCandidate(finalUrl, {
                    contentType: "application/x-mpegurl",
                    source: "fetch",
                    isEncryptedManifest: true
                  });
                }
              }).catch(() => {});
            }
          } else if (MEDIA_EXT_RE.test(finalUrl) || SUB_EXT_RE.test(finalUrl) || SUB_CT_RE.test(ct) || ctLower.includes("video/")) {
            reportCandidate(finalUrl, { contentType: ct, source: "fetch" });
          } else if (
            !isLikelySegment &&
            (ctLower.includes("json") || ctLower.includes("text/plain"))
          ) {
            // NEVER clone application/octet-stream or opaque/empty Content-Type responses!
            // Disguised/extensionless HLS video segments (2-10 MB each) often lack Content-Length over CORS
            // and calling resp.clone().text() on every segment causes WebKit Jetsam tab reloads.
            const cl = parseInt((resp.headers && resp.headers.get("content-length")) || "0", 10);
            if (!cl || cl <= 250000) {
              resp.clone().text().then((text) => {
                if (!text || text.length > 250000) return;
                const trimmed = text.trimStart();
                if (trimmed.startsWith("#EXTM3U")) {
                  const parsed = parseM3U8(text, finalUrl);
                  if (parsed) {
                    if (parsed.isMedia && (parsed.isAudioOnly || looksAudioOnlyURL(finalUrl))) {
                      emit({
                        kind: "decrypted_audio",
                        url: finalUrl,
                        baseUrl: finalUrl.split("#")[0],
                        audioManifest: text,
                        duration: parsed.duration || 0
                      });
                    } else {
                      const shouldInline = parsed.isMedia && !parsed.isMaster && hasEphemeralTokenURL(finalUrl) && text.length <= 160000;
                      reportCandidate(finalUrl, {
                        contentType: "application/x-mpegurl",
                        source: "fetch_sniff",
                        inlineManifest: shouldInline ? text : "",
                        ...parsed
                      });
                    }
                  }
                } else if (trimmed.startsWith("WEBVTT") || trimmed.startsWith("[Script Info]")) {
                  reportSubtitle(finalUrl, "", "");
                } else {
                  extractSubtitlesFromJSON(text, finalUrl);
                }
              }).catch(() => {});
            }
          }
        } catch (_) {}
        return resp;
      });
      return p;
    };
  }

  XMLHttpRequest.prototype.open = function (method, url) {
    this.__scUrl = typeof url === "string" ? url : "";
    const abs = toAbsURL(this.__scUrl);
    if (abs && (/\.m3u8(\?|$)/i.test(abs) || matchesUrlSet(masterAudioUrls, abs) || matchesUrlSet(masterVideoUrls, abs))) {
      lastMediaRequestUrl = abs;
    }
    return origXHROpen.apply(this, arguments);
  };

  XMLHttpRequest.prototype.send = function () {
    this.addEventListener("load", function () {
      try {
        const finalUrl = this.responseURL || this.__scUrl || "";
        const ct = this.getResponseHeader("content-type") || "";
        const lower = finalUrl.toLowerCase();
        const canReadText = !this.responseType || this.responseType === "text";
        const respText = canReadText && typeof this.responseText === "string" ? this.responseText : "";
        const isKnownChildPlaylist = matchesUrlSet(masterAudioUrls, finalUrl) || matchesUrlSet(masterVideoUrls, finalUrl);
        if (lower.includes(".m3u8") || ct.toLowerCase().includes("mpegurl") || isKnownChildPlaylist) {
          const parsed = respText ? parseM3U8(respText, finalUrl) : null;
          if (parsed) {
            if (parsed.isMedia && (parsed.isAudioOnly || looksAudioOnlyURL(finalUrl))) {
              emit({
                kind: "decrypted_audio",
                url: finalUrl,
                baseUrl: finalUrl.split("#")[0],
                audioManifest: respText,
                duration: parsed.duration || 0
              });
            } else {
              const shouldInline = parsed.isMedia && !parsed.isMaster && hasEphemeralTokenURL(finalUrl) && respText.length <= 160000;
              reportCandidate(finalUrl, {
                contentType: "application/x-mpegurl",
                source: "xhr",
                inlineManifest: shouldInline ? respText : "",
                ...parsed
              });
            }
          } else {
            lastEncryptedManifestUrl = finalUrl;
            pendingEncryptedQueue.push(finalUrl);
            if (pendingEncryptedQueue.length > 12) pendingEncryptedQueue.shift();
            reportCandidate(finalUrl, {
              contentType: "application/x-mpegurl",
              source: "xhr",
              isEncryptedManifest: true
            });
          }
        } else if (MEDIA_EXT_RE.test(finalUrl) || SUB_EXT_RE.test(finalUrl) || SUB_CT_RE.test(ct) || ct.toLowerCase().includes("video/")) {
          reportCandidate(finalUrl, { contentType: ct, source: "xhr" });
        } else if (respText.length > 0 && respText.length < 300000) {
          const trimmed = respText.trimStart();
          if (trimmed.startsWith("#EXTM3U")) {
            const parsed = parseM3U8(respText, finalUrl);
            if (parsed) {
              if (parsed.isMedia && (parsed.isAudioOnly || looksAudioOnlyURL(finalUrl))) {
                emit({
                  kind: "decrypted_audio",
                  url: finalUrl,
                  baseUrl: finalUrl.split("#")[0],
                  audioManifest: respText,
                  duration: parsed.duration || 0
                });
              } else {
                const shouldInline = parsed.isMedia && !parsed.isMaster && hasEphemeralTokenURL(finalUrl) && respText.length <= 160000;
                reportCandidate(finalUrl, {
                  contentType: "application/x-mpegurl",
                  source: "xhr_sniff",
                  inlineManifest: shouldInline ? respText : "",
                  ...parsed
                });
              }
            }
          } else if (trimmed.startsWith("WEBVTT") || trimmed.startsWith("[Script Info]")) {
            reportSubtitle(finalUrl, "", "");
          } else if (ct.toLowerCase().includes("json") || trimmed.startsWith("{") || trimmed.startsWith("[")) {
            extractSubtitlesFromJSON(respText, finalUrl);
          }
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

  let lastPlaybackSig = "";
  let lastClickjackScanAt = 0;

  function inspectVideoElement(v) {
    if (!v) return;
    const rect = v.getBoundingClientRect();
    const visibleArea = Math.max(0, Math.round(rect.width * rect.height));
    const isPlaying = !v.paused && !v.ended && v.currentTime > 0;
    const duration = Number.isFinite(v.duration) && v.duration > 0 ? Math.round(v.duration) : 0;
    const inAdContainer = isInsideAdContainer(v);
    const width = v.videoWidth || Math.round(rect.width);
    const height = v.videoHeight || Math.round(rect.height);

    // Only emit frame_playback when playback state meaningfully changes (avoids IPC storm during playback!)
    const sig = `${isPlaying ? 1 : 0}|${v.muted ? 1 : 0}|${duration}|${width}x${height}|${visibleArea > 80000 ? 2 : (visibleArea > 0 ? 1 : 0)}|${inAdContainer ? 1 : 0}`;
    if ((visibleArea > 0 || isPlaying || duration > 0) && sig !== lastPlaybackSig) {
      lastPlaybackSig = sig;
      emit({
        kind: "frame_playback",
        isPlaying,
        isMuted: !!v.muted || v.volume === 0,
        isLoop: !!v.loop,
        duration,
        width,
        height,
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
        width,
        height,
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

  function scanDOMVideos(runClickjackCheck = false) {
    if (document.hidden) return;
    document.querySelectorAll("video").forEach(inspectVideoElement);
    // Avoid layout-thrashing 250-node getComputedStyle scans during active playback
    const now = Date.now();
    if (runClickjackCheck || now - lastClickjackScanAt > 15000) {
      lastClickjackScanAt = now;
      removeClickjackOverlays();
    }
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
    scanDOMVideos(true);
    scanPerformanceResources();
  });
  setInterval(() => scanDOMVideos(false), 6000);
})();
