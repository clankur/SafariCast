let activeTabId = null;
let activeHost = "";
let currentStreams = [];
let currentSubtitles = [];
let currentEmbeddedSegments = [];
let currentChapterTrackUrl = "";
let currentPageMeta = null;
let discoveredDevices = [];
let selectedDeviceId = "";
let selectedDeviceName = "";
let preparedHeroDeepLink = "";
let preparedHeroKey = "";
let heroBuildSeq = 0;

const DEVICE_STORAGE_KEY = "safaricast_selected_tv";
const CACHED_DEVICES_KEY = "safaricast_cached_tvs";
const LOCAL_DEVICE_ID = "__local__";
const LOCAL_DEVICE_NAME = "SharePlay (This Device)";

function formatDuration(sec) {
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

function base64URLEncodeUTF8(str) {
  return bytesToBase64URL(new TextEncoder().encode(str));
}

async function encodePayloadParam(obj) {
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
        setTimeout(() => reject(new Error("compress timeout")), 800)
      );
      return await Promise.race([compressPromise, timeoutPromise]);
    } catch (_) {}
  }
  return `p=${base64URLEncodeUTF8(jsonStr)}`;
}

function showToast(msg, durationMs = 2600) {
  const el = document.getElementById("toast");
  el.textContent = msg;
  el.classList.remove("hidden");
  clearTimeout(el.__t);
  el.__t = setTimeout(() => el.classList.add("hidden"), durationMs);
}

function updateCastButtonLabel() {
  const btn = document.getElementById("heroCastBtn");
  if (!btn) return;
  const isLocal = selectedDeviceId === LOCAL_DEVICE_ID;
  btn.classList.toggle("local-mode", isLocal);
  if (isLocal) {
    btn.textContent = "Watch with SharePlay";
  } else {
    btn.textContent = selectedDeviceName ? `Cast to ${selectedDeviceName}` : "Cast to TV";
  }
}

function renderDevicePicker(scanning = false) {
  const select = document.getElementById("tvSelect");
  const dot = document.getElementById("tvDot");
  select.innerHTML = "";

  const allTargets = [
    ...discoveredDevices,
    { id: LOCAL_DEVICE_ID, name: LOCAL_DEVICE_NAME, model: "" }
  ];

  const hasMatch = allTargets.some((d) => d.id === selectedDeviceId);
  if (!hasMatch) {
    if (discoveredDevices.length > 0) {
      selectedDeviceId = discoveredDevices[0].id;
      selectedDeviceName = discoveredDevices[0].name;
    } else if (!scanning) {
      selectedDeviceId = LOCAL_DEVICE_ID;
      selectedDeviceName = LOCAL_DEVICE_NAME;
    }
  } else {
    const found = allTargets.find((d) => d.id === selectedDeviceId);
    if (found) selectedDeviceName = found.name;
  }

  dot.className = scanning && !discoveredDevices.length && selectedDeviceId !== LOCAL_DEVICE_ID
    ? "tv-dot scanning"
    : "tv-dot ready";

  if (!discoveredDevices.length && scanning && selectedDeviceId !== LOCAL_DEVICE_ID) {
    const scanningOpt = document.createElement("option");
    scanningOpt.value = "";
    scanningOpt.textContent = "Searching for TVs…";
    scanningOpt.selected = true;
    select.appendChild(scanningOpt);
  }

  for (const d of allTargets) {
    const opt = document.createElement("option");
    opt.value = d.id;
    opt.textContent = d.model ? `${d.name} (${d.model})` : d.name;
    if (d.id === selectedDeviceId) opt.selected = true;
    select.appendChild(opt);
  }

  updateCastButtonLabel();
}

async function discoverTVs() {
  renderDevicePicker(true);
  try {
    const resp = await browser.runtime.sendNativeMessage("com.ankur.safaricast", {
      action: "discover_devices"
    });
    if (resp && Array.isArray(resp.devices) && resp.devices.length > 0) {
      discoveredDevices = resp.devices;
      await browser.storage.local.set({ [CACHED_DEVICES_KEY]: discoveredDevices });
    } else if (resp && resp.error && !discoveredDevices.length) {
      showToast("Open SafariCast once to allow Local Network");
    }
  } catch (_) {}
  renderDevicePicker(false);
}

