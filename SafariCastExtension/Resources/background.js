const tabState = new Map();
const PAUSED_HOSTS_KEY = "safaricast_paused_hosts";
const OVERLAY_ENABLED_KEY = "safaricast_overlay_enabled";
const DEVICE_STORAGE_KEY = "safaricast_selected_tv";
const overlayPushTimers = new Map();

const AD_URL_RE = /(doubleclick\.net|googlesyndication\.com|googleadservices\.com|imasdk\.googleapis\.com|adnxs\.com|pubmatic\.com|rubiconproject\.com|spotx|springserve|fwmrm\.net|exoclick|popads|popcash|propellerads|adsterra|juicyads|hilltopads|taboola|outbrain|\/ads\/|\/preroll|\/pre-roll|\/vast|\/vpaid|ad_break|bumper)/i;

function getTabBucket(tabId) {
  let b = tabState.get(tabId);
  if (!b) {
    b = {
      videos: new Map(),      // url -> candidate
      subtitles: new Map(),   // url -> subtitle
      audioManifests: new Map(), // frameUrl -> { audioManifest, baseUrl, duration }
      audioTrackRefs: new Map(), // frameUrl -> { url, label, language }
      framePlayback: new Map(), // frameUrl -> telemetry
      pageTitle: "",
      artworkUrl: "",
      pageHost: "",
      pageUrlNoHash: "",
      shieldBlocked: 0
    };
    tabState.set(tabId, b);
  }
  return b;
}

async function getPausedHosts() {
  try {
    const res = await browser.storage.local.get(PAUSED_HOSTS_KEY);
    return Array.isArray(res[PAUSED_HOSTS_KEY]) ? res[PAUSED_HOSTS_KEY] : [];
  } catch (_) {
    return [];
  }
}

async function syncDynamicAllowRules(pausedHosts) {
  if (!browser.declarativeNetRequest || !browser.declarativeNetRequest.updateDynamicRules) return;
  try {
    const existing = await browser.declarativeNetRequest.getDynamicRules();
    const removeRuleIds = existing.map((r) => r.id);
    const addRules = pausedHosts.map((host, idx) => ({
      id: 10000 + idx,
      priority: 10,
      action: { type: "allowAllRequests" },
      condition: {
        requestDomains: [host],
        resourceTypes: ["main_frame", "sub_frame"]
      }
    }));
    await browser.declarativeNetRequest.updateDynamicRules({ removeRuleIds, addRules });
  } catch (_) {}
}

function isLikelyAd(c, longestDuration) {
  if (c.inAdContainer) return true;
  if (AD_URL_RE.test(c.url)) return true;
  if (c.isLoop && c.isMuted && c.duration > 0 && c.duration <= 30) return true;
  if (c.duration > 0 && c.duration <= 45 && longestDuration >= 90) return true;
  return false;
}

function analyzeMediaManifest(text) {
  if (!text || typeof text !== "string") return { segCount: 0, extinfStdDev: 0, hasVideoToken: false, hasAudioToken: false };
  const lines = text.split(/\r?\n/);
  const durs = [];
  let firstSeg = "";
  let mapUri = "";
  for (const raw of lines) {
    const l = raw.trim();
    if (!l) continue;
    if (l.startsWith("#EXT-X-MAP:")) {
      const m = l.match(/URI="([^"]+)"/i);
      if (m) mapUri = m[1];
    } else if (l.startsWith("#EXTINF:")) {
      const n = parseFloat(l.slice(8).split(",")[0]);
      if (Number.isFinite(n) && n > 0) durs.push(n);
    } else if (!l.startsWith("#") && !firstSeg) {
      firstSeg = l;
    }
  }
  let stdDev = 0;
  if (durs.length > 2) {
    // Ignore the final segment which is almost always a short tail
    const body = durs.slice(0, -1);
    const mean = body.reduce((a, b) => a + b, 0) / body.length;
    const variance = body.reduce((a, b) => a + (b - mean) * (b - mean), 0) / body.length;
    stdDev = Math.sqrt(variance);
  }
  const sample = `${mapUri} ${firstSeg}`.toLowerCase();
  const hasVideoToken = /[-_/]v[1-9](?:[-_/.]|$)/.test(sample);
  const hasAudioToken =
    /[-_/]v0[-_/.]/.test(sample) ||
    (/[-_/]a\d+(?:[-_/.]|$)/.test(sample) && !hasVideoToken) ||
    (/\b(audio|aac|m4a|opus|mp4a)\b/.test(sample) && !/\b(video|avc|h264|hevc|1080|720|480)\b/.test(sample));
  return { segCount: durs.length, extinfStdDev: stdDev, hasVideoToken, hasAudioToken };
}

