let activeTabId = null;
let activeHost = "";
let routingMode = "auto";
let currentStreams = [];
let currentSubtitles = [];
let discoveredDevices = [];
let selectedDeviceId = "";
let selectedDeviceName = "";
let lastCastStream = null;
let isCastingBusy = false;
let preparedHeroDeepLink = "";
let preparedHeroKey = "";

const DEVICE_STORAGE_KEY = "safaricast_selected_tv";
const CACHED_DEVICES_KEY = "safaricast_cached_tvs";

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
  if (!btn || isCastingBusy) return;
  const suffix = routingMode === "proxy" ? " (Proxy)" : "";
  btn.textContent = selectedDeviceName ? `Cast to ${selectedDeviceName}${suffix}` : `Cast to TV${suffix}`;
}

function renderInlineRemote(active) {
  const panel = document.getElementById("inlineRemote");
  if (!active || !active.playerState || active.playerState === "IDLE") {
    panel.classList.add("hidden");
    return;
  }
  panel.classList.remove("hidden");
  const isPlaying = active.playerState === "PLAYING";
  document.getElementById("remoteKicker").textContent =
    `CASTING DIRECT • ${active.deviceName || selectedDeviceName || "TV"} (${active.playerState})`;
  document.getElementById("remoteTitle").textContent = active.title || "Web Video";
  document.getElementById("remPlayPause").textContent = isPlaying ? "❚❚" : "▶";
}