async function loadSavedTVState() {
  try {
    const saved = await browser.storage.local.get([DEVICE_STORAGE_KEY, CACHED_DEVICES_KEY]);
    if (Array.isArray(saved[CACHED_DEVICES_KEY]) && saved[CACHED_DEVICES_KEY].length > 0) {
      discoveredDevices = saved[CACHED_DEVICES_KEY];
    }
    if (saved[DEVICE_STORAGE_KEY] && saved[DEVICE_STORAGE_KEY].id) {
      selectedDeviceId = saved[DEVICE_STORAGE_KEY].id;
      selectedDeviceName = saved[DEVICE_STORAGE_KEY].name || "";
    }
  } catch (_) {}
  renderDevicePicker(true);
  discoverTVs();
}

async function buildDeepLink(stream) {
  let pageMeta = currentPageMeta ? { ...currentPageMeta } : {};
  if (currentEmbeddedSegments.length) {
    pageMeta.embeddedSegments = currentEmbeddedSegments.slice(0, 16);
  }
  if (currentChapterTrackUrl) {
    pageMeta.chapterTrackURL = currentChapterTrackUrl;
  }
  if (!Object.keys(pageMeta).length) pageMeta = null;

  const payload = {
    url: stream.url,
    title: stream.title,
    artworkURL: stream.artworkUrl || null,
    contentType: stream.contentType,
    referer: stream.referer,
    userAgent: stream.userAgent,
    cookies: stream.cookies,
    subtitles: currentSubtitles.slice(0, 12),
    audioTracks: Array.isArray(stream.audioTracks) && stream.audioTracks.length ? stream.audioTracks.slice(0, 6) : null,
    duration: stream.duration || null,
    resolution: stream.resolution || null,
    deviceId: selectedDeviceId || null,
    deviceName: selectedDeviceName || null,
    inlineManifest: stream.inlineManifest || null,
    inlineAudioManifest: stream.inlineAudioManifest || null,
    audioBaseURL: stream.audioBaseUrl || null,
    audioPlaylistURL: stream.audioPlaylistUrl || null,
    pageMeta
  };
  const param = await encodePayloadParam(payload);
  return `safaricast://cast?${param}`;
}

function deepLinkCacheKey(stream) {
  const subSig = currentSubtitles.slice(0, 12).map((x) => `${x.url}|${x.language || ""}|${x.label || ""}`).join(",");
  const audioSig = Array.isArray(stream.audioTracks)
    ? stream.audioTracks.map((t) => `${t ? t.url : ""}:${t ? t.label : ""}:${(t && t.inlineManifest) ? t.inlineManifest.length : 0}`).join(",")
    : "";
  return `${stream.url}|${stream.title}|${selectedDeviceId}|${subSig}|${currentEmbeddedSegments.length}|${currentChapterTrackUrl}|${(stream.inlineManifest || "").length}|${(stream.inlineAudioManifest || "").length}|${audioSig}`;
}

async function prebuildHeroDeepLink() {
  const top = currentStreams && currentStreams[0];
  if (!top) {
    heroBuildSeq += 1;
    preparedHeroDeepLink = "";
    preparedHeroKey = "";
    return;
  }
  const key = deepLinkCacheKey(top);
  if (key === preparedHeroKey && preparedHeroDeepLink) return;
  preparedHeroDeepLink = "";
  preparedHeroKey = "";
  const buildSeq = ++heroBuildSeq;
  try {
    const built = await buildDeepLink(top);
    if (buildSeq !== heroBuildSeq) return;
    preparedHeroDeepLink = built;
    preparedHeroKey = key;
  } catch (_) {
    if (buildSeq === heroBuildSeq) {
      preparedHeroDeepLink = "";
      preparedHeroKey = "";
    }
  }
}