function scoreAndRankTab(bucket) {
  const rawList = Array.from(bucket.videos.values());
  if (!rawList.length) {
    return { streams: [], hiddenAdCount: 0, subtitles: Array.from(bucket.subtitles.values()) };
  }

  // Track hosts that serve client-side encrypted manifests so we never hand an encrypted audioPlaylistUrl to the proxy
  const encryptedHosts = new Set();
  for (const c of rawList) {
    if (c.isEncryptedManifest || c.inlineManifest) {
      try { encryptedHosts.add(new URL(c.url).hostname.toLowerCase()); } catch (_) {}
    }
  }

  // Generic sibling A+V pairing: if a frame has #EXT-X-MEDIA:TYPE=AUDIO declared in its master
  // and multiple decrypted #EXTINF: media playlists with different segment counts (e.g. variable-GOP video vs fixed-frame AAC audio),
  // automatically pair the audio playlist onto the video playlist even when URLs/filenames are completely opaque!
  const inferredAudioByFrame = new Map();
  const inferredAudioVideoUrls = new Set();
  const mediaByFrame = new Map();
  for (const c of rawList) {
    if (c.inlineManifest && c.isMedia && !c.isMaster) {
      const fKey = c.frameUrl || "default";
      if (!mediaByFrame.has(fKey)) mediaByFrame.set(fKey, []);
      mediaByFrame.get(fKey).push(c);
    }
  }
  for (const [fKey, list] of mediaByFrame.entries()) {
    const hasExplicitAudio = bucket.audioManifests.has(fKey) || bucket.audioManifests.size > 0;
    const hasAudioRef = bucket.audioTrackRefs.has(fKey) || bucket.audioTrackRefs.size > 0;
    if (hasExplicitAudio || !hasAudioRef || list.length < 2) continue;

    const analyzed = list.map((c) => ({ c, stats: analyzeMediaManifest(c.inlineManifest) }));
    // Look for a pair with similar total duration (within max(20s, 10%)) and DIFFERENT segment counts
    let chosenVideo = null;
    let chosenAudio = null;
    for (let i = 0; i < analyzed.length && !chosenAudio; i++) {
      for (let j = i + 1; j < analyzed.length && !chosenAudio; j++) {
        const a = analyzed[i];
        const b = analyzed[j];
        if (!a.stats.segCount || !b.stats.segCount) continue;
        if (a.stats.segCount === b.stats.segCount) continue;
        const maxDur = Math.max(a.c.duration || 0, b.c.duration || 0);
        const durDiff = Math.abs((a.c.duration || 0) - (b.c.duration || 0));
        if (maxDur > 0 && durDiff > Math.max(20, maxDur * 0.1)) continue;

        // Decide which is Audio vs Video using naming tokens first, then GOP duration variance
        if (a.stats.hasAudioToken && !b.stats.hasAudioToken) {
          chosenAudio = a.c; chosenVideo = b.c;
        } else if (b.stats.hasAudioToken && !a.stats.hasAudioToken) {
          chosenAudio = b.c; chosenVideo = a.c;
        } else if (a.stats.hasVideoToken && !b.stats.hasVideoToken) {
          chosenVideo = a.c; chosenAudio = b.c;
        } else if (b.stats.hasVideoToken && !a.stats.hasVideoToken) {
          chosenVideo = b.c; chosenAudio = a.c;
        } else if (a.stats.extinfStdDev < b.stats.extinfStdDev) {
          // Fixed-frame AAC audio has lower #EXTINF variance than variable-GOP H.264 video
          chosenAudio = a.c; chosenVideo = b.c;
        } else {
          chosenAudio = b.c; chosenVideo = a.c;
        }
      }
    }
    if (chosenAudio && chosenVideo) {
      inferredAudioByFrame.set(fKey, {
        audioManifest: chosenAudio.inlineManifest,
        baseUrl: chosenAudio.url.split("#")[0],
        duration: chosenAudio.duration || 0
      });
      inferredAudioVideoUrls.add(chosenAudio.url);
    }
  }

  // Build map of child variant URLs belonging to HLS master playlists
  const childToMaster = new Map();
  for (const c of rawList) {
    if (c.isMaster && Array.isArray(c.childUrls)) {
      for (const childUrl of c.childUrls) {
        childToMaster.set(childUrl, c);
      }
    }
  }

  // Propagate duration, resolution, and token-captured inline media manifests from child playlists up to their master
  for (const c of rawList) {
    const master = childToMaster.get(c.url);
    if (master) {
      if (c.duration > master.duration) master.duration = c.duration;
      if (c.height > master.height) master.height = c.height;
      if (c.inlineManifest && c.isMedia && (!master.inlineManifest || master.isMaster)) {
        master.inlineManifest = c.inlineManifest;
        master.isMedia = true;
      }
    }
  }

  // Merge frame-level <video> playback telemetry onto HLS/fetch streams from the same frame
  let maxInteraction = 0;
  for (const fp of bucket.framePlayback.values()) {
    if (fp.lastInteractionAt > maxInteraction) maxInteraction = fp.lastInteractionAt;
  }

  let longestDuration = 0;
  const enriched = rawList.map((c) => {
    const fp = bucket.framePlayback.get(c.frameUrl);
    const merged = { ...c };
    if (fp) {
      if (!merged.duration && fp.duration > 0) merged.duration = fp.duration;
      if (!merged.height && fp.height > 0) merged.height = fp.height;
      if (!merged.width && fp.width > 0) merged.width = fp.width;
      if (fp.isPlaying) merged.isPlaying = true;
      if (fp.visibleArea > merged.visibleArea) merged.visibleArea = fp.visibleArea;
      if (fp.lastInteractionAt > merged.lastInteractionAt) merged.lastInteractionAt = fp.lastInteractionAt;
      if (fp.inAdContainer) merged.inAdContainer = true;
    }
    if (merged.duration > longestDuration) longestDuration = merged.duration;
    return merged;
  });

  // Drop hard decorative loops (tiny muted loop) and audio-only noise unless nothing else exists
  let hiddenAdCount = 0;
  const scored = [];

  const hasNonAudioCandidate = enriched.some((c) => {
    if (childToMaster.has(c.url) || inferredAudioVideoUrls.has(c.url)) return false;
    const clean = (c.url || "").split("?")[0].toLowerCase();
    const urlAudio = /(?:^|[\/_-])audio(?:[\/_.-]|$)/.test(clean) && !/(video|1080|720|480)/.test(clean);
    return !c.isAudioOnly && !urlAudio;
  });

  for (const c of enriched) {
    // Collapse redundant HLS variant child playlists underneath their master
    if (childToMaster.has(c.url)) continue;
    // Skip media playlists that were paired as separate audio tracks
    if (inferredAudioVideoUrls.has(c.url)) continue;

    const cleanUrl = (c.url || "").split("?")[0].toLowerCase();
    const urlLooksAudio = /(?:^|[\/_-])audio(?:[\/_.-]|$)/.test(cleanUrl) && !/(video|1080|720|480)/.test(cleanUrl);
    if ((c.isAudioOnly || urlLooksAudio) && hasNonAudioCandidate) continue;

    // Hard-drop tiny background muted loops
    if (c.isLoop && c.isMuted && c.visibleArea > 0 && c.visibleArea < 24000) {
      hiddenAdCount += 1;
      continue;
    }

    const adFlag = isLikelyAd(c, longestDuration);
    if (adFlag) hiddenAdCount += 1;

    let score = 0;
    if (c.isPlaying && !c.isMuted) score += 55;
    else if (c.isPlaying) score += 25;

    if (c.visibleArea >= 80000) score += 35;
    else if (c.visibleArea >= 30000) score += 15;

    if (maxInteraction > 0 && c.lastInteractionAt === maxInteraction) score += 30;
    if (c.isMaster) score += 28;
    else if (c.url.toLowerCase().includes(".m3u8")) score += 18;

    if (c.duration >= 600) score += 35;
    else if (c.duration >= 60) score += 20;

    if (c.height >= 1080) score += 22;
    else if (c.height >= 720) score += 14;
    else if (c.height >= 480) score += 6;

    if (c.isAudioOnly || urlLooksAudio) score -= 200;
    if (c.isMuted && c.isLoop) score -= 40;
    if (c.isEncryptedManifest && !c.inlineManifest) score -= 120;
    // For client-side decrypted HLS, prefer the decrypted MEDIA playlist (#EXTINF segments)
    // over the decrypted MASTER playlist (whose child playlist URLs are still server-encrypted!)
    if (c.inlineManifest && c.isMedia) score += 65;
    else if (c.inlineManifest) score += 20;
    if (adFlag) score -= 85;

    let host = "";
    try { host = new URL(c.url).hostname; } catch (_) {}

    const format = c.url.toLowerCase().includes(".m3u8") || (c.contentType || "").toLowerCase().includes("mpegurl")
      ? "HLS"
      : c.url.toLowerCase().includes(".mpd")
      ? "DASH"
      : c.url.toLowerCase().includes(".webm")
      ? "WEBM"
      : "MP4";

    const resolution = c.height >= 2160 ? "4K" : c.height >= 1080 ? "1080p" : c.height >= 720 ? "720p" : c.height >= 480 ? "480p" : "";

    // Attach matching separate HLS audio track (decrypted inline audio OR unencrypted audio playlist URL)
    const allRefs = Array.from(bucket.audioTrackRefs.values());
    const allInlineAudios = Array.from(bucket.audioManifests.values());
    const frameAudio =
      allInlineAudios.find((a) => a.frameUrl === c.frameUrl) ||
      inferredAudioByFrame.get(c.frameUrl || "default") ||
      allInlineAudios[0] ||
      Array.from(inferredAudioByFrame.values())[0] ||
      null;
    const frameAudioRef = allRefs.find((r) => r.frameUrl === c.frameUrl) || allRefs[0] || null;

    // Never pass an encrypted external audioPlaylistUrl to LocalMediaProxy (it would return ciphertext -> LOAD_FAILED)
    let safeAudioPlaylistUrl = "";
    if (!frameAudio && frameAudioRef && frameAudioRef.url) {
      let refHost = "";
      try { refHost = new URL(frameAudioRef.url).hostname.toLowerCase(); } catch (_) {}
      const refLooksEncrypted =
        (c.inlineManifest && encryptedHosts.has(refHost)) ||
        (bucket.videos.get(frameAudioRef.url)?.isEncryptedManifest === true);
      if (!refLooksEncrypted) {
        safeAudioPlaylistUrl = frameAudioRef.url;
      }
    }

    const inlineAudioManifest = (c.inlineManifest && frameAudio && frameAudio.audioManifest) ? frameAudio.audioManifest : "";
    const needsAudioPlayHint = Boolean(c.inlineManifest && !inlineAudioManifest && !safeAudioPlaylistUrl && frameAudioRef);

    // Collect all captured audio tracks (decrypted inline manifests + unencrypted #EXT-X-MEDIA:TYPE=AUDIO refs)
    const audioTracks = [];
    const seenAudioUrls = new Set();
    if (inlineAudioManifest) {
      const base = (frameAudio && frameAudio.baseUrl) ? frameAudio.baseUrl : c.url;
      const matchedRef = allRefs.find((r) => r.url.split("?")[0] === base.split("?")[0]) || allRefs[0];
      audioTracks.push({
        url: base,
        label: (matchedRef && matchedRef.label) || "Audio",
        language: (matchedRef && matchedRef.language) || "und",
        inlineManifest: inlineAudioManifest
      });
      seenAudioUrls.add(base.split("?")[0]);
    }
    for (const ia of allInlineAudios) {
      const k = (ia.baseUrl || ia.url || "").split("?")[0];
      if (!ia.audioManifest || !k || seenAudioUrls.has(k)) continue;
      seenAudioUrls.add(k);
      const matchedRef = allRefs.find((r) => r.url.split("?")[0] === k);
      audioTracks.push({
        url: ia.baseUrl || ia.url,
        label: (matchedRef && matchedRef.label) || `Audio ${audioTracks.length + 1}`,
        language: (matchedRef && matchedRef.language) || "und",
        inlineManifest: ia.audioManifest
      });
    }
    for (const ref of allRefs) {
      const k = (ref.url || "").split("?")[0];
      if (!k || seenAudioUrls.has(k)) continue;
      let refHost = "";
      try { refHost = new URL(ref.url).hostname.toLowerCase(); } catch (_) {}
      const refLooksEncrypted =
        (c.inlineManifest && encryptedHosts.has(refHost)) ||
        (bucket.videos.get(ref.url)?.isEncryptedManifest === true);
      if (refLooksEncrypted) continue;
      seenAudioUrls.add(k);
      audioTracks.push({
        url: ref.url,
        label: ref.label || `Audio ${audioTracks.length + 1}`,
        language: ref.language || "und",
        inlineManifest: null
      });
    }

    scored.push({
      url: c.url,
      title: bucket.pageTitle || c.pageTitle || "Web Video",
      artworkUrl: bucket.artworkUrl || c.artworkUrl || "",
      contentType: format === "HLS" ? "application/x-mpegurl" : (c.contentType || "video/mp4"),
      source: c.source || "",
      format,
      resolution,
      duration: c.duration || 0,
      host,
      referer: c.referer || "",
      userAgent: c.userAgent || "",
      cookies: c.cookies || "",
      isPlaying: !!c.isPlaying,
      isMaster: !!c.isMaster,
      isEncryptedManifest: !!c.isEncryptedManifest,
      inlineManifest: c.inlineManifest || "",
      inlineAudioManifest,
      audioBaseUrl: (frameAudio && frameAudio.baseUrl) ? frameAudio.baseUrl : "",
      audioPlaylistUrl: safeAudioPlaylistUrl,
      audioTracks,
      needsAudioPlayHint,
      likelyAd: adFlag,
      score
    });
  }

  scored.sort((a, b) => b.score - a.score);

  const subtitles = Array.from(bucket.subtitles.values())
    .map((s) => ({
      url: s.url,
      label: s.label || "Subtitles",
      language: s.language || "en"
    }))
    .sort((a, b) => {
      const rank = (s) => {
        const lbl = (s.label || "").toLowerCase();
        const lang = (s.language || "").toLowerCase();
        const isEn = lang.startsWith("en") || lbl.includes("english") || lbl.includes("full subtitle");
        const isSecondary = lbl.includes("dubtitle") || lbl.includes("signs") || lbl.includes("songs") || lbl.includes("forced");
        if (isEn && !isSecondary) return 0;
        if (isEn) return 1;
        return 2;
      };
      const ra = rank(a);
      const rb = rank(b);
      if (ra !== rb) return ra - rb;
      return (a.label || "").localeCompare(b.label || "");
    });

  return { streams: scored, hiddenAdCount, subtitles };
}

