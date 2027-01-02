let activeTabId = null;
let activeHost = "";
let currentStreams = [];
let currentSubtitles = [];
let currentEmbeddedSegments = [];
let currentChapterTrackUrl = "";
let currentPageMeta = null;
let discoveredDevices = [];
let lastUsedDeviceId = "";
let isScanningDevices = false;
let lastDiscoveryError = "";
let devicesFromCacheOnly = false;
let discoverSeq = 0;
let hasFreshDiscovery = false;

let chosenDevice = null;
let userPickedDevice = false;
let preparedHeroDeepLink = "";
let preparedHeroKey = "";
let heroBuildSeq = 0;
let castInFlight = false;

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
        setTimeout(() => reject(new Error("compress timeout")), 1500)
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
  return `p=${base64URLEncodeUTF8(fallbackJson)}`;
}

function showToast(msg, durationMs = 2600) {
  const el = document.getElementById("toast");
  if (!el) return;
  el.textContent = msg;
  el.classList.remove("hidden");
  clearTimeout(el.__t);
  el.__t = setTimeout(() => el.classList.add("hidden"), durationMs);
}

function buildMetaPills(stream) {
  const pills = [];
  if (stream.format) pills.push(stream.format);
  if (stream.resolution) pills.push(stream.resolution);
  const dur = formatDuration(stream.duration);
  if (dur) pills.push(dur);
  if (currentSubtitles.length > 0) pills.push(`CC (${currentSubtitles.length})`);
  if (stream.needsAudioPlayHint) pills.push("Play for Audio");
  return pills;
}

function deepLinkCacheKey(stream, device) {
  const devId = device ? device.id : "";
  const subSig = currentSubtitles.slice(0, 12).map((x) => `${x.url}|${x.language || ""}|${x.label || ""}`).join(",");
  const audioSig = Array.isArray(stream.audioTracks)
    ? stream.audioTracks.map((t) => `${t ? t.url : ""}:${t ? t.label : ""}:${(t && t.inlineManifest) ? t.inlineManifest.length : 0}`).join(",")
    : "";
  const qualSig = Array.isArray(stream.qualityTracks)
    ? stream.qualityTracks.map((q) => `${q ? q.url : ""}:${q ? q.label : ""}:${(q && q.inlineManifest) ? q.inlineManifest.length : 0}`).join(",")
    : "";
  return `${stream.url}|${stream.title}|${stream.resolution || ""}|${devId}|${subSig}|${currentEmbeddedSegments.length}|${currentChapterTrackUrl}|${(stream.inlineManifest || "").length}|${(stream.inlineAudioManifest || "").length}|${audioSig}|${qualSig}`;
}

async function buildDeepLink(stream, device) {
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
    qualityTracks: Array.isArray(stream.qualityTracks) && stream.qualityTracks.length > 1 ? stream.qualityTracks.slice(0, 6) : null,
    duration: stream.duration || null,
    resolution: stream.resolution || null,
    deviceId: device ? device.id : null,
    deviceName: device ? device.name : null,
    inlineManifest: stream.inlineManifest || null,
    inlineAudioManifest: stream.inlineAudioManifest || null,
    audioBaseURL: stream.audioBaseUrl || null,
    audioPlaylistURL: stream.audioPlaylistUrl || null,
    pageMeta
  };
  const param = await encodePayloadParam(payload);
  return `safaricast://cast?${param}`;
}