async function castStream(stream) {
  const isHero = currentStreams.length > 0 && currentStreams[0].url === stream.url;
  const key = deepLinkCacheKey(stream);

  let deepLink = (isHero && key === preparedHeroKey && preparedHeroDeepLink)
    ? preparedHeroDeepLink
    : "";

  if (!deepLink) {
    showToast("Preparing cast link…", 2000);
    deepLink = await buildDeepLink(stream);
  }

  if (activeTabId != null) {
    try {
      const sendPromise = browser.tabs.sendMessage(activeTabId, {
        type: "OPEN_SAFARICAST",
        url: deepLink
      });
      sendPromise.then(() => {
        window.close();
      }).catch((err) => {
        showToast(`Send failed (${err && err.message ? err.message : "reload tab"}). Tap Copy instead.`, 4000);
      });
      return;
    } catch (err) {
      showToast(`Error: ${err && err.message ? err.message : err}`, 4000);
      return;
    }
  }

  showToast("No active tab — tap Copy and paste inside SafariCast.", 3500);
}

function renderStreams(data) {
  const shieldBtn = document.getElementById("shieldBtn");
  const shieldText = document.getElementById("shieldText");
  const shieldOn = data.shieldEnabled !== false;
  shieldBtn.classList.toggle("on", shieldOn);
  const blocked = (data.shieldBlocked || 0) + (data.hiddenAdCount || 0);
  shieldText.textContent = shieldOn
    ? (blocked > 0 ? `Shield • ${blocked}` : "Shield On")
    : "Shield Off";

  currentStreams = data.streams || [];
  currentSubtitles = data.subtitles || [];
  currentEmbeddedSegments = Array.isArray(data.embeddedSegments) ? data.embeddedSegments : [];
  currentChapterTrackUrl = data.chapterTrackUrl || "";

  const emptyState = document.getElementById("emptyState");
  const heroSection = document.getElementById("heroSection");
  const otherSection = document.getElementById("otherSection");
  const otherList = document.getElementById("otherList");

  if (!currentStreams.length) {
    heroBuildSeq += 1;
    preparedHeroDeepLink = "";
    preparedHeroKey = "";
    emptyState.classList.remove("hidden");
    heroSection.classList.add("hidden");
    otherSection.classList.add("hidden");
    return;
  }

  emptyState.classList.add("hidden");
  heroSection.classList.remove("hidden");

  const top = currentStreams[0];
  document.getElementById("heroTitle").textContent = top.title || "Web Video";
  document.getElementById("heroStatus").textContent = top.isPlaying ? "● Active Video" : (top.likelyAd ? "⚠ Short Clip" : "● Detected");
  document.getElementById("heroDomain").textContent = top.host || top.url;

  const metaEl = document.getElementById("heroMeta");
  metaEl.innerHTML = "";
  const pills = [top.format];
  if (top.resolution) pills.push(top.resolution);
  const dur = formatDuration(top.duration);
  if (dur) pills.push(dur);
  if (currentSubtitles.length > 0) pills.push(`CC (${currentSubtitles.length})`);
  if (top.needsAudioPlayHint) pills.push("Play for Audio");

  for (const label of pills) {
    const span = document.createElement("span");
    span.className = "pill";
    span.textContent = label;
    metaEl.appendChild(span);
  }

  updateCastButtonLabel();
  prebuildHeroDeepLink();
  document.getElementById("heroCastBtn").onclick = () => castStream(top);
  document.getElementById("heroCopyBtn").onclick = async () => {
    try {
      if (top.inlineManifest) {
        const key = deepLinkCacheKey(top);
        const link = (key === preparedHeroKey && preparedHeroDeepLink)
          ? preparedHeroDeepLink
          : await buildDeepLink(top);
        await navigator.clipboard.writeText(link);
        showToast("SafariCast link copied");
      } else {
        await navigator.clipboard.writeText(top.url);
        showToast("Video URL copied");
      }
    } catch (_) {
      showToast("Could not copy URL");
    }
  };

  const rest = currentStreams.slice(1);
  if (!rest.length) {
    otherSection.classList.add("hidden");
    return;
  }

  otherSection.classList.remove("hidden");
  document.getElementById("drawerLabel").textContent = `Other detected streams (${rest.length})`;
  otherList.innerHTML = "";

  for (const s of rest) {
    const row = document.createElement("div");
    row.className = s.likelyAd ? "stream-row ad-row" : "stream-row";

    const info = document.createElement("div");
    info.className = "stream-info";

    const name = document.createElement("div");
    name.className = "stream-name";
    name.textContent = `${s.resolution ? s.resolution + " " : ""}${s.format}${s.isMaster ? " Master" : ""}`;

    const sub = document.createElement("div");
    sub.className = "stream-sub";
    const parts = [formatDuration(s.duration), s.host].filter(Boolean);
    sub.textContent = parts.join(" • ");

    info.appendChild(name);
    info.appendChild(sub);
    row.appendChild(info);

    if (s.likelyAd) {
      const badge = document.createElement("span");
      badge.className = "ad-badge";
      badge.textContent = "Likely Ad";
      row.appendChild(badge);
    }

    const btn = document.createElement("button");
    btn.className = "mini-cast";
    btn.textContent = "Cast";
    btn.onclick = () => castStream(s);
    row.appendChild(btn);

    otherList.appendChild(row);
  }
}

