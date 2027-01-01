const tabState = new Map();
const PAUSED_HOSTS_KEY = "safaricast_paused_hosts";
const DEVICE_STORAGE_KEY = "safaricast_selected_tv";
const CACHED_DEVICES_KEY = "safaricast_cached_tvs";
const FILTER_META_KEY = "safaricast_filter_meta";
const overlayPushTimers = new Map();
let discoverDevicesInFlight = null;

const ALLOW_RULE_MIN = 10000;
const ALLOW_RULE_MAX = 19999;
const DYNAMIC_BLOCK_RULE_MIN = 20000;
const MAX_DYNAMIC_BLOCK_RULES = 4500;
const FILTER_UPDATE_INTERVAL_MS = 24 * 60 * 60 * 1000; // Auto-refresh every 24 hours
const STATIC_CORE_RULE_COUNT = 144;

const FILTER_LIST_SOURCES = [
  {
    name: "uBlock filters – Ads",
    url: "https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/filters.txt"
  },
  {
    name: "uBlock filters – Badware",
    url: "https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/badware.txt"
  },
  {
    name: "uBlock filters – Quick fixes",
    url: "https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/quick-fixes.txt"
  },
  {
    name: "Peter Lowe Ad & Tracking List",
    url: "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=adblockplus&showintro=0&mimetype=plaintext"
  }
];

let filterUpdateInFlight = null;

const AD_URL_RE = /(doubleclick\.net|googlesyndication\.com|googleadservices\.com|imasdk\.googleapis\.com|adnxs\.com|pubmatic\.com|rubiconproject\.com|spotx|springserve|fwmrm\.net|exoclick|popads|popcash|popunder|propellerads|monetag|llvpn|adsterra|admaven|clickadu|juicyads|hilltopads|taboola|outbrain|\/ads\/|\/preroll|\/pre-roll|\/vast|\/vpaid|ad_break|bumper)/i;

