let activeTabId = null;
let activeHost = "";
let routingMode = "auto";
let currentStreams = [];
let currentSubtitles = [];

function formatDuration(sec) {
  if (!sec || !Number.isFinite(sec) || sec <= 0) return "";
  const total = Math.round(sec);
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = String(total % 60).padStart(2, "0");
  return h > 0 ? `${h}:${String(m).padStart(2, "0")}:${s}` : `${m}:${s}`;
}

function base64URLEncodeUTF8(str) {
  const bytes = new TextEncoder().encode(str);
  let bin = "";
  for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function showToast(msg) {
  const el = document.getElementById("toast");
  el.textContent = msg;
  el.classList.remove("hidden");
  setTimeout(() => el.classList.add("hidden"), 2200);
}

async function castStream(stream) {
  const payload = {
    url: stream.url,
    title: stream.title,
    contentType: stream.contentType,
    referer: stream.referer,
    userAgent: stream.userAgent,
    cookies: stream.cookies,
    subtitles: currentSubtitles.slice(0, 6),
    routing: routingMode,
    duration: stream.duration || null,
    resolution: stream.resolution || null
  };

  const encoded = base64URLEncodeUTF8(JSON.stringify(payload));
  const deepLink = `safaricast://cast?p=${encoded}`;

  try {
    if (activeTabId != null) {
      await browser.tabs.sendMessage(activeTabId, { type: "OPEN_SAFARICAST", url: deepLink });
      showToast("Opening SafariCast…");
      return;
    }
  } catch (_) {}

  // Fallback if content script isn't reachable on the active tab
  try {
    window.open(deepLink, "_blank");
  } catch (_) {
    showToast("Copy URL and paste inside SafariCast.");
  }
}

function renderStreams(data) {
  const shieldBtn = document.getElementById("shieldBtn");
  const shieldText = document.getElementById("shieldText");
  const shieldOn = data.shieldEnabled !== false;
  shieldBtn.classList.toggle("on", shieldOn);
  const blocked = (data.shieldBlocked || 0) + (data.hiddenAdCount || 0);
  shieldText.textContent = shieldOn
    ? (blocked > 0 ? `Shield • ${blocked} blocked` : "Shield On")
    : "Shield Paused";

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

  document.getElementById("heroCastBtn").onclick = () => castStream(top);
  document.getElementById("heroCopyBtn").onclick = async () => {
    try {
      await navigator.clipboard.writeText(top.url);
      showToast("Video URL copied");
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

  const data = await browser.runtime.sendMessage({
    type: "GET_TAB_STREAMS",
    tabId: activeTabId,
    host: activeHost
  });
  if (data) renderStreams(data);
}

async function triggerRescan() {
  if (activeTabId == null) return;
  try {
    await browser.tabs.sendMessage(activeTabId, { type: "RESCAN" });
  } catch (_) {}
  setTimeout(loadPopup, 300);
}

document.querySelectorAll("#routeSeg .seg-btn").forEach((btn) => {
  btn.addEventListener("click", () => {
    document.querySelectorAll("#routeSeg .seg-btn").forEach((b) => b.classList.remove("active"));
    btn.classList.add("active");
    routingMode = btn.dataset.mode;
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

document.getElementById("rescanBtn").addEventListener("click", triggerRescan);
document.getElementById("emptyRescanBtn").addEventListener("click", triggerRescan);

loadPopup();