function updateBadge(tabId) {
  const bucket = tabState.get(tabId);
  if (!bucket) return;
  const { streams } = scoreAndRankTab(bucket);
  const realCount = streams.filter((s) => !s.likelyAd).length;
  const text = realCount > 0 ? String(realCount) : "";
  try {
    browser.action.setBadgeText({ tabId, text });
    if (realCount > 0) {
      browser.action.setBadgeBackgroundColor({ tabId, color: "#2563EB" });
    }
  } catch (_) {}
  scheduleOverlayPush(tabId);
}

async function getOverlayConfig() {
  try {
    const res = await browser.storage.local.get([OVERLAY_ENABLED_KEY, DEVICE_STORAGE_KEY]);
    const enabled = res[OVERLAY_ENABLED_KEY] !== false;
    const device = (res[DEVICE_STORAGE_KEY] && res[DEVICE_STORAGE_KEY].id) ? res[DEVICE_STORAGE_KEY] : null;
    return { enabled, device };
  } catch (_) {
    return { enabled: true, device: null };
  }
}

function buildOverlayPayload(tabId, cfg) {
  const bucket = tabState.get(tabId);
  if (!bucket) {
    return { type: "OVERLAY_STATE", enabled: cfg.enabled, topStream: null, subtitles: [], device: cfg.device };
  }
  const { streams, subtitles } = scoreAndRankTab(bucket);
  const topStream = streams.find((s) => !s.likelyAd) || null;
  return {
    type: "OVERLAY_STATE",
    enabled: cfg.enabled,
    topStream,
    subtitles: subtitles.slice(0, 12),
    device: cfg.device
  };
}