async function loadPopup() {
  const tabs = await browser.tabs.query({ active: true, currentWindow: true });
  const tab = tabs && tabs[0];
  if (!tab) return;
  activeTabId = tab.id;
  try {
    activeHost = new URL(tab.url || "").hostname.toLowerCase();
  } catch (_) {
    activeHost = "";
  }

  let liveTitle = (tab.title || "").trim();
  let liveArtwork = "";
  try {
    const meta = await Promise.race([
      browser.tabs.sendMessage(activeTabId, { type: "GET_PAGE_META" }),
      new Promise((resolve) => setTimeout(() => resolve(null), 250))
    ]);
    if (meta && meta.title) liveTitle = meta.title;
    if (meta && meta.artworkUrl) liveArtwork = meta.artworkUrl;
    currentPageMeta = (meta && meta.pageMeta && typeof meta.pageMeta === "object") ? meta.pageMeta : null;
  } catch (_) {}

  const data = await browser.runtime.sendMessage({
    type: "GET_TAB_STREAMS",
    tabId: activeTabId,
    host: activeHost,
    tabTitle: liveTitle,
    artworkUrl: liveArtwork
  });
  if (data) {
    renderStreams(data);
    // If audio track hasn't finished decrypting yet, quietly re-check once after 1.5s
    if (data.streams && data.streams[0] && data.streams[0].needsAudioPlayHint && !loadPopup.__rechecked) {
      loadPopup.__rechecked = true;
      setTimeout(loadPopup, 1500);
    }
  }
}

async function triggerRescan() {
  if (activeTabId == null) return;
  try {
    await browser.tabs.sendMessage(activeTabId, { type: "RESCAN" });
  } catch (_) {}
  setTimeout(loadPopup, 300);
}

document.getElementById("tvSelect").addEventListener("change", async (e) => {
  const id = e.target.value;
  const match = id === LOCAL_DEVICE_ID
    ? { id: LOCAL_DEVICE_ID, name: LOCAL_DEVICE_NAME }
    : discoveredDevices.find((d) => d.id === id);
  if (match) {
    selectedDeviceId = match.id;
    selectedDeviceName = match.name;
    updateCastButtonLabel();
    prebuildHeroDeepLink();
    try {
      await browser.storage.local.set({ [DEVICE_STORAGE_KEY]: { id: match.id, name: match.name } });
      await browser.runtime.sendMessage({ type: "TV_SELECTION_CHANGED", tabId: activeTabId });
    } catch (_) {}
  }
});

document.getElementById("tvScanBtn").addEventListener("click", discoverTVs);

document.getElementById("drawerToggle").addEventListener("click", () => {
  const list = document.getElementById("otherList");
  const arrow = document.getElementById("drawerArrow");
  const hidden = list.classList.toggle("hidden");
  arrow.textContent = hidden ? "▸" : "▾";
});

document.getElementById("shieldBtn").addEventListener("click", async () => {
  if (!activeHost) return;
  await browser.runtime.sendMessage({
    type: "TOGGLE_SHIELD",
    host: activeHost,
    tabId: activeTabId
  });
  loadPopup();
});

document.getElementById("emptyRescanBtn").addEventListener("click", triggerRescan);

loadSavedTVState();
loadPopup();