function getTabBucket(tabId) {
  let b = tabState.get(tabId);
  if (!b) {
    b = {
      videos: new Map(),      // url -> candidate
      subtitles: new Map(),   // baseUrl -> subtitle
      skipSegments: new Map(), // sig -> { kind, start, end, title }
      chapterTrackUrl: "",
      encryptedAudioUrls: new Set(),
      audioManifests: new Map(), // baseUrl -> { audioManifest, baseUrl, duration, playedAt, prefetched, frameId, frameUrl }
      audioTrackRefs: new Map(), // url -> { url, label, language, isDefault, masterUrl, groupId, frameId, frameUrl }
      qualityGroups: new Map(), // key -> { anchorUrl, variants, frameId, frameUrl }
      qualityManifests: new Map(), // url -> { url, finalUrl, inlineManifest, width, height, duration, frameId, frameUrl }
      framePlayback: new Map(), // frameUrl -> telemetry
      pageTitle: "",
      artworkUrl: "",
      pageHost: "",
      pageUrl: "",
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
    // Only manage per-site allow rules (10000..19999), leaving auto-updated uBO block rules (20000+) intact!
    const removeRuleIds = existing
      .filter((r) => r.id >= ALLOW_RULE_MIN && r.id <= ALLOW_RULE_MAX)
      .map((r) => r.id);
    const addRules = pausedHosts.map((host, idx) => ({
      id: ALLOW_RULE_MIN + idx,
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

// -------------------------------------------------------
// Auto-Updating uBlock Origin / EasyList DNR Compiler
// -------------------------------------------------------
const SAFE_SUBRESOURCE_TYPES = ["script", "xmlhttprequest", "sub_frame", "image", "media", "other"];
const DOMAIN_RE = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/;
const UNSUPPORTED_OPT_RE = /(redirect|removeparam|csp=|replace=|badfilter|generichide|genericblock|elemhide|specifichide|match-case|header=|permissions=|uritransform|denyallow|to=|method=|ipaddress)/i;

function parseABPLineToDNR(rawLine, nextId, seenFilters) {
  const line = rawLine.trim();
  if (!line || line.startsWith("!") || line.startsWith("[") || line.startsWith("@@")) return null;
  // Skip cosmetic, procedural, and regex filters
  if (line.includes("##") || line.includes("#@#") || line.includes("#?#") || line.includes("#$#")) return null;
  if (line.startsWith("/") && line.endsWith("/")) return null;
  // Only compile clean domain-anchored network rules (||domain^ or ||domain/path)
  if (!line.startsWith("||")) return null;

  let pattern = line;
  let optsRaw = "";
  const dollarIdx = line.indexOf("$");
  if (dollarIdx !== -1) {
    pattern = line.slice(0, dollarIdx);
    optsRaw = line.slice(dollarIdx + 1);
  }
  if (!pattern || pattern.length > 180 || /[^\x21-\x7E]/.test(pattern)) return null;
  if (optsRaw && UNSUPPORTED_OPT_RE.test(optsRaw)) return null;

  let domainType = null;
  let resourceTypes = SAFE_SUBRESOURCE_TYPES;
  let initiatorDomains = null;
  let excludedInitiatorDomains = null;

  if (optsRaw) {
    const parts = optsRaw.split(",").map((s) => s.trim().toLowerCase()).filter(Boolean);
    const pickedTypes = [];
    for (const opt of parts) {
      if (opt === "third-party" || opt === "3p") {
        domainType = "thirdParty";
      } else if (opt === "~third-party" || opt === "first-party" || opt === "1p") {
        domainType = "firstParty";
      } else if (opt === "script") {
        pickedTypes.push("script");
      } else if (opt === "xmlhttprequest" || opt === "xhr") {
        pickedTypes.push("xmlhttprequest");
      } else if (opt === "subdocument" || opt === "frame") {
        pickedTypes.push("sub_frame");
      } else if (opt === "image") {
        pickedTypes.push("image");
      } else if (opt === "media") {
        pickedTypes.push("media");
      } else if (opt === "popup" || opt === "popunder" || opt === "document" || opt === "doc") {
        // Keep popunder/popup hosts as third-party subresource/subframe blocks so we never break direct user navigation
        domainType = "thirdParty";
      } else if (opt.startsWith("domain=") || opt.startsWith("from=")) {
        const doms = opt.slice(opt.indexOf("=") + 1).split("|").filter(Boolean);
        const inc = [];
        const exc = [];
        let hadPositive = false;
        let droppedExclusion = false;
        for (const d of doms) {
          if (d.startsWith("~")) {
            const clean = d.slice(1);
            if (DOMAIN_RE.test(clean)) exc.push(clean);
            else droppedExclusion = true;
          } else {
            hadPositive = true;
            if (DOMAIN_RE.test(d)) inc.push(d);
          }
        }
        // Never widen a site-scoped rule into a global block, never drop exclusions,
        // and never combine initiatorDomains + excludedInitiatorDomains (Safari DNR treats if/unless-domain as mutually exclusive)
        if (droppedExclusion || (hadPositive && !inc.length) || (!inc.length && !exc.length) || (inc.length && exc.length)) {
          return null;
        }
        if (inc.length) initiatorDomains = inc;
        if (exc.length) excludedInitiatorDomains = exc;
      } else if (opt === "all" || opt === "important" || opt === "empty") {
        // Safe to accept with default subresource types
      } else {
        // Unknown or negated modifier -> skip conservatively to avoid over-blocking
        return null;
      }
    }
    if (pickedTypes.length) {
      resourceTypes = Array.from(new Set(pickedTypes));
    }
  }

  // Extract domain check for pure domain rules (||example.com^)
  const afterAnchor = pattern.slice(2);
  const hostOnly = afterAnchor.endsWith("^") ? afterAnchor.slice(0, -1) : "";
  if (hostOnly && !hostOnly.includes("/") && !hostOnly.includes("*")) {
    if (!DOMAIN_RE.test(hostOnly.toLowerCase())) return null;
  } else {
    // Ensure host prefix before '/' is valid
    const hostPart = afterAnchor.split(/[\/^?]/)[0].toLowerCase();
    if (!DOMAIN_RE.test(hostPart)) return null;
  }

  const dedupKey = `${pattern.toLowerCase()}|${domainType || ""}|${resourceTypes.join(",")}|${(initiatorDomains || []).join(",")}|${(excludedInitiatorDomains || []).join(",")}`;
  if (seenFilters.has(dedupKey)) return null;
  seenFilters.add(dedupKey);

  const condition = {
    urlFilter: pattern,
    resourceTypes
  };
  if (domainType) condition.domainType = domainType;
  if (initiatorDomains) condition.initiatorDomains = initiatorDomains;
  if (excludedInitiatorDomains) condition.excludedInitiatorDomains = excludedInitiatorDomains;

  return {
    id: nextId,
    priority: 1,
    action: { type: "block" },
    condition
  };
}

async function getFilterMeta() {
  try {
    const res = await browser.storage.local.get(FILTER_META_KEY);
    return res[FILTER_META_KEY] || { lastUpdatedAt: 0, dynamicRuleCount: 0, sourcesOk: 0, lastError: "" };
  } catch (_) {
    return { lastUpdatedAt: 0, dynamicRuleCount: 0, sourcesOk: 0, lastError: "" };
  }
}

async function updateFilterLists(force = false) {
  if (!browser.declarativeNetRequest || !browser.declarativeNetRequest.updateDynamicRules) {
    return { ok: false, error: "DNR unavailable", dynamicRuleCount: 0, totalRuleCount: STATIC_CORE_RULE_COUNT };
  }
  if (filterUpdateInFlight) return filterUpdateInFlight;

  filterUpdateInFlight = (async () => {
    try {
      const meta = await getFilterMeta();
      const age = Date.now() - (meta.lastUpdatedAt || 0);
      if (!force && meta.lastUpdatedAt > 0 && age < FILTER_UPDATE_INTERVAL_MS && meta.dynamicRuleCount > 0) {
        return {
          ok: true,
          skipped: true,
          lastUpdatedAt: meta.lastUpdatedAt,
          dynamicRuleCount: meta.dynamicRuleCount,
          totalRuleCount: STATIC_CORE_RULE_COUNT + meta.dynamicRuleCount
        };
      }

      const seen = new Set();
      const compiled = [];
      let nextId = DYNAMIC_BLOCK_RULE_MIN;
      let sourcesOk = 0;

      for (const src of FILTER_LIST_SOURCES) {
        if (compiled.length >= MAX_DYNAMIC_BLOCK_RULES) break;
        try {
          const resp = await fetch(src.url, { cache: "no-store" });
          if (!resp.ok) continue;
          const text = await resp.text();
          sourcesOk += 1;
          const lines = text.split(/\r?\n/);
          for (let i = 0; i < lines.length && compiled.length < MAX_DYNAMIC_BLOCK_RULES; i++) {
            const rule = parseABPLineToDNR(lines[i], nextId, seen);
            if (rule) {
              compiled.push(rule);
              nextId += 1;
            }
          }
        } catch (_) {}
      }

      if (sourcesOk === 0 || compiled.length === 0) {
        const failedMeta = { ...meta, lastError: "Could not fetch filter lists" };
        await browser.storage.local.set({ [FILTER_META_KEY]: failedMeta });
        return {
          ok: false,
          error: "Offline or blocked",
          lastUpdatedAt: meta.lastUpdatedAt || 0,
          dynamicRuleCount: meta.dynamicRuleCount || 0,
          totalRuleCount: STATIC_CORE_RULE_COUNT + (meta.dynamicRuleCount || 0)
        };
      }

      const existing = await browser.declarativeNetRequest.getDynamicRules();
      const removeRuleIds = existing
        .filter((r) => r.id >= DYNAMIC_BLOCK_RULE_MIN)
        .map((r) => r.id);

      let installedCount = 0;
      // Try full set first; if an older iOS version has a lower dynamic rule cap, gracefully fall back to 1500
      for (const limit of [compiled.length, 2500, 1500]) {
        const slice = compiled.slice(0, limit);
        try {
          await browser.declarativeNetRequest.updateDynamicRules({
            removeRuleIds,
            addRules: slice
          });
          installedCount = slice.length;
          break;
        } catch (_) {}
      }

      const now = Date.now();
      const nextMeta = {
        lastUpdatedAt: now,
        dynamicRuleCount: installedCount,
        sourcesOk,
        lastError: ""
      };
      await browser.storage.local.set({ [FILTER_META_KEY]: nextMeta });
      return {
        ok: installedCount > 0,
        lastUpdatedAt: now,
        dynamicRuleCount: installedCount,
        totalRuleCount: STATIC_CORE_RULE_COUNT + installedCount,
        sourcesOk
      };
    } catch (err) {
      return { ok: false, error: String(err && err.message ? err.message : err) };
    } finally {
      filterUpdateInFlight = null;
    }
  })();

  return filterUpdateInFlight;
}

function maybeAutoUpdateFilters() {
  updateFilterLists(false).catch(() => {});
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

  // Track hosts that serve client-side encrypted manifests vs confirmed-plaintext hosts
  // so plaintext arraybuffer/path-tokenized CDNs on iPhone never get misclassified as encrypted!
  const encryptedHosts = new Set();
  const plaintextHosts = new Set();
  for (const c of rawList) {
    let h = "";
    try { h = new URL(c.url).hostname.toLowerCase(); } catch (_) {}
    if (!h) continue;
    if ((c.source === "fetch" || c.source === "xhr" || c.source === "fetch_sniff" || c.source === "xhr_sniff" || c.source === "fetch_decoded") && !c.isEncryptedManifest && (c.isMaster || c.isMedia)) {
      plaintextHosts.add(h);
    }
    if (c.isEncryptedManifest || (c.inlineManifest && c.source === "decrypted_m3u8")) {
      encryptedHosts.add(h);
    }
  }
  for (const ia of bucket.audioManifests.values()) {
    if (ia && ia.prefetched && !ia.decrypted && ia.audioManifest) {
      try { plaintextHosts.add(new URL(ia.baseUrl || ia.url).hostname.toLowerCase()); } catch (_) {}
    }
  }
  for (const ph of plaintextHosts) encryptedHosts.delete(ph);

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
  function absolutizeManifestUris(manifest, baseUrl) {
    if (!manifest || !baseUrl) return manifest;
    try {
      const resolveUri = (raw) => {
        if (!raw || /^https?:\/\//i.test(raw)) return raw;
        try { return new URL(raw, baseUrl).href; } catch (_) { return raw; }
      };
      return manifest.split(/\r?\n/).map((line) => {
        const trimmed = line.trim();
        if (!trimmed) return line;
        if (trimmed.startsWith("#")) {
          if (trimmed.includes('URI="')) {
            return line.replace(/URI="([^"]+)"/g, (_m, u) => `URI="${resolveUri(u)}"`);
          }
          return line;
        }
        return resolveUri(trimmed);
      }).join("\n");
    } catch (_) {
      return manifest;
    }
  }

  function matchResolutionToken(seg, allowAliases) {
    if (!seg) return 0;
    // Prefer explicit NNNNp rendition tokens (supporting generic single-letter prefixes like v1080p, s1080p, h720p)
    const pMatch = seg.match(/(?:^|[._-])(?:[svhqfr])?(2160|1440|1080|720|480|360)p(?:[._-]|$)/i);
    if (pMatch) return parseInt(pMatch[1], 10);
    if (!allowAliases) return 0;
    if (/(?:^|[._-])(?:4k|uhd)(?:[._-]|$)/i.test(seg)) return 2160;
    if (/(?:^|[._-])(?:2k|qhd)(?:[._-]|$)/i.test(seg)) return 1440;
    if (/(?:^|[._-])fhd(?:[._-]|$)/i.test(seg)) return 1080;
    return 0;
  }

  function inferTierHeightFromUrl(url) {
    if (!url || typeof url !== "string") return 0;
    let pathname = "";
    try { pathname = new URL(url).pathname; } catch (_) { pathname = url.split(/[?#]/)[0]; }
    const segs = pathname.split("/").filter(Boolean);
    if (!segs.length) return 0;
    const filename = segs[segs.length - 1].replace(/\.[a-z0-9]{2,5}$/i, "").toLowerCase();
    // 1. Check filename first (explicit NNNNp before aliases) so ancestor slugs never override the actual rendition
    const fromFileExplicit = matchResolutionToken(filename, false);
    if (fromFileExplicit) return fromFileExplicit;
    const fromFileAlias = matchResolutionToken(filename, true);
    if (fromFileAlias) return fromFileAlias;
    // 2. Fallback to immediate parent directory ONLY if it is a clean standalone rendition dir (never movie slugs or years like 2k-2026)
    if (segs.length >= 2) {
      const parent = segs[segs.length - 2].toLowerCase();
      if (parent.length <= 12 && /^(?:(?:v|s|h|q|hd|hls|vid)[_-]?)?(?:2160p?|1440p?|1080p?|720p?|480p?|360p?|4k|2k|uhd|qhd|fhd)$/i.test(parent)) {
        const fromParent = matchResolutionToken(parent, true);
        if (fromParent) return fromParent;
        const bareNum = parent.match(/^(?:(?:v|s|h|q|hd|hls|vid)[_-]?)?(2160|1440|1080|720|480|360)$/i);
        if (bareNum) return parseInt(bareNum[1], 10);
      }
    }
    return 0;
  }

  // Classify landscape, cinemascope/ultrawide, and portrait resolutions accurately using normalized short/long sides
  // (e.g. 1920x804 -> 1080p, 3840x1608 -> 4K, portrait 1080x1920 -> 1080p), falling back to URL tags only when dims are 0.
  function effectiveResolutionTier(width, height, url) {
    const w = Number(width) || 0;
    const h = Number(height) || 0;
    if (w > 0 && h > 0) {
      const shortSide = Math.min(w, h);
      const longSide = Math.max(w, h);
      if (shortSide >= 2160 || longSide >= 3800) return 2160;
      if (shortSide >= 1440 || longSide >= 2500) return 1440;
      if (shortSide >= 1080 || longSide >= 1900) return 1080;
      if (shortSide >= 720 || longSide >= 1200) return 720;
      if (shortSide >= 480 || longSide >= 800) return 480;
      if (shortSide >= 360 || longSide >= 600) return 360;
      return 0;
    }
    if (h > 0 || w > 0) {
      if (h >= 2160 || w >= 3800) return 2160;
      if (h >= 1440 || w >= 2500) return 1440;
      if (h >= 1080 || w >= 1900) return 1080;
      if (h >= 720 || w >= 1200) return 720;
      if (h >= 480 || w >= 800) return 480;
      if (h >= 360 || w >= 600) return 360;
      return 0;
    }
    return inferTierHeightFromUrl(url);
  }

  function formatResolutionTier(tier) {
    if (tier >= 2160) return "4K";
    if (tier >= 1440) return "1440p";
    if (tier >= 1080) return "1080p";
    if (tier >= 720) return "720p";
    if (tier >= 480) return "480p";
    return "";
  }

  // Merge frame-level <video> playback telemetry onto HLS/fetch streams from the same frame
  let maxInteraction = 0;
  for (const fp of bucket.framePlayback.values()) {
    if (fp.lastInteractionAt > maxInteraction) maxInteraction = fp.lastInteractionAt;
  }

  const frameCandidateCount = new Map();
  for (const c of rawList) {
    const fUrl = c.frameUrl || "";
    frameCandidateCount.set(fUrl, (frameCandidateCount.get(fUrl) || 0) + 1);
  }

  let longestDuration = 0;
  const enriched = rawList.map((c) => {
    const fp = bucket.framePlayback.get(c.frameUrl);
    const merged = { ...c };
    if (fp) {
      if (!merged.duration && fp.duration > 0) merged.duration = fp.duration;
      // Inherit frame-level video dims when this is the sole stream in the frame (e.g. hls.js MSE)
      // or when the URL has no explicit rendition tag (avoiding stale 1080p dims on a fresh 4K switch).
      const multipleInFrame = (frameCandidateCount.get(c.frameUrl || "") || 0) > 1;
      if (!merged.height && !merged.width && (!multipleInFrame || !inferTierHeightFromUrl(merged.url))) {
        if (fp.height > 0) merged.height = fp.height;
        if (fp.width > 0) merged.width = fp.width;
      }
      if (fp.isPlaying) merged.isPlaying = true;
      if (fp.visibleArea > merged.visibleArea) merged.visibleArea = fp.visibleArea;
      if (fp.lastInteractionAt > merged.lastInteractionAt) merged.lastInteractionAt = fp.lastInteractionAt;
      if (fp.inAdContainer) merged.inAdContainer = true;
    }
    if (merged.duration > longestDuration) longestDuration = merged.duration;
    return merged;
  });

  // Propagate duration, resolution, and highest-quality token-captured inline media manifest
  // from child playlists up to their master (without mutating live bucket.videos entries)
  const childToMaster = new Map();
  const masterBestInlineTier = new Map();
  for (const c of enriched) {
    if (c.isMaster && Array.isArray(c.childUrls)) {
      for (const childUrl of c.childUrls) {
        childToMaster.set(childUrl, c);
      }
    }
  }
  for (const c of enriched) {
    const master = childToMaster.get(c.url);
    if (master) {
      if (c.duration > master.duration) {
        master.duration = c.duration;
        if (master.duration > longestDuration) longestDuration = master.duration;
      }
      if (c.height > master.height) master.height = c.height;
      if (c.width > master.width) master.width = c.width;
      if (c.inlineManifest && c.isMedia) {
        const prevBestTier = masterBestInlineTier.has(master) ? masterBestInlineTier.get(master) : -1;
        const candTier = effectiveResolutionTier(c.width, c.height, c.url);
        if (!master.inlineManifest || candTier >= prevBestTier) {
          masterBestInlineTier.set(master, candTier);
          master.inlineManifest = absolutizeManifestUris(c.inlineManifest, c.url);
          master.isMedia = true;
        }
      }
    }
  }

  // Drop hard decorative loops (tiny muted loop) and audio-only noise unless nothing else exists
  let hiddenAdCount = 0;
  const scored = [];

  const hasNonAudioCandidate = enriched.some((c) => {
    if (childToMaster.has(c.url) || inferredAudioVideoUrls.has(c.url)) return false;
    const clean = (c.url || "").split("?")[0].toLowerCase();
    const urlAudio = /(?:^|[\/_-])audio(?:[\/_.-]|$)/.test(clean) && !/(video|1080|720|480)/.test(clean);
    return !c.isAudioOnly && !urlAudio;
  });

  // Track oldest & newest non-ad network stream per frame so same-frame next-episode loads beat stale streams
  const frameFreshRange = new Map();
  for (const c of enriched) {
    if (childToMaster.has(c.url) || inferredAudioVideoUrls.has(c.url)) continue;
    const clean = (c.url || "").split("?")[0].toLowerCase();
    const urlAudio = /(?:^|[\/_-])audio(?:[\/_.-]|$)/.test(clean) && !/(video|1080|720|480)/.test(clean);
    if (c.isAudioOnly || urlAudio || isLikelyAd(c, longestDuration)) continue;
    const fKey = c.frameId != null ? `id:${c.frameId}` : `url:${c.frameUrl || ""}`;
    const ts = c.freshLoadAt || c.observedAt || 0;
    const prevRange = frameFreshRange.get(fKey);
    if (!prevRange) {
      frameFreshRange.set(fKey, { min: ts, max: ts, count: 1 });
    } else {
      prevRange.min = Math.min(prevRange.min, ts);
      prevRange.max = Math.max(prevRange.max, ts);
      prevRange.count += 1;
    }
  }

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

    // Keep max resolution bonus strictly below the +25 same-frame freshness bonus so newer episodes / downward switches win
    const resTier = effectiveResolutionTier(c.width, c.height, c.url);
    if (resTier >= 2160) score += 24;
    else if (resTier >= 1440) score += 22;
    else if (resTier >= 1080) score += 20;
    else if (resTier >= 720) score += 14;
    else if (resTier >= 480) score += 6;

    if (c.isAudioOnly || urlLooksAudio) score -= 200;
    if (c.isMuted && c.isLoop) score -= 40;
    if (c.isEncryptedManifest && !c.inlineManifest) score -= 120;
    // For client-side decrypted HLS, prefer the decrypted MEDIA playlist (#EXTINF segments)
    // over the decrypted MASTER playlist (whose child playlist URLs are still server-encrypted!)
    if (c.inlineManifest && c.isMedia) score += 65;
    else if (c.inlineManifest) score += 20;
    // When a player loads a subsequent episode in the same frame without changing URL,
    // prefer the most recently loaded non-ad stream over older cached candidates.
    if (!adFlag && !c.isAudioOnly && !urlLooksAudio) {
      const fKey = c.frameId != null ? `id:${c.frameId}` : `url:${c.frameUrl || ""}`;
      const range = frameFreshRange.get(fKey);
      const ts = c.freshLoadAt || c.observedAt || 0;
      if (range && range.count > 1 && (range.max - range.min) >= 3000 && ts === range.max) {
        score += 25;
      }
    }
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

    const resolution = formatResolutionTier(resTier);

    // Attach matching separate HLS audio track strictly from the same frame (never graft stale audio from another iframe!)
    const matchFrame = (entry) => {
      if (c.frameId != null && entry.frameId != null) return entry.frameId === c.frameId;
      return entry.frameUrl === c.frameUrl;
    };
    const allRefs = Array.from(bucket.audioTrackRefs.values()).filter(matchFrame);
    const allInlineAudios = Array.from(bucket.audioManifests.values()).filter(matchFrame);
    const inferredAudio = inferredAudioByFrame.get(c.frameUrl || "default") || null;
    const isDecryptedInline = Boolean(c.inlineManifest && c.source === "decrypted_m3u8");

    // Collect all captured audio tracks (inline manifests + unencrypted #EXT-X-MEDIA:TYPE=AUDIO refs).
    const EPHEMERAL_Q = new Set(["token", "sig", "signature", "expires", "exp", "auth", "key", "hdnts", "t", "e", "h", "hash", "nonce"]);
    const stripFrag = (u) => (u || "").split("#")[0];
    const canonicalUrl = (u) => {
      const noFrag = stripFrag(u);
      try {
        const p = new URL(noFrag);
        const kept = [];
        for (const [k, v] of p.searchParams.entries()) {
          if (!EPHEMERAL_Q.has(k.toLowerCase())) kept.push([k, v]);
        }
        kept.sort((a, b) => a[0].localeCompare(b[0]) || a[1].localeCompare(b[1]));
        p.search = "";
        for (const [k, v] of kept) p.searchParams.append(k, v);
        return p.href;
      } catch (_) {
        return noFrag;
      }
    };
    const findInlineForRef = (refUrl) => {
      const noFrag = stripFrag(refUrl);
      const canon = canonicalUrl(refUrl);
      return allInlineAudios.find((a) => stripFrag(a.baseUrl || a.url) === noFrag) ||
        allInlineAudios.find((a) => canonicalUrl(a.baseUrl || a.url) === canon) ||
        null;
    };
    const matchRefForUrl = (u) => {
      const noFrag = stripFrag(u);
      const canon = canonicalUrl(u);
      return allRefs.find((r) => stripFrag(r.url) === noFrag) ||
        allRefs.find((r) => canonicalUrl(r.url) === canon) ||
        null;
    };

    // Sort by most recently actively played non-prefetched track (playedAt), then #EXT-X-MEDIA DEFAULT=YES
    const playedTimestamp = (refUrl) => {
      const m = findInlineForRef(refUrl);
      return (m && !m.prefetched && m.playedAt) ? m.playedAt : 0;
    };
    const orderedRefs = [...allRefs].sort((a, b) => {
      const aPlayed = playedTimestamp(a.url);
      const bPlayed = playedTimestamp(b.url);
      if (aPlayed !== bPlayed) return bPlayed - aPlayed;
      return (b.isDefault ? 1 : 0) - (a.isDefault ? 1 : 0);
    });
    const audioTracks = [];
    const seenAudioKeys = new Set();

    // 1. Add all master #EXT-X-MEDIA:TYPE=AUDIO tracks in deterministic order, pairing each with its inline cache if available
    for (const ref of orderedRefs) {
      const k = canonicalUrl(ref.url);
      if (!k || seenAudioKeys.has(k)) continue;
      const inlineMatch = findInlineForRef(ref.url);
      if (inlineMatch && inlineMatch.audioManifest) {
        const inlineUrl = inlineMatch.baseUrl || inlineMatch.url || ref.url;
        seenAudioKeys.add(k);
        seenAudioKeys.add(canonicalUrl(inlineUrl));
        audioTracks.push({
          url: inlineUrl,
          label: ref.label || `Audio ${audioTracks.length + 1}`,
          language: ref.language || "und",
          inlineManifest: inlineMatch.audioManifest
        });
        continue;
      }
      let refHost = "";
      try { refHost = new URL(ref.url).hostname.toLowerCase(); } catch (_) {}
      const refLooksEncrypted =
        bucket.encryptedAudioUrls.has(ref.url) ||
        (isDecryptedInline && encryptedHosts.has(refHost)) ||
        (bucket.videos.get(ref.url)?.isEncryptedManifest === true);
      if (refLooksEncrypted) continue;
      seenAudioKeys.add(k);
      audioTracks.push({
        url: ref.url,
        label: ref.label || `Audio ${audioTracks.length + 1}`,
        language: ref.language || "und",
        inlineManifest: null
      });
    }

    // 2. Append any remaining inline audio manifests not already matched to a master ref
    const sortedRemainingInline = [...allInlineAudios].sort((a, b) => (b.playedAt || 0) - (a.playedAt || 0));
    for (const ia of sortedRemainingInline) {
      const rawUrl = ia.baseUrl || ia.url || "";
      const k = canonicalUrl(rawUrl);
      if (!ia.audioManifest || !k || seenAudioKeys.has(k)) continue;
      const matchedRef = matchRefForUrl(rawUrl);
      const refKey = matchedRef ? canonicalUrl(matchedRef.url) : "";
      if (refKey && seenAudioKeys.has(refKey)) continue;
      seenAudioKeys.add(k);
      if (refKey) seenAudioKeys.add(refKey);
      audioTracks.push({
        url: rawUrl,
        label: (matchedRef && matchedRef.label) || `Audio ${audioTracks.length + 1}`,
        language: (matchedRef && matchedRef.language) || "und",
        inlineManifest: ia.audioManifest
      });
    }

    // 3. Fallback for inferred sibling audio when no explicit master audio refs were matched
    if (!audioTracks.length && c.inlineManifest && inferredAudio && inferredAudio.audioManifest) {
      const base = inferredAudio.baseUrl || c.url;
      audioTracks.push({
        url: base,
        label: "Audio",
        language: "und",
        inlineManifest: inferredAudio.audioManifest
      });
    }

    // Derive top-level inlineAudioManifest / audioBaseUrl / safeAudioPlaylistUrl deterministically from audioTracks[0]
    const primaryAudio = audioTracks[0] || null;
    const inlineAudioManifest = (c.inlineManifest && primaryAudio && primaryAudio.inlineManifest) ? primaryAudio.inlineManifest : "";
    const audioBaseUrl = (primaryAudio && primaryAudio.inlineManifest) ? primaryAudio.url : "";
    const safeAudioPlaylistUrl = (!inlineAudioManifest && primaryAudio && !primaryAudio.inlineManifest) ? primaryAudio.url : "";
    const frameAudioRef = orderedRefs[0] || null;
    const needsAudioPlayHint = Boolean(isDecryptedInline && !inlineAudioManifest && !safeAudioPlaylistUrl && frameAudioRef);

    // Match any discovered multi-quality variant group in the same frame, attach cached inline manifests,
    // and auto-select the highest usable quality (while giving the user all tiers in qualityTracks to step down).
    const isTokenizedMediaUrl = (u) => {
      if (!u || typeof u !== "string") return false;
      if (/[?&](?:token|sig|signature|expires|exp|auth|key|md5|hash|hmac|hdnts|policy|st|verify)=|[?&][a-z]=[A-Za-z0-9._-]{16,}|eyJ[A-Za-z0-9_-]{10,}/i.test(u)) return true;
      try {
        return new URL(u).pathname.split("/").filter(Boolean).some((s) => s.length >= 24 && /[A-Za-z]/.test(s) && /[0-9_-]/.test(s));
      } catch (_) {
        return false;
      }
    };
    const lookupQualityInline = (rawUrl) => {
      const noFrag = stripFrag(rawUrl);
      const canon = canonicalUrl(rawUrl);
      const qm = bucket.qualityManifests.get(noFrag) ||
        Array.from(bucket.qualityManifests.values()).find((m) => matchFrame(m) && (stripFrag(m.url) === noFrag || canonicalUrl(m.url) === canon));
      if (qm && qm.inlineManifest) return qm;
      const vid = bucket.videos.get(rawUrl) ||
        rawList.find((v) => matchFrame(v) && (stripFrag(v.url) === noFrag || canonicalUrl(v.url) === canon));
      if (vid && vid.inlineManifest) return vid;
      return null;
    };

    const candCanon = canonicalUrl(c.url);
    const matchingGroup = Array.from(bucket.qualityGroups.values()).find((g) => {
      if (!matchFrame(g) || !Array.isArray(g.variants) || g.variants.length < 2) return false;
      if (g.anchorUrl && (stripFrag(g.anchorUrl) === stripFrag(c.url) || canonicalUrl(g.anchorUrl) === candCanon)) return true;
      return g.variants.some((v) => stripFrag(v.url) === stripFrag(c.url) || canonicalUrl(v.url) === candCanon);
    }) || null;

    let finalUrl = c.url;
    let finalInlineManifest = c.inlineManifest || "";
    let finalResolution = resolution;
    let finalResTier = resTier;
    let finalDuration = c.duration || 0;
    let finalIsMaster = !!c.isMaster;
    let qualityTracks = [];

    if (matchingGroup) {
      const rawTracks = [];
      const seenTrackUrls = new Set();
      for (const v of matchingGroup.variants) {
        if (!v || !v.url) continue;
        const noFragUrl = stripFrag(v.url);
        if (!noFragUrl || seenTrackUrls.has(noFragUrl)) continue;
        seenTrackUrls.add(noFragUrl);
        const cached = lookupQualityInline(v.url);
        const tTier = effectiveResolutionTier(v.width || (cached && cached.width) || 0, v.height || (cached && cached.height) || 0, v.url);
        const tLabel = v.label || formatResolutionTier(tTier) || (v.bandwidth ? `${Math.round(v.bandwidth / 1000)}k` : "Stream");
        const resolvedInline = (cached && cached.inlineManifest)
          ? absolutizeManifestUris(cached.inlineManifest, (cached && cached.finalUrl) || v.url)
          : "";
        rawTracks.push({
          url: v.url,
          label: tLabel,
          width: v.width || (cached && cached.width) || 0,
          height: v.height || (cached && cached.height) || tTier || 0,
          bandwidth: v.bandwidth || 0,
          tier: tTier,
          duration: (cached && cached.duration) || 0,
          inlineManifest: resolvedInline
        });
      }
      rawTracks.sort((a, b) => {
        if (b.tier !== a.tier) return b.tier - a.tier;
        return (b.bandwidth || 0) - (a.bandwidth || 0);
      });

      if (rawTracks.length >= 2) {
        // Auto-select highest usable quality:
        // - If current stream needed inlining (tokenized/IP-locked), only promote once the higher tier's inlineManifest is ready.
        // - For non-tokenized HLS masters, promote to the highest quality child variant (LocalMediaProxy preserves separate audio tracks!).
        const currentNeedsInline = Boolean(c.inlineManifest) || isTokenizedMediaUrl(c.url);
        const bestUsable = rawTracks.find((t) => (!currentNeedsInline && !isTokenizedMediaUrl(t.url)) || Boolean(t.inlineManifest) || stripFrag(t.url) === stripFrag(c.url));
        if (bestUsable && (bestUsable.tier > finalResTier || finalIsMaster)) {
          finalUrl = bestUsable.url;
          if (bestUsable.inlineManifest) {
            finalInlineManifest = bestUsable.inlineManifest;
          } else if (finalIsMaster && !currentNeedsInline) {
            finalInlineManifest = "";
          }
          finalIsMaster = false;
          if (bestUsable.label) finalResolution = bestUsable.label;
          if (bestUsable.tier > finalResTier) {
            const oldBonus = finalResTier >= 2160 ? 24 : finalResTier >= 1440 ? 22 : finalResTier >= 1080 ? 20 : finalResTier >= 720 ? 14 : finalResTier >= 480 ? 6 : 0;
            const newBonus = bestUsable.tier >= 2160 ? 24 : bestUsable.tier >= 1440 ? 22 : bestUsable.tier >= 1080 ? 20 : bestUsable.tier >= 720 ? 14 : bestUsable.tier >= 480 ? 6 : 0;
            score += (newBonus - oldBonus);
            finalResTier = bestUsable.tier;
          }
          if (bestUsable.duration > finalDuration) finalDuration = bestUsable.duration;
        }

        // Pack qualityTracks (highest -> lowest), avoiding duplicate inlineManifest for the active track
        // (stored in top-level inlineManifest) and capping total inline budget at 1.6 MB across inactive tiers.
        let inlineBudget = 1600000;
        const activeNoFrag = stripFrag(finalUrl);
        for (const t of rawTracks.slice(0, 6)) {
          const isActiveTrack = stripFrag(t.url) === activeNoFrag;
          let trackInline = null;
          if (!isActiveTrack && t.inlineManifest && t.inlineManifest.length <= inlineBudget) {
            trackInline = t.inlineManifest;
            inlineBudget -= t.inlineManifest.length;
          }
          qualityTracks.push({
            url: t.url,
            label: t.label,
            width: t.width || null,
            height: t.height || null,
            bandwidth: t.bandwidth || null,
            inlineManifest: trackInline
          });
        }
      }
    }

    const finalUrlLower = (finalUrl || "").toLowerCase();
    const finalFormat = finalUrlLower.includes(".m3u8") || (finalUrl === c.url && (c.contentType || "").toLowerCase().includes("mpegurl"))
      ? "HLS"
      : finalUrlLower.includes(".mpd")
      ? "DASH"
      : finalUrlLower.includes(".webm")
      ? "WEBM"
      : "MP4";
    const finalContentType = finalFormat === "HLS"
      ? "application/x-mpegurl"
      : finalFormat === "DASH"
      ? "application/dash+xml"
      : finalFormat === "WEBM"
      ? "video/webm"
      : "video/mp4";
    let finalHost = host;
    try { finalHost = new URL(finalUrl).hostname; } catch (_) {}

    scored.push({
      url: finalUrl,
      title: bucket.pageTitle || c.pageTitle || "Web Video",
      artworkUrl: bucket.artworkUrl || c.artworkUrl || "",
      contentType: finalContentType,
      source: c.source || "",
      format: finalFormat,
      resolution: finalResolution,
      duration: finalDuration,
      host: finalHost,
      referer: c.referer || "",
      userAgent: c.userAgent || "",
      cookies: c.cookies || "",
      isPlaying: !!c.isPlaying,
      isMaster: finalIsMaster,
      isEncryptedManifest: !!c.isEncryptedManifest,
      inlineManifest: finalInlineManifest,
      inlineAudioManifest,
      audioBaseUrl,
      audioPlaylistUrl: safeAudioPlaylistUrl,
      audioTracks,
      qualityTracks,
      needsAudioPlayHint,
      likelyAd: adFlag,
      freshLoadAt: c.freshLoadAt || c.observedAt || 0,
      score
    });
  }

  scored.sort((a, b) => (b.score - a.score) || ((b.freshLoadAt || 0) - (a.freshLoadAt || 0)));

  // Collapse duplicate promoted quality-group siblings (e.g. when both 1080p and 720p loaded and promoted to 4K)
  const dedupedScored = [];
  const seenFinalUrls = new Set();
  for (const item of scored) {
    const uKey = String(item.url || "").split("#")[0];
    if (seenFinalUrls.has(uKey)) continue;
    seenFinalUrls.add(uKey);
    dedupedScored.push(item);
  }
  scored.length = 0;
  for (const item of dedupedScored) scored.push(item);

  // Deduplicate subtitles by base URL and classify language with strict precedence:
  // (1) explicit rawLang -> (2) explicit rawLabel -> (3) URL pathname only (never hostname/TLD/hashes!)
  const matchLangStrict = (text, isPath = false) => {
    const s = String(text || "").toLowerCase().trim();
    if (!s) return "";
    const tok = (pat) => new RegExp(`(?:^|[^a-z0-9])(?:${pat})(?:$|[^a-z0-9])`).test(s);
    if (/chinese|mandarin|cantonese|simplified|traditional|中文|简体|簡體|繁體|繁体|简中|繁中|中字|国语|國語|汉语|漢語|华语|華語|粵語|粤语|双语|雙語/.test(s) ||
        tok("zh(?:[-_](?:cn|tw|hk|sg|hans|hant))?|zhcn|zhtw|zho|chi|chs|cht|cmn|yue|hans|hant|cn")) return "zh";
    if (/arabic|العربية/.test(s) || tok("ara|ar")) return "ar";
    if (/spanish|español/.test(s) || tok("spa|es(?:[-_](?:419|es|la|mx))?")) return "es";
    if (/french|français/.test(s) || tok("fra|fre|fr(?:[-_](?:fr|ca))?")) return "fr";
    if (/german|deutsch/.test(s) || tok("deu|ger|de(?:[-_]de)?")) return "de";
    if (/japanese|日本語/.test(s) || tok("jpn|ja(?:[-_]jp)?|jp")) return "ja";
    if (/korean|한국어/.test(s) || tok("kor|ko(?:[-_]kr)?")) return "ko";
    if (/portuguese|português/.test(s) || tok("por|pt(?:[-_](?:br|pt))?")) return "pt";
    if (/italian|italiano/.test(s) || tok("ita|it(?:[-_]it)?")) return "it";
    if (/russian|русский/.test(s) || tok("rus|ru(?:[-_]ru)?")) return "ru";
    if (/indonesian|bahasa/.test(s) || (!isPath && tok("ind|id")) || tok("ind")) return "id";
    if (/vietnamese|tiếng việt/.test(s) || tok("vie|vi")) return "vi";
    if (/thai|ไทย/.test(s) || tok("tha|th")) return "th";
    if (/turkish|türkçe/.test(s) || tok("tur|tr")) return "tr";
    if (/polish|polski/.test(s) || tok("pol|pl")) return "pl";
    if (/romanian|română/.test(s) || tok("ron|rum|ro")) return "ro";
    if (/english/.test(s) || tok("eng|en(?:[-_](?:us|gb|uk|au|ca))?")) return "en";
    return "";
  };

  const normalizeSubLang = (rawLabel, rawLang, url) => {
    const direct = (rawLang || "").trim().toLowerCase();
    if (direct && direct !== "und" && direct !== "unknown") {
      const fromDirect = matchLangStrict(direct, false);
      if (fromDirect) return fromDirect;
      const base = direct.split(/[-_]/)[0];
      if (base.length === 2 || base.length === 3) return base;
    }
    const fromLabel = matchLangStrict(rawLabel, false);
    if (fromLabel) return fromLabel;
    let pathname = "";
    try { pathname = new URL(url).pathname; } catch (_) { pathname = String(url || "").split(/[?#]/)[0]; }
    const fromPath = matchLangStrict(pathname, true);
    if (fromPath) return fromPath;
    return "und";
  };

  const normalizeSubLabel = (rawLabel, normLang, url) => {
    const lbl = (rawLabel || "").trim();
    const combined = `${lbl} ${url || ""}`.toLowerCase();
    const qualifier =
      /signs|songs/.test(combined) ? " (Signs & Songs)" :
      /forced/.test(combined) ? " (Forced)" :
      /dubtitle/.test(combined) ? " (Dubtitles)" :
      /\bcc\b|closed.?cap|sdh/.test(combined) ? " (CC)" : "";
    const isGeneric = !lbl || /^(?:subtitles|captions|unknown|default|und|[a-z]{2,3}(?:[-_][a-z0-9]{2,4})?)$/i.test(lbl);
    if (isGeneric) {
      const langNames = {
        en: "English", zh: "Chinese", es: "Spanish", fr: "French", de: "German",
        pt: "Portuguese", ja: "Japanese", ko: "Korean", it: "Italian", ar: "Arabic",
        ru: "Russian", id: "Indonesian", vi: "Vietnamese", th: "Thai", tr: "Turkish",
        pl: "Polish", ro: "Romanian"
      };
      if (langNames[normLang]) return `${langNames[normLang]}${qualifier}`;
    }
    return lbl || "Subtitles";
  };

  const seenSubKeys = new Set();
  const subtitles = Array.from(bucket.subtitles.values())
    .filter((s) => {
      const baseKey = (s.url || "").split("?")[0].split("#")[0];
      if (!baseKey || seenSubKeys.has(baseKey)) return false;
      seenSubKeys.add(baseKey);
      return true;
    })
    .map((s) => {
      const language = normalizeSubLang(s.label, s.language, s.url);
      return {
        url: s.url,
        label: normalizeSubLabel(s.label, language, s.url),
        language
      };
    })
    .sort((a, b) => {
      const rank = (s) => {
        const lbl = (s.label || "").toLowerCase();
        const lang = (s.language || "").toLowerCase();
        const mentionsOther = /chinese|中文|简体|簡體|繁體|繁体|bilingual|双语|雙語|arabic|spanish|french|japanese|korean/.test(lbl);
        const isEn = (lang === "en" && !mentionsOther) || (lang === "und" && (lbl.includes("english") || lbl.includes("full subtitle")) && !mentionsOther);
        const isSecondary = lbl.includes("dubtitle") || lbl.includes("signs") || lbl.includes("songs") || lbl.includes("forced") || lbl.includes("(cc)") || lbl.includes("sdh") || lbl.includes("hearing impaired");
        if (isEn && !isSecondary) return 0;
        if (isEn) return 1;
        if (lang === "und" && !mentionsOther) return 2;
        return 3;
      };
      const ra = rank(a);
      const rb = rank(b);
      if (ra !== rb) return ra - rb;
      return (a.label || "").localeCompare(b.label || "");
    });

  const embeddedSegments = Array.from(bucket.skipSegments.values())
    .sort((a, b) => a.start - b.start)
    .slice(0, 16);

  return {
    streams: scored,
    hiddenAdCount,
    subtitles,
    embeddedSegments,
    chapterTrackUrl: bucket.chapterTrackUrl || ""
  };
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

async function getCastDevicesState() {
  try {
    const [cachedRes, lastRes] = await Promise.all([
      browser.storage.local.get(CACHED_DEVICES_KEY),
      browser.storage.local.get(DEVICE_STORAGE_KEY)
    ]);
    const devices = Array.isArray(cachedRes[CACHED_DEVICES_KEY]) ? cachedRes[CACHED_DEVICES_KEY] : [];
    const rawLast = lastRes[DEVICE_STORAGE_KEY];
    const lastDevice = (rawLast && typeof rawLast === "object" && rawLast.id)
      ? { id: String(rawLast.id), name: String(rawLast.name || "") }
      : null;
    return { devices, lastDevice };
  } catch (_) {
    return { devices: [], lastDevice: null };
  }
}

async function discoverCastDevices() {
  if (discoverDevicesInFlight) return discoverDevicesInFlight;
  discoverDevicesInFlight = (async () => {
    const cached = await getCastDevicesState();
    let devices = cached.devices;
    let error = "";
    let fromCache = cached.devices.length > 0;
    try {
      if (browser.runtime && typeof browser.runtime.sendNativeMessage === "function") {
        const resp = await browser.runtime.sendNativeMessage("com.ankur.safaricast", {
          action: "discover_devices"
        });
        if (resp && resp.error) {
          error = String(resp.error);
        }
        if (resp && Array.isArray(resp.devices) && resp.devices.length > 0) {
          devices = resp.devices;
          fromCache = Boolean(error);
          if (!error) {
            await browser.storage.local.set({ [CACHED_DEVICES_KEY]: devices });
          }
        }
      }
    } catch (err) {
      error = String(err && err.message ? err.message : err);
    }
    return { devices, lastDevice: cached.lastDevice, error, fromCache };
  })();
  try {
    return await discoverDevicesInFlight;
  } finally {
    discoverDevicesInFlight = null;
  }
}

async function getOverlayConfig() {
  try {
    const res = await browser.storage.local.get(DEVICE_STORAGE_KEY);
    const device = (res[DEVICE_STORAGE_KEY] && res[DEVICE_STORAGE_KEY].id) ? res[DEVICE_STORAGE_KEY] : null;
    return { device };
  } catch (_) {
    return { device: null };
  }
}

function buildOverlayPayload(tabId, cfg) {
  const bucket = tabState.get(tabId);
  if (!bucket) {
    return { type: "OVERLAY_STATE", topStream: null, subtitles: [], embeddedSegments: [], chapterTrackUrl: "", device: cfg.device };
  }
  const { streams, subtitles, embeddedSegments, chapterTrackUrl } = scoreAndRankTab(bucket);
  const topStream = streams.find((s) => !s.likelyAd) || null;
  return {
    type: "OVERLAY_STATE",
    topStream,
    subtitles: subtitles.slice(0, 12),
    embeddedSegments,
    chapterTrackUrl,
    device: cfg.device
  };
}

function scheduleOverlayPush(tabId, force = false) {
  if (tabId == null) return;
  const prev = overlayPushTimers.get(tabId);
  if (prev) clearTimeout(prev);
  const t = setTimeout(async () => {
    overlayPushTimers.delete(tabId);
    const bucket = tabState.get(tabId);
    const cfg = await getOverlayConfig();
    const payload = buildOverlayPayload(tabId, cfg);
    if (bucket) {
      const top = payload.topStream;
      const audioSig = top && Array.isArray(top.audioTracks)
        ? top.audioTracks.map((tr) => `${tr ? tr.url : ""}:${tr ? tr.label : ""}:${(tr && tr.inlineManifest) ? tr.inlineManifest.length : 0}`).join(",")
        : "";
      const qualSig = top && Array.isArray(top.qualityTracks)
        ? top.qualityTracks.map((q) => `${q ? q.url : ""}:${q ? q.label : ""}:${(q && q.inlineManifest) ? q.inlineManifest.length : 0}`).join(",")
        : "";
      const subSig = (payload.subtitles || []).map((x) => `${x.url}|${x.language || ""}|${x.label || ""}`).join(",");
      const sig = `${top ? top.url : ""}|${top ? (top.resolution || "") : ""}|${top ? (top.inlineManifest || "").length : 0}|${top ? (top.inlineAudioManifest || "").length : 0}|${audioSig}|${qualSig}|${subSig}|${(payload.embeddedSegments || []).length}|${payload.chapterTrackUrl || ""}|${cfg.device ? cfg.device.id : ""}`;
      if (!force && sig === bucket.lastOverlaySig) return;
      bucket.lastOverlaySig = sig;
    }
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

function shouldResetForUrlChange(prevFullUrl, nextFullUrl) {
  if (!prevFullUrl || !nextFullUrl || prevFullUrl === nextFullUrl) return false;
  const [prevBase, prevHash = ""] = prevFullUrl.split("#");
  const [nextBase, nextHash = ""] = nextFullUrl.split("#");
  if (prevBase !== nextBase) return true;
  // Only reset on hash-only changes when switching between two distinct non-empty hashes
  // (e.g. #ep=1 -> #ep=2). Never reset when going from hashless -> #ep=1 during initial page hydration!
  return Boolean(prevHash && nextHash && prevHash !== nextHash);
}

function handleTabNavigation(tabId, newUrl) {
  if (tabId == null || !newUrl) return false;
  const cleanNew = newUrl.split("#")[0];
  const existing = tabState.get(tabId);
  let didReset = false;
  if (existing) {
    const prevFull = existing.pageUrl || existing.pageUrlNoHash || "";
    if (prevFull && shouldResetForUrlChange(prevFull, newUrl)) {
      didReset = true;
      tabState.delete(tabId);
      try { browser.action.setBadgeText({ tabId, text: "" }); } catch (_) {}
      browser.tabs.sendMessage(tabId, { type: "SPA_RESET" }).catch(() => {});
    }
  }
  const fresh = getTabBucket(tabId);
  fresh.pageUrl = newUrl;
  fresh.pageUrlNoHash = cleanNew;
  try { fresh.pageHost = new URL(newUrl).hostname.toLowerCase(); } catch (_) {}
  return didReset;
}

browser.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
  let urlChanged = false;
  if (changeInfo.url) {
    urlChanged = handleTabNavigation(tabId, changeInfo.url);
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
      if (!b.pageUrl) b.pageUrl = tab.url;
      if (!b.pageUrlNoHash) b.pageUrlNoHash = tab.url.split("#")[0];
    } catch (_) {}
  }
});

browser.runtime.onMessage.addListener((msg, sender) => {
  if (!msg || typeof msg !== "object") return;

  if (msg.type === "GET_SHIELD_STATE") {
    const reqHost = (msg.host || "").toLowerCase();
    let tabHost = "";
    try {
      if (sender && sender.tab && sender.tab.url) {
        tabHost = new URL(sender.tab.url).hostname.toLowerCase();
      }
    } catch (_) {}
    return getPausedHosts().then((paused) => ({
      enabled: !paused.includes(reqHost) && !(tabHost && paused.includes(tabHost))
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

  if (msg.type === "GET_CAST_DEVICES") {
    return getCastDevicesState();
  }

  if (msg.type === "DISCOVER_DEVICES") {
    return discoverCastDevices();
  }

  if (msg.type === "SAVE_LAST_DEVICE") {
    const dev = msg.device;
    if (dev && typeof dev.id === "string" && dev.id) {
      return browser.storage.local.set({
        [DEVICE_STORAGE_KEY]: { id: dev.id, name: String(dev.name || "") }
      }).then(() => ({ ok: true })).catch(() => ({ ok: false }));
    }
    return Promise.resolve({ ok: false });
  }

  if (msg.type === "TV_SELECTION_CHANGED") {
    const tid = msg.tabId ?? sender?.tab?.id;
    if (tid != null) scheduleOverlayPush(tid, true);
    return;
  }

  const tabId = msg.tabId ?? sender?.tab?.id;
  if (tabId == null) return;
  const bucket = getTabBucket(tabId);

  if (msg.type === "GET_OVERLAY_STATE") {
    return getOverlayConfig().then((cfg) => buildOverlayPayload(tabId, cfg));
  }

  if (msg.type === "SPA_NAV" && typeof msg.url === "string" && msg.url) {
    handleTabNavigation(tabId, msg.url);
    return;
  }

  if (msg.type === "SHIELD_BLOCKED") {
    bucket.shieldBlocked += 1;
    return;
  }

  const frameId = sender?.frameId ?? 0;

  if ((msg.type === "FRAME_INIT" || msg.type === "FRAME_UNLOAD") && frameId !== 0) {
    for (const [k, v] of bucket.videos.entries()) {
      if (v.frameId === frameId) bucket.videos.delete(k);
    }
    for (const [k, v] of bucket.audioManifests.entries()) {
      if (v.frameId === frameId) bucket.audioManifests.delete(k);
    }
    for (const [k, v] of bucket.audioTrackRefs.entries()) {
      if (v.frameId === frameId) bucket.audioTrackRefs.delete(k);
    }
    for (const [k, v] of bucket.qualityGroups.entries()) {
      if (v.frameId === frameId) bucket.qualityGroups.delete(k);
    }
    for (const [k, v] of bucket.qualityManifests.entries()) {
      if (v.frameId === frameId) bucket.qualityManifests.delete(k);
    }
    for (const [k, v] of bucket.subtitles.entries()) {
      if (v.frameId === frameId) bucket.subtitles.delete(k);
    }
    for (const [k, v] of bucket.framePlayback.entries()) {
      if (v.frameId === frameId) bucket.framePlayback.delete(k);
    }
    scheduleOverlayPush(tabId);
    return;
  }

  if (msg.type === "VIDEO_CANDIDATE" && msg.candidate && msg.candidate.url) {
    const c = msg.candidate;
    if (c.isTopFrame && c.pageTitle) bucket.pageTitle = c.pageTitle;
    if (c.artworkUrl && (c.isTopFrame || !bucket.artworkUrl)) bucket.artworkUrl = c.artworkUrl;
    const prev = bucket.videos.get(c.url) || {};
    const nowTs = typeof c.observedAt === "number" && c.observedAt > 0 ? c.observedAt : Date.now();
    const isPassivePoll = (c.source === "dom_video" || c.source === "perf") && !c.isPlaying;
    const prevFresh = prev.freshLoadAt || 0;
    const freshLoadAt = !prevFresh
      ? nowTs
      : (isPassivePoll ? prevFresh : Math.max(prevFresh, nowTs));
    const sourceRank = (s) => (s === "decrypted_m3u8" || s === "fetch_decoded" ? 3 : (s === "fetch" || s === "xhr" || s === "fetch_sniff" || s === "xhr_sniff" ? 2 : 1));
    const bestSource = (prev.source && sourceRank(prev.source) > sourceRank(c.source)) ? prev.source : c.source;
    bucket.videos.set(c.url, {
      ...prev,
      ...c,
      source: bestSource,
      frameId,
      observedAt: Math.max(prev.observedAt || 0, nowTs),
      freshLoadAt,
      duration: Math.max(prev.duration || 0, c.duration || 0),
      height: Math.max(prev.height || 0, c.height || 0),
      width: Math.max(prev.width || 0, c.width || 0),
      visibleArea: Math.max(prev.visibleArea || 0, c.visibleArea || 0),
      isMaster: !!(prev.isMaster || c.isMaster),
      isMedia: !!(prev.isMedia || c.isMedia),
      isEncryptedManifest: !!(c.isEncryptedManifest && !c.inlineManifest && !prev.inlineManifest),
      inlineManifest: c.inlineManifest || prev.inlineManifest || "",
      childUrls: (c.childUrls && c.childUrls.length) ? c.childUrls : (prev.childUrls || []),
      lastInteractionAt: Math.max(prev.lastInteractionAt || 0, c.lastInteractionAt || 0)
    });
    updateBadge(tabId);
    return;
  }

  if (msg.type === "QUALITY_VARIANTS" && msg.group && Array.isArray(msg.group.variants) && msg.group.variants.length >= 2) {
    const g = msg.group;
    const key = g.variants.map((v) => String(v && v.url ? v.url : "").split("#")[0]).sort().join("|");
    if (key) {
      bucket.qualityGroups.set(key, {
        anchorUrl: g.anchorUrl || "",
        variants: g.variants,
        frameId,
        frameUrl: g.frameUrl || ""
      });
      scheduleOverlayPush(tabId);
    }
    return;
  }

  if (msg.type === "QUALITY_MANIFEST" && msg.manifest && msg.manifest.url && msg.manifest.inlineManifest) {
    const m = msg.manifest;
    const key = String(m.url).split("#")[0];
    bucket.qualityManifests.set(key, {
      ...m,
      frameId
    });
    scheduleOverlayPush(tabId);
    return;
  }

  if (msg.type === "AUDIO_MANIFEST" && msg.audio && msg.audio.audioManifest) {
    const aKey = msg.audio.baseUrl || msg.audio.url || msg.audio.frameUrl || "default";
    const prev = bucket.audioManifests.get(aKey);
    const isPrefetch = !!msg.audio.prefetched;
    const playedAt = isPrefetch ? 0 : (msg.audio.observedAt || Date.now());
    // Never let a background prefetch overwrite an actively played decrypted audio manifest!
    if (!prev || (!isPrefetch) || !(prev.playedAt > 0)) {
      bucket.audioManifests.set(aKey, { ...msg.audio, frameId, playedAt });
      scheduleOverlayPush(tabId);
    }
    return;
  }

  if (msg.type === "ENCRYPTED_AUDIO_REF" && msg.url) {
    bucket.encryptedAudioUrls.add(msg.url);
    return;
  }

  if (msg.type === "AUDIO_TRACK_REF" && msg.audioRef && msg.audioRef.url) {
    const key = msg.audioRef.url;
    const prev = bucket.audioTrackRefs.get(key);
    const incoming = { ...msg.audioRef, frameId };
    const isRichLabel = (l) => l && l.toLowerCase() !== "audio" && l.toLowerCase() !== "default";
    if (!prev) {
      bucket.audioTrackRefs.set(key, incoming);
      scheduleOverlayPush(tabId);
    } else if (
      (!isRichLabel(prev.label) && isRichLabel(incoming.label)) ||
      (!prev.language && incoming.language) ||
      (!prev.isDefault && incoming.isDefault)
    ) {
      bucket.audioTrackRefs.set(key, {
        ...prev,
        frameId,
        label: isRichLabel(incoming.label) ? incoming.label : prev.label,
        language: incoming.language || prev.language,
        isDefault: !!(prev.isDefault || incoming.isDefault)
      });
      scheduleOverlayPush(tabId);
    }
    return;
  }

  if (msg.type === "SUBTITLE_CANDIDATE" && msg.subtitle && msg.subtitle.url) {
    const baseKey = msg.subtitle.url.split("#")[0].split("?")[0];
    const prev = bucket.subtitles.get(baseKey);
    const inc = { ...msg.subtitle, frameId };
    const srcRank = (s) => (s === "json" || s === "dom_track" || s === "hls_media") ? 2 : (s === "fetch" || s === "xhr" ? 1 : 0);
    const isRich = (item) => Boolean(item && item.hasExplicitMeta && item.label && !/^(?:subtitles|captions|unknown|default|und)$/i.test(item.label.trim()));
    if (!prev) {
      bucket.subtitles.set(baseKey, inc);
      scheduleOverlayPush(tabId);
    } else {
      const incBetterLabel = isRich(inc) && (!isRich(prev) || srcRank(inc.source) >= srcRank(prev.source));
      const mergedLabel = incBetterLabel ? inc.label : (prev.label || inc.label);
      const incHasLang = Boolean(inc.language && inc.language !== "und");
      const prevHasLang = Boolean(prev.language && prev.language !== "und");
      const mergedLang = (incHasLang && (!prevHasLang || srcRank(inc.source) >= srcRank(prev.source)))
        ? inc.language
        : (prev.language || inc.language || "und");
      const mergedExplicit = !!(prev.hasExplicitMeta || inc.hasExplicitMeta);
      const mergedSource = srcRank(inc.source) >= srcRank(prev.source) ? inc.source : prev.source;
      if (mergedLabel !== prev.label || mergedLang !== prev.language || inc.url !== prev.url) {
        bucket.subtitles.set(baseKey, {
          ...prev,
          ...inc,
          label: mergedLabel,
          language: mergedLang,
          hasExplicitMeta: mergedExplicit,
          source: mergedSource
        });
        scheduleOverlayPush(tabId);
      }
    }
    return;
  }

  if (msg.type === "SKIP_SEGMENTS" && Array.isArray(msg.segments)) {
    for (const seg of msg.segments) {
      if (!seg || typeof seg.start !== "number" || typeof seg.end !== "number" || seg.end <= seg.start) continue;
      const sig = `${seg.kind}|${seg.start}|${seg.end}`;
      bucket.skipSegments.set(sig, {
        kind: seg.kind,
        start: seg.start,
        end: seg.end,
        title: seg.title || ""
      });
    }
    scheduleOverlayPush(tabId);
    return;
  }

  if (msg.type === "CHAPTER_TRACK" && typeof msg.url === "string" && msg.url) {
    bucket.chapterTrackUrl = msg.url;
    scheduleOverlayPush(tabId);
    return;
  }

  if (msg.type === "FRAME_PLAYBACK" && msg.playback && msg.playback.frameUrl) {
    bucket.framePlayback.set(msg.playback.frameUrl, { ...msg.playback, frameId });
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
    return Promise.all([getPausedHosts(), getFilterMeta()]).then(([paused, filterMeta]) => {
      // Trigger non-blocking 24h auto-refresh in background if stale
      if (!filterMeta.lastUpdatedAt || Date.now() - filterMeta.lastUpdatedAt >= FILTER_UPDATE_INTERVAL_MS) {
        maybeAutoUpdateFilters();
      }
      const ranked = scoreAndRankTab(bucket);
      const host = (msg.host || bucket.pageHost || "").toLowerCase();
      return {
        ...ranked,
        host,
        shieldEnabled: !paused.includes(host),
        shieldBlocked: bucket.shieldBlocked
      };
    });
  }
});

// Restore dynamic allow-rules and trigger 24h uBO filter auto-update on wake
getPausedHosts().then(syncDynamicAllowRules);
maybeAutoUpdateFilters();