async function prebuildHeroDeepLink() {
  const top = currentStreams && currentStreams[0];
  if (!top || !chosenDevice) {
    heroBuildSeq += 1;
    preparedHeroDeepLink = "";
    preparedHeroKey = "";
    return;
  }
  const key = deepLinkCacheKey(top, chosenDevice);
  if (key === preparedHeroKey && preparedHeroDeepLink) return;
  preparedHeroDeepLink = "";
  preparedHeroKey = "";
  const buildSeq = ++heroBuildSeq;
  try {
    const built = await buildDeepLink(top, chosenDevice);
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

function updateCastButtons() {
  const btn = document.getElementById("heroCastBtn");
  if (btn) {
    if (!chosenDevice) {
      btn.disabled = true;
      btn.classList.remove("local-mode");
      btn.textContent = "Select a Device";
    } else {
      btn.disabled = false;
      const isLocal = chosenDevice.id === LOCAL_DEVICE_ID;
      btn.classList.toggle("local-mode", isLocal);
      if (isLocal) {
        btn.textContent = "Watch with SharePlay";
      } else {
        btn.textContent = `Cast to ${chosenDevice.name}`;
      }
    }
  }

  const otherList = document.getElementById("otherList");
  if (otherList) {
    for (const mini of otherList.querySelectorAll(".mini-cast")) {
      mini.disabled = !chosenDevice;
    }
  }
}

function renderDeviceList() {
  const listEl = document.getElementById("confirmDeviceList");
  const dot = document.getElementById("confirmDot");
  const statusText = document.getElementById("confirmStatusText");
  if (!listEl || !dot || !statusText) return;

  dot.className = isScanningDevices ? "tv-dot scanning" : "tv-dot ready";
  if (isScanningDevices) {
    statusText.textContent = discoveredDevices.length
      ? "Refreshing TVs on Wi-Fi…"
      : "Scanning Wi-Fi for TVs…";
  } else if (lastDiscoveryError) {
    statusText.textContent = discoveredDevices.length
      ? "Local Network unavailable — showing saved TVs"
      : "Open SafariCast once to allow Local Network";
  } else if (discoveredDevices.length > 0 && devicesFromCacheOnly) {
    statusText.textContent = "Showing saved TVs — tap ↻ to rescan";
  } else if (discoveredDevices.length > 0) {
    statusText.textContent = "Confirm destination to open SafariCast";
  } else {
    statusText.textContent = "No TVs found on Wi-Fi yet";
  }

  const targets = [
    ...discoveredDevices.map((d) => ({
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

  // Clear selection if the previously chosen device disappeared after a fresh scan
  if (chosenDevice && !targets.some((t) => t.id === chosenDevice.id)) {
    chosenDevice = null;
    preparedHeroDeepLink = "";
    preparedHeroKey = "";
  }

  // Pre-select last-used device if it is available (never overriding an explicit tap)
  if (!userPickedDevice && !chosenDevice && lastUsedDeviceId) {
    const match = targets.find((t) => t.id === lastUsedDeviceId);
    if (match) {
      chosenDevice = { id: match.id, name: match.name };
    }
  }

  listEl.innerHTML = "";
  for (const target of targets) {
    const isSelected = Boolean(chosenDevice && chosenDevice.id === target.id);
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = `device-option${isSelected ? " selected" : ""}${target.isLocal ? " local-option" : ""}`;
    btn.setAttribute("role", "radio");
    btn.setAttribute("aria-checked", isSelected ? "true" : "false");

    const radio = document.createElement("span");
    radio.className = "device-radio";
    radio.textContent = isSelected ? "✓" : "";

    const meta = document.createElement("span");
    meta.className = "device-meta";

    const nameRow = document.createElement("span");
    nameRow.className = "device-name-row";

    const nameEl = document.createElement("span");
    nameEl.className = "device-name";
    nameEl.textContent = target.name;
    nameRow.appendChild(nameEl);

    if (lastUsedDeviceId && target.id === lastUsedDeviceId) {
      const badge = document.createElement("span");
      badge.className = "last-used-badge";
      badge.textContent = "Last used";
      nameRow.appendChild(badge);
    }

    const subEl = document.createElement("span");
    subEl.className = "device-sub";
    subEl.textContent = target.sub;

    meta.appendChild(nameRow);
    meta.appendChild(subEl);

    btn.appendChild(radio);
    btn.appendChild(meta);
    btn.addEventListener("click", () => {
      userPickedDevice = true;
      chosenDevice = { id: target.id, name: target.name };
      renderDeviceList();
      prebuildHeroDeepLink();
    });
    listEl.appendChild(btn);
  }

  updateCastButtons();
  prebuildHeroDeepLink();
}

async function discoverTVs() {
  const seq = ++discoverSeq;
  isScanningDevices = true;
  lastDiscoveryError = "";
  renderDeviceList();
  try {
    const resp = await browser.runtime.sendMessage({ type: "DISCOVER_DEVICES" });
    if (seq !== discoverSeq) return;
    hasFreshDiscovery = true;
    if (resp && Array.isArray(resp.devices)) {
      discoveredDevices = resp.devices;
    }
    if (resp && resp.lastDevice && resp.lastDevice.id) {
      lastUsedDeviceId = resp.lastDevice.id;
    }
    devicesFromCacheOnly = Boolean(resp && resp.fromCache);
    lastDiscoveryError = (resp && resp.error) ? String(resp.error) : "";
  } catch (_) {
    if (seq !== discoverSeq) return;
  }
  isScanningDevices = false;
  renderDeviceList();
}

async function loadDevicesState() {
  try {
    const cached = await browser.runtime.sendMessage({ type: "GET_CAST_DEVICES" });
    if (!hasFreshDiscovery) {
      if (cached && Array.isArray(cached.devices)) {
        discoveredDevices = cached.devices;
        devicesFromCacheOnly = cached.devices.length > 0;
      }
      if (cached && cached.lastDevice && cached.lastDevice.id) {
        lastUsedDeviceId = cached.lastDevice.id;
      }
      renderDeviceList();
    }
  } catch (_) {}
  if (!isScanningDevices && !hasFreshDiscovery) {
    discoverTVs();
  }
}

async function castStream(stream) {
  if (!stream || !chosenDevice || castInFlight) return;
  castInFlight = true;
  const device = chosenDevice;
  const isHero = currentStreams.length > 0 && currentStreams[0].url === stream.url;
  const key = deepLinkCacheKey(stream, device);

  lastUsedDeviceId = device.id;
  // Save last-used device without blocking the user gesture
  browser.runtime.sendMessage({
    type: "SAVE_LAST_DEVICE",
    device: { id: device.id, name: device.name }
  }).catch(() => {});

  let deepLink = (isHero && key === preparedHeroKey && preparedHeroDeepLink)
    ? preparedHeroDeepLink
    : "";

  try {
    if (!deepLink) {
      showToast("Preparing cast link…", 2000);
      deepLink = await buildDeepLink(stream, device);
    }

    if (activeTabId != null) {
      try {
        const sendPromise = browser.tabs.sendMessage(activeTabId, {
          type: "OPEN_SAFARICAST",
          url: deepLink
        });
        sendPromise.then(() => {
          castInFlight = false;
          window.close();
        }).catch((err) => {
          castInFlight = false;
          showToast(`Send failed (${err && err.message ? err.message : "reload tab"}). Tap Copy instead.`, 4000);
        });
        return;
      } catch (err) {
        castInFlight = false;
        showToast(`Error: ${err && err.message ? err.message : err}`, 4000);
        return;
      }
    }

    castInFlight = false;
    showToast("No active tab — tap Copy and paste inside SafariCast.", 3500);
  } catch (err) {
    castInFlight = false;
    showToast(`Error: ${err && err.message ? err.message : err}`, 4000);
  }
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
  for (const label of buildMetaPills(top)) {
    const span = document.createElement("span");
    span.className = "pill";
    span.textContent = label;
    metaEl.appendChild(span);
  }

  document.getElementById("heroCastBtn").onclick = () => castStream(top);
  document.getElementById("heroCopyBtn").onclick = async () => {
    try {
      if (top.inlineManifest) {
        const link = await buildDeepLink(top, null);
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

  renderDeviceList();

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
    btn.type = "button";
    btn.textContent = "Cast";
    btn.disabled = !chosenDevice;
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

document.getElementById("deviceScanBtn").addEventListener("click", discoverTVs);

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

loadDevicesState();
loadPopup();