function renderDevicePicker(scanning = false) {
  const select = document.getElementById("tvSelect");
  const dot = document.getElementById("tvDot");
  select.innerHTML = "";

  if (!discoveredDevices.length) {
    dot.className = scanning ? "tv-dot scanning" : "tv-dot";
    const opt = document.createElement("option");
    opt.value = "";
    opt.textContent = scanning ? "Searching for TVs…" : "No TVs found — tap ↻ to rescan";
    select.appendChild(opt);
    selectedDeviceId = "";
    selectedDeviceName = "";
    updateCastButtonLabel();
    return;
  }

  dot.className = "tv-dot ready";

  const hasMatch = discoveredDevices.some((d) => d.id === selectedDeviceId);
  if (!hasMatch) {
    selectedDeviceId = discoveredDevices[0].id;
    selectedDeviceName = discoveredDevices[0].name;
  } else {
    const found = discoveredDevices.find((d) => d.id === selectedDeviceId);
    if (found) selectedDeviceName = found.name;
  }

  for (const d of discoveredDevices) {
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
    if (resp && resp.activeCast) {
      renderInlineRemote(resp.activeCast);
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

async function buildDeepLink(stream, forcedRouting) {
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
    routing: forcedRouting || routingMode,
    duration: stream.duration || null,
    resolution: stream.resolution || null,
    deviceId: selectedDeviceId || null,
    deviceName: selectedDeviceName || null,
    inlineManifest: stream.inlineManifest || null,
    inlineAudioManifest: stream.inlineAudioManifest || null,
    audioBaseURL: stream.audioBaseUrl || null,
    audioPlaylistURL: stream.audioPlaylistUrl || null
  };
  const param = await encodePayloadParam(payload);
  return `safaricast://cast?${param}`;
}

async function prebuildHeroDeepLink() {
  const top = currentStreams && currentStreams[0];
  if (!top) {
    preparedHeroDeepLink = "";
    preparedHeroKey = "";
    return;
  }
  const forced = (routingMode === "proxy" || (top.inlineManifest && top.inlineManifest.length > 0)) ? "proxy" : routingMode;
  const key = `${top.url}|${top.title}|${selectedDeviceId}|${forced}|${currentSubtitles.length}|${(top.inlineManifest || "").length}|${(top.inlineAudioManifest || "").length}`;
  if (key === preparedHeroKey && preparedHeroDeepLink) return;
  try {
    preparedHeroDeepLink = await buildDeepLink(top, forced);
    preparedHeroKey = key;
  } catch (_) {
    preparedHeroDeepLink = "";
    preparedHeroKey = "";
  }
}

async function openInCompanionApp(stream, forcedRouting) {
  const isHero = currentStreams.length > 0 && currentStreams[0].url === stream.url;
  const forced = forcedRouting || routingMode;
  const key = `${stream.url}|${stream.title}|${selectedDeviceId}|${forced}|${currentSubtitles.length}|${(stream.inlineManifest || "").length}|${(stream.inlineAudioManifest || "").length}`;

  let deepLink = (isHero && key === preparedHeroKey && preparedHeroDeepLink)
    ? preparedHeroDeepLink
    : "";

  if (!deepLink) {
    showToast("Preparing cast link…", 2000);
    deepLink = await buildDeepLink(stream, forced);
  }

  if (activeTabId != null) {
    try {
      // Fire synchronously to top frame (no delay) and immediately close popup so Safari's "Open in SafariCast?" prompt is focused on top
      const sendPromise = browser.tabs.sendMessage(activeTabId, {
        type: "OPEN_SAFARICAST",
        url: deepLink
      });
      // Give message dispatch a tick before closing the popup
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

async function castStream(stream) {
  lastCastStream = stream;

  // Explicit Proxy mode OR client-side decrypted inline manifest -> go straight to companion app proxy
  if (routingMode === "proxy" || (stream.inlineManifest && stream.inlineManifest.length > 0)) {
    await openInCompanionApp(stream, "proxy");
    return;
  }

  // Hybrid Auto & Direct modes -> try Direct Cast inside the Safari extension first (never leave Safari!)
  // Note: If external subtitles exist, direct Chromecast playback often fails CORS on subtitles unless proxied;
  // still attempt direct cast in Direct mode, or in Auto mode when no cookies/strict proxy signals require app proxy.
  const btn = document.getElementById("heroCastBtn");
  isCastingBusy = true;
  if (btn) {
    btn.disabled = true;
    btn.textContent = `Casting to ${selectedDeviceName || "TV"}…`;
  }
  showToast("Trying Direct Cast inside Safari…", 4000);

  try {
    const resp = await browser.runtime.sendNativeMessage("com.ankur.safaricast", {
      action: "direct_cast",
      deviceId: selectedDeviceId || "",
      deviceName: selectedDeviceName || "",
      url: stream.url,
      contentType: stream.contentType || "",
      title: stream.title || "Web Video",
      subtitles: currentSubtitles.slice(0, 12)
    });

    isCastingBusy = false;
    if (btn) btn.disabled = false;
    updateCastButtonLabel();

    if (resp && resp.ok) {
      renderInlineRemote({
        deviceName: resp.deviceName || selectedDeviceName,
        title: resp.title || stream.title,
        playerState: resp.status || "PLAYING"
      });
      showToast(`Playing directly on ${resp.deviceName || selectedDeviceName || "TV"}!`, 3000);
      return;
    }

    // Direct cast failed! In Auto mode, seamlessly hand off to SafariCast app in Proxy mode!
    if (routingMode === "auto") {
      showToast("Direct blocked by CDN — switching to Proxy app…", 2000);
      await openInCompanionApp(stream, "proxy");
      return;
    }

    // In explicit Direct mode, stay in Safari and report reason
    showToast(`Direct failed (${(resp && resp.reason) || "blocked"}). Switch to Proxy or Auto.`, 4000);
  } catch (err) {
    isCastingBusy = false;
    if (btn) btn.disabled = false;
    updateCastButtonLabel();
    if (routingMode === "auto") {
      await openInCompanionApp(stream, "proxy");
    } else {
      showToast("Direct cast unavailable — try Proxy mode.");
    }
  }
}

async function sendMediaControl(command) {
  try {
    const resp = await browser.runtime.sendNativeMessage("com.ankur.safaricast", {
      action: "media_control",
      command
    });
    if (command === "stop") {
      renderInlineRemote(null);
      showToast("Playback stopped");
    } else if (resp && resp.activeCast) {
      renderInlineRemote(resp.activeCast);
    }
  } catch (_) {}
}

function formatRelativeAge(ts) {
  if (!ts) return "Updating…";
  const mins = Math.max(0, Math.floor((Date.now() - ts) / 60000));
  if (mins < 1) return "Just now";
  if (mins < 60) return `${mins}m ago`;
  const hrs = Math.floor(mins / 60);
  if (hrs < 24) return `${hrs}h ago`;
  return `${Math.floor(hrs / 24)}d ago`;
}

function renderFilterMeta(meta) {
  const el = document.getElementById("filterMetaText");
  if (!el || !meta) return;
  const count = (meta.totalRuleCount || 110).toLocaleString();
  const age = meta.lastUpdatedAt ? `• ${formatRelativeAge(meta.lastUpdatedAt)}` : "• Built-in";
  el.textContent = `uBO Filters • ${count} rules ${age}`;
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

  const overlayBtn = document.getElementById("overlayBtn");
  const overlayText = document.getElementById("overlayText");
  if (overlayBtn && overlayText) {
    const ovOn = data.overlayEnabled !== false;
    overlayBtn.classList.toggle("on", ovOn);
    overlayText.textContent = ovOn ? "Button On" : "Button Off";
  }

  if (data.filterMeta) {
    renderFilterMeta(data.filterMeta);
  }

  currentStreams = data.streams || [];
  currentSubtitles = data.subtitles || [];

  const emptyState = document.getElementById("emptyState");
  const heroSection = document.getElementById("heroSection");
  const otherSection = document.getElementById("otherSection");
  const otherList = document.getElementById("otherList");

  if (!currentStreams.length) {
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
  if (top.inlineManifest) {
    const tag = top.source === "decrypted_m3u8" ? "Decrypted" : "Cached";
    if (top.inlineAudioManifest || top.audioPlaylistUrl) pills.push(`${tag} A+V`);
    else if (top.needsAudioPlayHint) pills.push(`${tag} (Play for Audio)`);
    else pills.push(tag);
  }
  if (top.resolution) pills.push(top.resolution);
  const dur = formatDuration(top.duration);
  if (dur) pills.push(dur);
  if (currentSubtitles.length > 0) pills.push(`CC (${currentSubtitles.length})`);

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
        const payload = {
          url: top.url,
          title: top.title,
          artworkURL: top.artworkUrl || null,
          contentType: top.contentType,
          referer: top.referer,
          userAgent: top.userAgent,
          cookies: top.cookies,
          subtitles: currentSubtitles.slice(0, 12),
          audioTracks: Array.isArray(top.audioTracks) && top.audioTracks.length ? top.audioTracks.slice(0, 6) : null,
          routing: "proxy",
          duration: top.duration || null,
          resolution: top.resolution || null,
          deviceId: selectedDeviceId || null,
          deviceName: selectedDeviceName || null,
          inlineManifest: top.inlineManifest,
          inlineAudioManifest: top.inlineAudioManifest || null,
          audioBaseURL: top.audioBaseUrl || null,
          audioPlaylistURL: top.audioPlaylistUrl || null
        };
        const param = await encodePayloadParam(payload);
        await navigator.clipboard.writeText(`safaricast://cast?${param}`);
        showToast("Copied SafariCast link (with decrypted M3U8)");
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
  const match = discoveredDevices.find((d) => d.id === id);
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

document.querySelectorAll("#routeSeg .seg-btn").forEach((btn) => {
  btn.addEventListener("click", () => {
    document.querySelectorAll("#routeSeg .seg-btn").forEach((b) => b.classList.remove("active"));
    btn.classList.add("active");
    routingMode = btn.dataset.mode;
    updateCastButtonLabel();
    prebuildHeroDeepLink();
  });
});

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

document.getElementById("overlayBtn").addEventListener("click", async () => {
  await browser.runtime.sendMessage({
    type: "TOGGLE_OVERLAY",
    tabId: activeTabId
  });
  loadPopup();
});

document.getElementById("updateFiltersBtn").addEventListener("click", async () => {
  const btn = document.getElementById("updateFiltersBtn");
  if (!btn || btn.disabled) return;
  btn.disabled = true;
  btn.textContent = "Updating…";
  try {
    const resp = await browser.runtime.sendMessage({ type: "UPDATE_FILTER_LISTS" });
    if (resp && resp.ok) {
      renderFilterMeta({ lastUpdatedAt: resp.lastUpdatedAt, totalRuleCount: resp.totalRuleCount });
      showToast(`Updated ${(resp.totalRuleCount || 0).toLocaleString()} uBO filter rules!`);
    } else {
      showToast(`Filter update failed (${(resp && resp.error) || "offline"})`);
    }
  } catch (_) {
    showToast("Filter update failed");
  } finally {
    btn.disabled = false;
    btn.textContent = "Update Filters";
  }
});

document.getElementById("rescanBtn").addEventListener("click", triggerRescan);
document.getElementById("emptyRescanBtn").addEventListener("click", triggerRescan);

document.getElementById("remBack15").addEventListener("click", () => sendMediaControl("back15"));
document.getElementById("remPlayPause").addEventListener("click", () => sendMediaControl("toggle"));
document.getElementById("remFwd15").addEventListener("click", () => sendMediaControl("fwd15"));
document.getElementById("remStop").addEventListener("click", () => sendMediaControl("stop"));
document.getElementById("openAppBtn").addEventListener("click", () => {
  const target = lastCastStream || currentStreams[0];
  if (target) openInCompanionApp(target, routingMode);
});

loadSavedTVState();
loadPopup();