function scheduleOverlayPush(tabId) {
  if (tabId == null) return;
  const prev = overlayPushTimers.get(tabId);
  if (prev) clearTimeout(prev);
  const t = setTimeout(async () => {
    overlayPushTimers.delete(tabId);
    const cfg = await getOverlayConfig();
    const payload = buildOverlayPayload(tabId, cfg);
    browser.tabs.sendMessage(tabId, payload).catch(() => {});
  }, 250);
  overlayPushTimers.set(tabId, t);
}

browser.tabs.onRemoved.addListener((tabId) => {
  tabState.delete(tabId);
  const t = overlayPushTimers.get(tabId);
  if (t) {
    clearTimeout(t);
    overlayPushTimers.delete(tabId);
  }
});

browser.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
  let urlChanged = false;
  if (changeInfo.url) {
    const cleanNew = changeInfo.url.split("#")[0];
    const existing = tabState.get(tabId);
    if (!existing || (existing.pageUrlNoHash && existing.pageUrlNoHash !== cleanNew)) {
      urlChanged = true;
      tabState.delete(tabId);
      try { browser.action.setBadgeText({ tabId, text: "" }); } catch (_) {}
      browser.tabs.sendMessage(tabId, { type: "SPA_RESET" }).catch(() => {});
    }
    const fresh = getTabBucket(tabId);
    fresh.pageUrlNoHash = cleanNew;
    try { fresh.pageHost = new URL(changeInfo.url).hostname.toLowerCase(); } catch (_) {}
  } else if (changeInfo.status === "loading" && tab && tab.url) {
    const cleanNew = tab.url.split("#")[0];
    const existing = tabState.get(tabId);
    if (existing && existing.pageUrlNoHash === cleanNew) {
      urlChanged = true;
      tabState.delete(tabId);
      try { browser.action.setBadgeText({ tabId, text: "" }); } catch (_) {}
    }
  }
  // Only adopt title when it actually changed (or on non-navigation updates) so SPA pushState doesn't stamp the previous episode's title
  if (changeInfo.title) {
    const b = getTabBucket(tabId);
    b.pageTitle = changeInfo.title.trim();
  } else if (!urlChanged && tab && tab.title) {
    const b = getTabBucket(tabId);
    if (!b.pageTitle) b.pageTitle = tab.title.trim();
  }
  if (tab && tab.url) {
    try {
      const b = getTabBucket(tabId);
      b.pageHost = new URL(tab.url).hostname.toLowerCase();
      if (!b.pageUrlNoHash) b.pageUrlNoHash = tab.url.split("#")[0];
    } catch (_) {}
  }
});

browser.runtime.onMessage.addListener((msg, sender) => {
  if (!msg || typeof msg !== "object") return;

  if (msg.type === "GET_SHIELD_STATE") {
    return getPausedHosts().then((paused) => ({
      enabled: !paused.includes((msg.host || "").toLowerCase())
    }));
  }

  if (msg.type === "TOGGLE_SHIELD") {
    const host = (msg.host || "").toLowerCase();
    return getPausedHosts().then(async (paused) => {
      const set = new Set(paused);
      const nextEnabled = set.has(host);
      if (nextEnabled) set.delete(host);
      else if (host) set.add(host);
      const updated = Array.from(set);
      await browser.storage.local.set({ [PAUSED_HOSTS_KEY]: updated });
      await syncDynamicAllowRules(updated);
      if (msg.tabId != null) {
        browser.tabs.sendMessage(msg.tabId, { type: "SHIELD_UPDATED", enabled: nextEnabled }).catch(() => {});
      }
      return { enabled: nextEnabled };
    });
  }

  if (msg.type === "TOGGLE_OVERLAY") {
    return getOverlayConfig().then(async (cfg) => {
      const nextEnabled = !cfg.enabled;
      await browser.storage.local.set({ [OVERLAY_ENABLED_KEY]: nextEnabled });
      if (msg.tabId != null) {
        const payload = buildOverlayPayload(msg.tabId, { enabled: nextEnabled, device: cfg.device });
        browser.tabs.sendMessage(msg.tabId, payload).catch(() => {});
      }
      return { enabled: nextEnabled };
    });
  }

  if (msg.type === "TV_SELECTION_CHANGED") {
    const tid = msg.tabId ?? sender?.tab?.id;
    if (tid != null) scheduleOverlayPush(tid);
    return;
  }

  const tabId = msg.tabId ?? sender?.tab?.id;
  if (tabId == null) return;
  const bucket = getTabBucket(tabId);

  if (msg.type === "GET_OVERLAY_STATE") {
    return getOverlayConfig().then((cfg) => buildOverlayPayload(tabId, cfg));
  }

  if (msg.type === "SHIELD_BLOCKED") {
    bucket.shieldBlocked += 1;
    return;
  }

  if (msg.type === "VIDEO_CANDIDATE" && msg.candidate && msg.candidate.url) {
    const c = msg.candidate;
    if (c.isTopFrame && c.pageTitle) bucket.pageTitle = c.pageTitle;
    if (c.artworkUrl && (c.isTopFrame || !bucket.artworkUrl)) bucket.artworkUrl = c.artworkUrl;
    const prev = bucket.videos.get(c.url) || {};
    bucket.videos.set(c.url, {
      ...prev,
      ...c,
      duration: Math.max(prev.duration || 0, c.duration || 0),
      height: Math.max(prev.height || 0, c.height || 0),
      width: Math.max(prev.width || 0, c.width || 0),
      visibleArea: Math.max(prev.visibleArea || 0, c.visibleArea || 0),
      isMaster: !!(prev.isMaster || c.isMaster),
      isEncryptedManifest: !!(c.isEncryptedManifest && !c.inlineManifest && !prev.inlineManifest),
      inlineManifest: c.inlineManifest || prev.inlineManifest || "",
      childUrls: (c.childUrls && c.childUrls.length) ? c.childUrls : (prev.childUrls || []),
      lastInteractionAt: Math.max(prev.lastInteractionAt || 0, c.lastInteractionAt || 0)
    });
    updateBadge(tabId);
    return;
  }

  if (msg.type === "AUDIO_MANIFEST" && msg.audio && msg.audio.audioManifest) {
    const aKey = msg.audio.baseUrl || msg.audio.url || msg.audio.frameUrl || "default";
    bucket.audioManifests.set(aKey, msg.audio);
    scheduleOverlayPush(tabId);
    return;
  }

  if (msg.type === "AUDIO_TRACK_REF" && msg.audioRef && msg.audioRef.url) {
    const key = msg.audioRef.url;
    if (!bucket.audioTrackRefs.has(key)) {
      bucket.audioTrackRefs.set(key, msg.audioRef);
      scheduleOverlayPush(tabId);
    }
    return;
  }

  if (msg.type === "SUBTITLE_CANDIDATE" && msg.subtitle && msg.subtitle.url) {
    bucket.subtitles.set(msg.subtitle.url, msg.subtitle);
    scheduleOverlayPush(tabId);
    return;
  }

  if (msg.type === "FRAME_PLAYBACK" && msg.playback && msg.playback.frameUrl) {
    bucket.framePlayback.set(msg.playback.frameUrl, msg.playback);
    updateBadge(tabId);
    return;
  }

  if (msg.type === "GET_TAB_STREAMS") {
    if (typeof msg.tabTitle === "string" && msg.tabTitle.trim()) {
      bucket.pageTitle = msg.tabTitle.trim();
    }
    if (typeof msg.artworkUrl === "string" && msg.artworkUrl.trim()) {
      bucket.artworkUrl = msg.artworkUrl.trim();
    }
    return Promise.all([getPausedHosts(), getOverlayConfig()]).then(([paused, overlayCfg]) => {
      const ranked = scoreAndRankTab(bucket);
      const host = (msg.host || bucket.pageHost || "").toLowerCase();
      return {
        ...ranked,
        host,
        shieldEnabled: !paused.includes(host),
        shieldBlocked: bucket.shieldBlocked,
        overlayEnabled: overlayCfg.enabled
      };
    });
  }
});

// Restore dynamic allow-rules on wake
getPausedHosts().then(syncDynamicAllowRules);
