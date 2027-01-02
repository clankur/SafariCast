(() => {
  if (window.__safariCastMainInstalled) return;
  window.__safariCastMainInstalled = true;

  // Frozen native references before page scripts can tamper with them
  const origFetch = window.fetch ? window.fetch.bind(window) : null;
  const origXHROpen = XMLHttpRequest.prototype.open;
  const origXHRSend = XMLHttpRequest.prototype.send;
  const origWindowOpen = window.open ? window.open.bind(window) : null;
  const origVideoSrcDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, "src");
  const origTrackSrcDesc = typeof HTMLTrackElement !== "undefined"
    ? Object.getOwnPropertyDescriptor(HTMLTrackElement.prototype, "src")
    : null;
  const origCreateObjectURL = URL.createObjectURL ? URL.createObjectURL.bind(URL) : null;
  const origTextDecode = typeof TextDecoder !== "undefined" ? TextDecoder.prototype.decode : null;
  const origAtob = window.atob ? window.atob.bind(window) : null;
  const origDecodeURIComponent = window.decodeURIComponent;
  const origObjectAssign = typeof Object.assign === "function" ? Object.assign : null;
  const origJSONParse = typeof JSON !== "undefined" && typeof JSON.parse === "function" ? JSON.parse : null;
  const subtleTarget = (typeof SubtleCrypto !== "undefined" && SubtleCrypto.prototype && typeof SubtleCrypto.prototype.decrypt === "function")
    ? SubtleCrypto.prototype
    : (window.crypto && window.crypto.subtle && typeof window.crypto.subtle.decrypt === "function" ? window.crypto.subtle : null);
  const origSubtleDecrypt = subtleTarget ? subtleTarget.decrypt : null;

  const initialWindowKeys = new Set();
  try {
    for (const k of Object.getOwnPropertyNames(window)) initialWindowKeys.add(k);
  } catch (_) {}

  let lastEncryptedManifestUrl = "";
  let lastMediaRequestUrl = "";
  let activeDecryptSourceUrl = "";
  let activeDecryptSourceAt = 0;
  let activeDecryptVideoUrl = "";
  let activeDecryptVideoAt = 0;
  let activeDecryptAudioUrl = "";
  let activeDecryptAudioAt = 0;
  let activePrefetchAudioUrl = "";
  let activePrefetchAudioAt = 0;
  let hlsLoaderChain = Promise.resolve();
  const seenDecryptedHashes = new Set();
  const masterAudioUrls = new Set();
  const masterVideoUrls = new Set();
  const plaintextManifestUrls = new Set();
  const prefetchedAudioUrls = new Set();
  const prefetchedVideoManifestUrls = new Set();
  const seenNetworkPlaylistUrls = new Set();
  const capturedAudioUrls = new Set();
  const inFlightPrefetchAudioUrls = new Set();
  const qualityVariantGroups = [];
  const activatedQualityGroupIds = new Set();
  const prefetchedQualityUrls = new Set();
  // Feature-length 2.5–4h VOD .m3u8 playlists (1,500–3,500 segments) are commonly 200–500 KB uncompressed,
  // but compress via deflate-raw to ~5–12 KB inside safaricast://?z=...
  const MAX_PLAYLIST_TEXT_BYTES = 600000;
  const MAX_INLINE_VOD_MANIFEST_BYTES = 550000;
  const pendingEncryptedAudioMap = new Map();
  const pendingEncryptedQueue = [];
  const recentEncryptedPayloads = [];
  const webCryptoRecipesByOrigin = new Map();
  let latestWebCryptoRecipe = null;
  const capturedHlsConfigs = [];
  let ourFetchWrapper = null;
  let ourXHROpen = null;
  let ourXHRSend = null;
  let inJsonScan = false;

  // Communication channel between MAIN world and isolated bridge.js
  const EVENT_OUT = "safaricast:candidate:v1";
  const EVENT_CMD = "safaricast:cmd:v1";

  let shieldEnabled = true;
  let lastInteractionAt = 0;
  let shieldBlockCount = 0;
  const seenUrls = new Set();
  const seenSkipSigs = new Set();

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
      seenSkipSigs.clear();
      seenDecryptedHashes.clear();
      masterAudioUrls.clear();
      masterVideoUrls.clear();
      plaintextManifestUrls.clear();
      prefetchedAudioUrls.clear();
      prefetchedVideoManifestUrls.clear();
      seenNetworkPlaylistUrls.clear();
      capturedAudioUrls.clear();
      inFlightPrefetchAudioUrls.clear();
      qualityVariantGroups.length = 0;
      activatedQualityGroupIds.clear();
      prefetchedQualityUrls.clear();
      pendingEncryptedAudioMap.clear();
      pendingEncryptedQueue.length = 0;
      recentEncryptedPayloads.length = 0;
      webCryptoRecipesByOrigin.clear();
      latestWebCryptoRecipe = null;
      capturedHlsConfigs.length = 0;
      lastEncryptedManifestUrl = "";
      lastMediaRequestUrl = "";
      activeDecryptSourceUrl = "";
      activeDecryptSourceAt = 0;
      activeDecryptVideoUrl = "";
      activeDecryptVideoAt = 0;
      activeDecryptAudioUrl = "";
      activeDecryptAudioAt = 0;
      activePrefetchAudioUrl = "";
      activePrefetchAudioAt = 0;
      hlsLoaderChain = Promise.resolve();
      lastPlaybackSig = "";
    }
  });

  // -------------------------------------------------------
  // uBO-style Anti-Popunder, Ad-Script & Clickjack Killer
  // -------------------------------------------------------
  const isTopFrame = (() => {
    try { return window === window.top; } catch (_) { return false; }
  })();
  const isCrossOriginSubframe = (() => {
    if (isTopFrame) return false;
    try {
      return !window.top || !window.top.location || window.top.location.origin !== location.origin;
    } catch (_) {
      return true;
    }
  })();

  function recordShieldBlock(reason, url = "") {
    shieldBlockCount += 1;
    emit({ kind: "shield_block", reason, url, count: shieldBlockCount });
  }

  function classifyNavigationUrl(raw) {
    const u = raw != null ? String(raw).trim() : "";
    if (!u || u === "about:blank" || /^javascript:/i.test(u)) {
      return { raw: u, isBlankOrPseudo: true, isSafeScheme: false, isSameOrigin: false, isBlob: false, isData: false, href: u };
    }
    if (/^data:/i.test(u)) {
      return { raw: u, isBlankOrPseudo: true, isSafeScheme: false, isSameOrigin: false, isBlob: false, isData: true, href: u };
    }
    if (/^blob:/i.test(u)) {
      let blobSameOrigin = false;
      try {
        const inner = new URL(u.slice(5));
        blobSameOrigin = inner.origin === location.origin;
      } catch (_) {}
      return { raw: u, isBlankOrPseudo: false, isSafeScheme: false, isSameOrigin: blobSameOrigin, isBlob: true, isData: false, href: u };
    }
    if (/^safaricast:/i.test(u)) {
      return { raw: u, isBlankOrPseudo: false, isSafeScheme: true, isSameOrigin: true, isBlob: false, isData: false, href: u };
    }
    try {
      const parsed = new URL(u, location.href);
      const isHttp = parsed.protocol === "http:" || parsed.protocol === "https:";
      return {
        raw: u,
        isBlankOrPseudo: false,
        isSafeScheme: !isHttp && /^(mailto|tel|sms):/i.test(parsed.protocol),
        isSameOrigin: isHttp && parsed.origin === location.origin,
        isBlob: false,
        isData: false,
        href: parsed.href
      };
    } catch (_) {
      return { raw: u, isBlankOrPseudo: true, isSafeScheme: false, isSameOrigin: false, isBlob: false, isData: false, href: u };
    }
  }

  function getEffectiveTarget(el) {
    const rawTarget = (el && typeof el.getAttribute === "function" ? el.getAttribute("target") : "") || (el && el.target) || "";
    const trimmed = String(rawTarget).trim().toLowerCase();
    if (trimmed) return trimmed;
    try {
      if (document && typeof document.querySelector === "function") {
        const baseEl = document.querySelector("base[target]");
        if (baseEl && typeof baseEl.getAttribute === "function") {
          return String(baseEl.getAttribute("target") || "").trim().toLowerCase();
        }
      }
    } catch (_) {}
    return "";
  }

  function shouldBlockWindowOpen(url) {
    if (!shieldEnabled) return false;
    const info = classifyNavigationUrl(url);
    if (info.isSafeScheme) return false;
    // Third-party embedded video players have no legitimate reason to pop open new tabs
    if (isCrossOriginSubframe) return true;
    return info.isBlankOrPseudo || !info.isSameOrigin;
  }

  function looksLikeClickjackElement(el, isAnchor = false) {
    if (!el || typeof el.getBoundingClientRect !== "function" || typeof window.getComputedStyle !== "function") {
      return { isZeroSized: false, isTransparentOverlay: false };
    }
    try {
      const vw = window.innerWidth || 1;
      const vh = window.innerHeight || 1;
      const rect = el.getBoundingClientRect();
      const isZeroSized = rect.width <= 2 || rect.height <= 2;
      const st = window.getComputedStyle(el);
      if (!st || st.pointerEvents === "none" || st.display === "none" || st.visibility === "hidden") {
        return { isZeroSized, isTransparentOverlay: false };
      }
      if (st.position !== "fixed" && st.position !== "absolute") {
        return { isZeroSized, isTransparentOverlay: false };
      }
      const z = parseInt(st.zIndex, 10);
      const minZ = isAnchor ? 10 : 999;
      const targetAttr = isAnchor ? getEffectiveTarget(el) : "";
      const hasHighZ = (Number.isFinite(z) && z >= minZ) || (isAnchor && st.position === "fixed" && targetAttr === "_blank");
      if (!hasHighZ) return { isZeroSized, isTransparentOverlay: false };

      const minW = isAnchor ? vw * 0.45 : vw * 0.55;
      const minH = isAnchor ? vh * 0.35 : vh * 0.4;
      const coversLargeArea = rect.width >= minW && rect.height >= minH;
      if (!coversLargeArea) return { isZeroSized, isTransparentOverlay: false };

      const opacity = parseFloat(st.opacity);
      const bg = st.backgroundColor || "";
      const text = typeof el.innerText === "string" ? el.innerText.trim() : "";
      const hasInteractiveChild = typeof el.querySelectorAll === "function" &&
        el.querySelectorAll("video, button, input, svg, img").length > 0;
      const isEmptyLeaf = text.length === 0 && !hasInteractiveChild;
      // Never hide faded-out player control bars or closed modals that contain text/buttons/icons
      const looksInvisible =
        (Number.isFinite(opacity) && opacity <= 0.05 && (isAnchor || isEmptyLeaf)) ||
        ((bg === "rgba(0, 0, 0, 0)" || bg === "transparent" || bg === "") && isEmptyLeaf);

      return { isZeroSized, isTransparentOverlay: looksInvisible };
    } catch (_) {
      return { isZeroSized: false, isTransparentOverlay: false };
    }
  }

  function shouldBlockAnchorNavigation(anchor, isSynthetic) {
    if (!shieldEnabled || !anchor) return false;
    const rawHref = (typeof anchor.getAttribute === "function" ? anchor.getAttribute("href") : "") || anchor.href || "";
    if (!rawHref) return false;
    const info = classifyNavigationUrl(rawHref);
    if (info.isSafeScheme) return false;
    const target = getEffectiveTarget(anchor);
    const isNewTabOrEscape = target === "_blank" || target === "_top" || target === "_parent" || (target !== "" && target !== "_self");
    const hasDownload = typeof anchor.hasAttribute === "function" && anchor.hasAttribute("download");
    // Preserve standard top-level web app downloads (blob:, data:, same-origin, or non-popup download links)
    if (hasDownload && !isCrossOriginSubframe && (info.isSameOrigin || info.isBlob || info.isData || !isNewTabOrEscape)) {
      return false;
    }

    const isDetached = anchor.isConnected === false;
    const { isZeroSized, isTransparentOverlay } = isDetached
      ? { isZeroSized: false, isTransparentOverlay: false }
      : looksLikeClickjackElement(anchor, true);

    if (isCrossOriginSubframe) {
      if (isSynthetic) {
        return isNewTabOrEscape || !info.isSameOrigin || isDetached || info.isBlankOrPseudo;
      }
      if (isTransparentOverlay || isZeroSized) return true;
      return isNewTabOrEscape && (!info.isSameOrigin || info.isBlankOrPseudo);
    }

    if (isSynthetic) {
      return (!info.isSameOrigin || info.isBlankOrPseudo) &&
        (isNewTabOrEscape || isDetached || isZeroSized || isTransparentOverlay);
    }
    return isTransparentOverlay && (isNewTabOrEscape || !info.isSameOrigin);
  }

  function shouldBlockFormSubmit(form) {
    if (!shieldEnabled || !form) return false;
    const target = getEffectiveTarget(form);
    const isNewTabOrEscape = target === "_blank" || target === "_top" || target === "_parent" || (target !== "" && target !== "_self");
    if (!isNewTabOrEscape) return false;
    if (isCrossOriginSubframe) return true;
    const rawAction = (typeof form.getAttribute === "function" ? form.getAttribute("action") : "") || form.action || "";
    const info = classifyNavigationUrl(rawAction);
    if (info.isSafeScheme) return false;
    return !info.isSameOrigin || info.isBlankOrPseudo || form.isConnected === false;
  }

  // Known rotating popunder / streaming-embed ad hosts & unmistakable loader signatures
  const AD_SCRIPT_HOST_RE = /(?:^|\.)(?:llvpn\.com|alwingulla\.com|groleegni\.net|quge5\.com|nap5k\.com|gizokraijaw\.net|3nbf4\.com|5gvci\.com|libtl\.com|al5sm\.com|aclib\.net|monetag\.com|propellerads\.com|propellerclick\.com|adsterra\.com|effectivegatecpm\.com|profitablegatecpm\.com|highperformanceformat\.com|topcreativeformat\.com|highrevenuegate\.com|toprevenuegate\.com|effectiveperformanceformat\.com|revenuecpmgate\.com|profitabledisplaynetwork\.com|clickadu\.com|clickaine\.com|hilltopads\.(?:net|com)|popads\.net|popcash\.net|popmyads\.com|popunder\.net|admaven\.com|ad-maven\.com|adcash\.com|acscdn\.com|exoclick\.com|exosrv\.com|realsrv\.com|pemsrv\.com|magsrv\.com|tsyndicate\.com|juicyads\.com|trafficstars\.com|trafficjunky\.net|adspyglass\.com|onclickalgo\.com|onclickmax\.com|onclickperformance\.com|galaksion\.com|twinrdengine\.com|pubfuture\.com|adskeeper\.com|in-page-push\.com|izooto\.com|pushame\.com|pushwhy\.com|dtscout\.com|clksite\.com|betteradsystem\.com|fubuki-rybbit\.com|umommy\.cyou)$/i;
  const AD_SCRIPT_PATH_RE = /(?:^|\/)(?:pfe\/current\/)?tag\.min\.js(?:[?#]|$)|\/(?:invoke|popunder|popads|popcash)\.js(?:[?#]|$)|\/(?:ntfc|inpage)\.php(?:[?#]|$)|\/[0-9a-f]{2}\/[0-9a-f]{2}\/[0-9a-f]{2}\/[0-9a-f]{20,}\.js(?:[?#]|$)/i;

  function shouldBlockAdScriptUrl(rawSrc, hasAdAttr = false) {
    if (!shieldEnabled || rawSrc == null) return false;
    const str = String(rawSrc).trim();
    if (!str) return false;
    let parsed = null;
    try { parsed = new URL(str, location.href); } catch (_) { return false; }
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return false;
    const isThirdParty = parsed.origin !== location.origin;
    const host = parsed.hostname.toLowerCase();
    const pathAndQuery = `${parsed.pathname}${parsed.search}`;
    if (AD_SCRIPT_HOST_RE.test(host)) return true;
    if (isThirdParty && hasAdAttr) return true;
    if (isThirdParty && AD_SCRIPT_PATH_RE.test(pathAndQuery)) return true;
    return false;
  }

  function hasAdScriptAttrs(node) {
    if (!node || typeof node.hasAttribute !== "function") return false;
    return node.hasAttribute("data-zone") ||
      node.hasAttribute("data-cl-spot") ||
      node.hasAttribute("data-adel") ||
      node.hasAttribute("data-ad-client");
  }

  function shouldBlockAdScriptNode(node) {
    if (!shieldEnabled || !node || typeof node !== "object") return false;
    if (node.__safariCastBlockedScript) return true;
    const tag = typeof node.tagName === "string" ? node.tagName.toUpperCase() : "";
    if (tag !== "SCRIPT") return false;
    const rawSrc = (typeof node.getAttribute === "function" ? node.getAttribute("src") : "") || node.src || "";
    return shouldBlockAdScriptUrl(rawSrc, hasAdScriptAttrs(node));
  }

  function neutralizeBlockedScriptNode(node) {
    if (node && node.__safariCastBlockedScript) return node;
    const rawSrc = (typeof node.getAttribute === "function" ? node.getAttribute("src") : "") || node.src || "";
    try { node.__safariCastBlockedScript = true; } catch (_) {}
    try { if (typeof node.removeAttribute === "function") node.removeAttribute("src"); } catch (_) {}
    recordShieldBlock("ad_script", String(rawSrc || ""));
    return node;
  }

  function hasChildElements(node) {
    if (!node || typeof node !== "object") return false;
    if (typeof node.childElementCount === "number") return node.childElementCount > 0;
    if (node.firstElementChild !== undefined) return node.firstElementChild !== null;
    return Array.isArray(node.children) && node.children.length > 0;
  }

  function scrubAdScriptsInSubtree(node) {
    if (!shieldEnabled || !node || typeof node !== "object") return false;
    if (shouldBlockAdScriptNode(node)) {
      neutralizeBlockedScriptNode(node);
      return true;
    }
    if (hasChildElements(node) && typeof node.querySelectorAll === "function") {
      try {
        const scripts = node.querySelectorAll("script");
        for (let i = 0; i < scripts.length; i++) {
          const s = scripts[i];
          if (shouldBlockAdScriptNode(s)) {
            neutralizeBlockedScriptNode(s);
            if (typeof s.remove === "function") s.remove();
            else if (s.parentNode && typeof s.parentNode.removeChild === "function") s.parentNode.removeChild(s);
          }
        }
      } catch (_) {}
    }
    return false;
  }

  function collectIframesBeforeInsert(node) {
    if (!shieldEnabled || !node || typeof node !== "object") return null;
    try {
      const tag = typeof node.tagName === "string" ? node.tagName.toUpperCase() : "";
      if (tag === "IFRAME") return [node];
      if (hasChildElements(node) && typeof node.querySelectorAll === "function") {
        const list = node.querySelectorAll("iframe");
        if (list && list.length) return Array.from(list);
      }
    } catch (_) {}
    return null;
  }

  function patchCollectedIframes(list) {
    if (!list || !list.length) return;
    for (let i = 0; i < list.length; i++) {
      try {
        const cw = list[i].contentWindow;
        if (cw) patchChildWindow(cw);
      } catch (_) {}
    }
  }

  function findClosestAnchorFromElement(el) {
    if (!el || typeof el !== "object") return null;
    if (typeof el.tagName === "string" && el.tagName.toUpperCase() === "A") return el;
    if (typeof el.closest === "function") return el.closest("a[href]");
    return null;
  }

  if (origWindowOpen) {
    try {
      window.open = function (url, target, features) {
        if (shouldBlockWindowOpen(url)) {
          recordShieldBlock("popunder", url != null ? String(url).trim() : "");
          return null;
        }
        return origWindowOpen(url, target, features);
      };
    } catch (_) {}
  }

  // Block synthetic <a target="_blank">.click(), HTMLElement.prototype.click.call(a), and dispatchEvent(click)
  if (typeof HTMLElement !== "undefined" && HTMLElement.prototype && typeof HTMLElement.prototype.click === "function") {
    try {
      const origHtmlElClick = HTMLElement.prototype.click;
      HTMLElement.prototype.click = function () {
        const anchor = findClosestAnchorFromElement(this);
        if (anchor && shouldBlockAnchorNavigation(anchor, true)) {
          recordShieldBlock("anchor_popunder", anchor.href || "");
          return;
        }
        return origHtmlElClick.apply(this, arguments);
      };
    } catch (_) {}
  }
  if (typeof HTMLAnchorElement !== "undefined" && HTMLAnchorElement.prototype && typeof HTMLAnchorElement.prototype.click === "function") {
    try {
      const origAnchorClick = HTMLAnchorElement.prototype.click;
      if (typeof HTMLElement === "undefined" || !HTMLElement.prototype || origAnchorClick !== HTMLElement.prototype.click) {
        HTMLAnchorElement.prototype.click = function () {
          if (shouldBlockAnchorNavigation(this, true)) {
            recordShieldBlock("anchor_popunder", this.href || "");
            return;
          }
          return origAnchorClick.apply(this, arguments);
        };
      }
    } catch (_) {}
  }

  if (typeof EventTarget !== "undefined" && EventTarget.prototype && typeof EventTarget.prototype.dispatchEvent === "function") {
    try {
      const origDispatchEvent = EventTarget.prototype.dispatchEvent;
      EventTarget.prototype.dispatchEvent = function (ev) {
        if (
          shieldEnabled &&
          ev &&
          (ev.type === "click" || ev.type === "auxclick") &&
          this &&
          typeof this.tagName === "string" &&
          this.tagName.toUpperCase() === "A" &&
          shouldBlockAnchorNavigation(this, true)
        ) {
          recordShieldBlock("anchor_dispatch_popunder", this.href || "");
          return false;
        }
        return origDispatchEvent.apply(this, arguments);
      };
    } catch (_) {}
  }

  // Block <form target="_blank">.submit() / requestSubmit() popunder bypasses
  if (typeof HTMLFormElement !== "undefined" && HTMLFormElement.prototype) {
    if (typeof HTMLFormElement.prototype.submit === "function") {
      try {
        const origFormSubmit = HTMLFormElement.prototype.submit;
        HTMLFormElement.prototype.submit = function () {
          if (shouldBlockFormSubmit(this)) {
            recordShieldBlock("form_popunder", this.action || "");
            return;
          }
          return origFormSubmit.apply(this, arguments);
        };
      } catch (_) {}
    }
    if (typeof HTMLFormElement.prototype.requestSubmit === "function") {
      try {
        const origFormRequestSubmit = HTMLFormElement.prototype.requestSubmit;
        HTMLFormElement.prototype.requestSubmit = function () {
          if (shouldBlockFormSubmit(this)) {
            recordShieldBlock("form_popunder", this.action || "");
            return;
          }
          return origFormRequestSubmit.apply(this, arguments);
        };
      } catch (_) {}
    }
  }

  // Block about:blank / srcdoc iframe.contentWindow.open() and window.frames[i].open() escapes
  function patchChildWindow(cw) {
    if (!cw || cw === window) return;
    try {
      if (cw.__safariCastShieldPatched) return;
      cw.__safariCastShieldPatched = true;
      if (typeof cw.open === "function") {
        const childOrigOpen = cw.open.bind(cw);
        cw.open = function (url, target, features) {
          if (shouldBlockWindowOpen(url)) {
            recordShieldBlock("iframe_popunder", url != null ? String(url).trim() : "");
            return null;
          }
          return childOrigOpen(url, target, features);
        };
      }
      if (cw.HTMLElement && cw.HTMLElement.prototype && typeof cw.HTMLElement.prototype.click === "function") {
        const childOrigHtmlClick = cw.HTMLElement.prototype.click;
        cw.HTMLElement.prototype.click = function () {
          const anchor = findClosestAnchorFromElement(this);
          if (anchor && shouldBlockAnchorNavigation(anchor, true)) {
            recordShieldBlock("iframe_anchor_popunder", anchor.href || "");
            return;
          }
          return childOrigHtmlClick.apply(this, arguments);
        };
      }
      if (cw.HTMLAnchorElement && cw.HTMLAnchorElement.prototype && typeof cw.HTMLAnchorElement.prototype.click === "function") {
        const childOrigClick = cw.HTMLAnchorElement.prototype.click;
        if (!cw.HTMLElement || !cw.HTMLElement.prototype || childOrigClick !== cw.HTMLElement.prototype.click) {
          cw.HTMLAnchorElement.prototype.click = function () {
            if (shouldBlockAnchorNavigation(this, true)) {
              recordShieldBlock("iframe_anchor_popunder", this.href || "");
              return;
            }
            return childOrigClick.apply(this, arguments);
          };
        }
      }
      if (cw.EventTarget && cw.EventTarget.prototype && typeof cw.EventTarget.prototype.dispatchEvent === "function") {
        const childOrigDispatch = cw.EventTarget.prototype.dispatchEvent;
        cw.EventTarget.prototype.dispatchEvent = function (ev) {
          if (
            shieldEnabled &&
            ev &&
            (ev.type === "click" || ev.type === "auxclick") &&
            this &&
            typeof this.tagName === "string" &&
            this.tagName.toUpperCase() === "A" &&
            shouldBlockAnchorNavigation(this, true)
          ) {
            recordShieldBlock("iframe_anchor_popunder", this.href || "");
            return false;
          }
          return childOrigDispatch.apply(this, arguments);
        };
      }
      if (cw.HTMLFormElement && cw.HTMLFormElement.prototype) {
        if (typeof cw.HTMLFormElement.prototype.submit === "function") {
          const childOrigSubmit = cw.HTMLFormElement.prototype.submit;
          cw.HTMLFormElement.prototype.submit = function () {
            if (shouldBlockFormSubmit(this)) {
              recordShieldBlock("iframe_form_popunder", this.action || "");
              return;
            }
            return childOrigSubmit.apply(this, arguments);
          };
        }
        if (typeof cw.HTMLFormElement.prototype.requestSubmit === "function") {
          const childOrigReqSubmit = cw.HTMLFormElement.prototype.requestSubmit;
          cw.HTMLFormElement.prototype.requestSubmit = function () {
            if (shouldBlockFormSubmit(this)) {
              recordShieldBlock("iframe_form_popunder", this.action || "");
              return;
            }
            return childOrigReqSubmit.apply(this, arguments);
          };
        }
      }
    } catch (_) {}
  }

  if (typeof HTMLIFrameElement !== "undefined" && HTMLIFrameElement.prototype) {
    try {
      const cwDesc = Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype, "contentWindow");
      if (cwDesc && cwDesc.get && cwDesc.configurable !== false) {
        Object.defineProperty(HTMLIFrameElement.prototype, "contentWindow", {
          configurable: true,
          enumerable: cwDesc.enumerable,
          get: function () {
            const cw = cwDesc.get.call(this);
            if (cw) patchChildWindow(cw);
            return cw;
          }
        });
      }
      const cdDesc = Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype, "contentDocument");
      if (cdDesc && cdDesc.get && cdDesc.configurable !== false) {
        Object.defineProperty(HTMLIFrameElement.prototype, "contentDocument", {
          configurable: true,
          enumerable: cdDesc.enumerable,
          get: function () {
            const doc = cdDesc.get.call(this);
            try { if (doc && doc.defaultView) patchChildWindow(doc.defaultView); } catch (_) {}
            return doc;
          }
        });
      }
    } catch (_) {}
  }

  // Block dynamic injection of rotating popunder/ad <script> tags before the browser fetches them
  if (typeof HTMLScriptElement !== "undefined" && HTMLScriptElement.prototype) {
    try {
      const scriptSrcDesc = Object.getOwnPropertyDescriptor(HTMLScriptElement.prototype, "src");
      if (scriptSrcDesc && scriptSrcDesc.set && scriptSrcDesc.configurable !== false) {
        Object.defineProperty(HTMLScriptElement.prototype, "src", {
          configurable: true,
          enumerable: scriptSrcDesc.enumerable,
          get: scriptSrcDesc.get,
          set: function (val) {
            const strVal = val != null ? String(val) : "";
            if (strVal && shouldBlockAdScriptUrl(strVal, hasAdScriptAttrs(this))) {
              try { this.__safariCastBlockedScript = true; } catch (_) {}
              recordShieldBlock("ad_script", strVal);
              return;
            }
            return scriptSrcDesc.set.call(this, val);
          }
        });
      }
    } catch (_) {}
  }

  if (typeof Element !== "undefined" && Element.prototype && typeof Element.prototype.setAttribute === "function") {
    try {
      const origSetAttribute = Element.prototype.setAttribute;
      Element.prototype.setAttribute = function (name, value) {
        if (
          shieldEnabled &&
          typeof name === "string" &&
          name.toLowerCase() === "src" &&
          typeof this.tagName === "string" &&
          this.tagName.toUpperCase() === "SCRIPT" &&
          shouldBlockAdScriptUrl(String(value || ""), hasAdScriptAttrs(this))
        ) {
          try { this.__safariCastBlockedScript = true; } catch (_) {}
          recordShieldBlock("ad_script", String(value || ""));
          return;
        }
        return origSetAttribute.apply(this, arguments);
      };
    } catch (_) {}
  }

  if (typeof Node !== "undefined" && Node.prototype) {
    if (typeof Node.prototype.appendChild === "function") {
      try {
        const origAppendChild = Node.prototype.appendChild;
        Node.prototype.appendChild = function (child) {
          if (scrubAdScriptsInSubtree(child)) return child;
          const iframes = collectIframesBeforeInsert(child);
          const res = origAppendChild.apply(this, arguments);
          patchCollectedIframes(iframes);
          return res;
        };
      } catch (_) {}
    }
    if (typeof Node.prototype.insertBefore === "function") {
      try {
        const origInsertBefore = Node.prototype.insertBefore;
        Node.prototype.insertBefore = function (child) {
          if (scrubAdScriptsInSubtree(child)) return child;
          const iframes = collectIframesBeforeInsert(child);
          const res = origInsertBefore.apply(this, arguments);
          patchCollectedIframes(iframes);
          return res;
        };
      } catch (_) {}
    }
    if (typeof Node.prototype.replaceChild === "function") {
      try {
        const origReplaceChild = Node.prototype.replaceChild;
        Node.prototype.replaceChild = function (newChild, oldChild) {
          if (scrubAdScriptsInSubtree(newChild)) return oldChild;
          const iframes = collectIframesBeforeInsert(newChild);
          const res = origReplaceChild.apply(this, arguments);
          patchCollectedIframes(iframes);
          return res;
        };
      } catch (_) {}
    }
  }

  if (typeof Element !== "undefined" && Element.prototype) {
    if (typeof Element.prototype.insertAdjacentElement === "function") {
      try {
        const origInsertAdj = Element.prototype.insertAdjacentElement;
        Element.prototype.insertAdjacentElement = function (position, el) {
          if (scrubAdScriptsInSubtree(el)) return el;
          const iframes = collectIframesBeforeInsert(el);
          const res = origInsertAdj.apply(this, arguments);
          patchCollectedIframes(iframes);
          return res;
        };
      } catch (_) {}
    }
    for (const methodName of ["append", "prepend", "after", "before"]) {
      if (typeof Element.prototype[methodName] !== "function") continue;
      try {
        const origMethod = Element.prototype[methodName];
        Element.prototype[methodName] = function () {
          if (!shieldEnabled) return origMethod.apply(this, arguments);
          const filtered = [];
          const iframes = [];
          for (let i = 0; i < arguments.length; i++) {
            const arg = arguments[i];
            if (scrubAdScriptsInSubtree(arg)) continue;
            const found = collectIframesBeforeInsert(arg);
            if (found) iframes.push(...found);
            filtered.push(arg);
          }
          if (!filtered.length) return;
          const res = origMethod.apply(this, filtered);
          patchCollectedIframes(iframes);
          return res;
        };
      } catch (_) {}
    }
  }

  // Capture-phase click/auxclick/submit guards against clickjack overlay links & external-embed tab hijacks
  function findAnchorFromEvent(ev) {
    if (!ev) return null;
    if (typeof ev.composedPath === "function") {
      try {
        const path = ev.composedPath();
        for (let i = 0; i < path.length; i++) {
          const n = path[i];
          if (n && typeof n.tagName === "string" && n.tagName.toUpperCase() === "A") {
            const rawHref = (typeof n.getAttribute === "function" ? n.getAttribute("href") : "") || n.href || "";
            if (rawHref) return n;
          }
        }
      } catch (_) {}
    }
    let target = ev.target;
    if (target && target.nodeType === 3) target = target.parentElement;
    return findClosestAnchorFromElement(target);
  }

  function guardClickNavigation(ev) {
    if (!shieldEnabled || !ev) return;
    const anchor = findAnchorFromEvent(ev);
    if (!anchor) return;
    if (shouldBlockAnchorNavigation(anchor, ev.isTrusted === false)) {
      ev.preventDefault();
      if (typeof ev.stopImmediatePropagation === "function") ev.stopImmediatePropagation();
      else if (typeof ev.stopPropagation === "function") ev.stopPropagation();
      recordShieldBlock("click_hijack", anchor.href || "");
    }
  }
  window.addEventListener("click", guardClickNavigation, true);
  window.addEventListener("auxclick", guardClickNavigation, true);

  function guardFormSubmit(ev) {
    if (!shieldEnabled || !ev || !ev.target) return;
    const form = (typeof ev.target.tagName === "string" && ev.target.tagName.toUpperCase() === "FORM")
      ? ev.target
      : (typeof ev.target.closest === "function" ? ev.target.closest("form") : null);
    if (!form) return;
    if (shouldBlockFormSubmit(form)) {
      ev.preventDefault();
      if (typeof ev.stopImmediatePropagation === "function") ev.stopImmediatePropagation();
      else if (typeof ev.stopPropagation === "function") ev.stopPropagation();
      recordShieldBlock("form_popunder", form.action || "");
    }
  }
  window.addEventListener("submit", guardFormSubmit, true);

  let lastPointerSweepAt = 0;
  function sweepOverlayBeforeTap() {
    if (!shieldEnabled || !isCrossOriginSubframe) return;
    const now = Date.now();
    if (now - lastPointerSweepAt < 500) return;
    lastPointerSweepAt = now;
    removeClickjackOverlays();
  }
  window.addEventListener("pointerdown", sweepOverlayBeforeTap, true);
  window.addEventListener("touchstart", sweepOverlayBeforeTap, true);

  function hasPlayerSizedIframe(iframes) {
    for (let i = 0; i < iframes.length && i < 30; i++) {
      try {
        const r = iframes[i].getBoundingClientRect();
        if (r && r.width >= 240 && r.height >= 140) return true;
      } catch (_) {}
    }
    return false;
  }

  function removeClickjackOverlays() {
    if (!shieldEnabled || !document.body) return;
    const videos = document.querySelectorAll("video");
    const iframes = document.querySelectorAll("iframe");
    if (!videos.length && !isCrossOriginSubframe && !hasPlayerSizedIframe(iframes)) return;

    const candidates = document.querySelectorAll("a, div, ins");
    for (let i = 0; i < candidates.length && i < 250; i++) {
      const el = candidates[i];
      if (!el || el.id === "safaricast-video-overlay-host" || el.tagName === "VIDEO") continue;
      let containsMedia = false;
      for (let j = 0; j < videos.length && !containsMedia; j++) {
        if (typeof el.contains === "function" && el.contains(videos[j])) containsMedia = true;
      }
      for (let j = 0; j < iframes.length && !containsMedia; j++) {
        if (typeof el.contains === "function" && el.contains(iframes[j])) containsMedia = true;
      }
      if (containsMedia) continue;

      const isAnchor = el.tagName === "A";
      const { isTransparentOverlay } = looksLikeClickjackElement(el, isAnchor);
      if (isTransparentOverlay) {
        el.style.setProperty("pointer-events", "none", "important");
        el.style.setProperty("display", "none", "important");
        recordShieldBlock("clickjack_overlay");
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

  const EPHEMERAL_PARAMS = new Set(["token", "sig", "signature", "expires", "exp", "auth", "key", "hdnts", "t", "e", "h", "hash", "nonce"]);

  function canonicalMediaUrl(u) {
    if (!u || typeof u !== "string") return "";
    const noFrag = u.split("#")[0];
    try {
      const parsed = new URL(noFrag);
      const kept = [];
      for (const [k, v] of parsed.searchParams.entries()) {
        if (!EPHEMERAL_PARAMS.has(k.toLowerCase())) {
          kept.push([k, v]);
        }
      }
      kept.sort((a, b) => a[0].localeCompare(b[0]) || a[1].localeCompare(b[1]));
      parsed.search = "";
      for (const [k, v] of kept) parsed.searchParams.append(k, v);
      return parsed.href;
    } catch (_) {
      return noFrag;
    }
  }

  function urlNoQuery(u) {
    if (!u || typeof u !== "string") return "";
    return u.split("#")[0].split("?")[0];
  }

  function urlFilename(u) {
    try {
      return (new URL(u).pathname.split("/").pop() || "").toLowerCase();
    } catch (_) {
      return (String(u || "").split(/[?#]/)[0].split("/").pop() || "").toLowerCase();
    }
  }

  function matchesUrlSet(set, url) {
    if (!url || !set.size) return false;
    if (set.has(url)) return true;
    const canon = canonicalMediaUrl(url);
    if (!canon) return false;
    for (const entry of set) {
      if (canonicalMediaUrl(entry) === canon) return true;
    }
    return false;
  }

  function parseM3U8(text, baseUrl, fromDecrypted = false) {
    if (!text || typeof text !== "string" || !text.includes("#EXTM3U")) return null;
    const isMaster = text.includes("#EXT-X-STREAM-INF");
    const isMedia = text.includes("#EXTINF");
    let maxWidth = 0;
    let maxHeight = 0;
    let bestChildScore = -1;
    let bestChildWidth = 0;
    let bestChildHeight = 0;
    let bestChildBandwidth = -1;
    let bestChildUrl = "";
    let duration = 0;
    const childUrls = [];
    const masterVariants = [];
    let isAudioOnly = false;
    let mapUri = "";
    let audioTrackIdx = 0;

    const lines = text.split(/\r?\n/);

    // If baseUrl fell back to location.href (e.g. decrypted master via Blob/TextDecoder),
    // infer the real CDN base URL from the first absolute http(s) URI inside the master playlist!
    let effectiveBaseUrl = baseUrl;
    if (isMaster && (!effectiveBaseUrl || effectiveBaseUrl === location.href)) {
      for (let i = 0; i < lines.length; i++) {
        const l = lines[i].trim();
        if (!l) continue;
        if (/^https?:\/\//i.test(l)) {
          effectiveBaseUrl = l;
          break;
        }
        const m = l.match(/URI="(https?:\/\/[^"]+)"/i);
        if (m) {
          effectiveBaseUrl = m[1];
          break;
        }
      }
    }

    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].trim();
      if (!line) continue;

      if (line.startsWith("#EXT-X-MAP:")) {
        const m = line.match(/URI="([^"]+)"/i);
        if (m) mapUri = m[1];
      } else if (line.startsWith("#EXT-X-STREAM-INF:")) {
        const resMatch = line.match(/RESOLUTION=(\d+)x(\d+)/i);
        const bwMatch = line.match(/BANDWIDTH=(\d+)/i);
        const w = resMatch ? parseInt(resMatch[1], 10) : 0;
        const h = resMatch ? parseInt(resMatch[2], 10) : 0;
        const bw = bwMatch ? parseInt(bwMatch[1], 10) : 0;
        if (w > maxWidth) maxWidth = w;
        if (h > maxHeight) maxHeight = h;
        // Compare effective 16:9 tier using short/long sides so cinemascope 3840x1608 beats 1920x1080
        // without over-scoring portrait videos like 1080x1920 over landscape 2560x1440
        const tierScore = (w > 0 && h > 0)
          ? Math.max(Math.min(w, h), Math.round((Math.max(w, h) * 9) / 16))
          : Math.max(h, Math.round((w * 9) / 16));
        // Next non-comment line is the child variant URL
        for (let j = i + 1; j < lines.length; j++) {
          const next = lines[j].trim();
          if (next && !next.startsWith("#")) {
            const abs = (() => {
              try { return new URL(next, effectiveBaseUrl).href; } catch (_) { return null; }
            })();
            if (abs) {
              childUrls.push(abs);
              const qTier = normalizeQualityTier(w, h, abs);
              const qLabel = formatQualityTierLabel(qTier);
              if (qTier > 0 || bw > 0) {
                masterVariants.push({
                  url: abs,
                  label: qLabel || (bw > 0 ? `${Math.round(bw / 1000)}k` : "Stream"),
                  width: w,
                  height: h,
                  bandwidth: bw,
                  tier: qTier
                });
              }
              if (tierScore > bestChildScore || (tierScore === bestChildScore && bw > bestChildBandwidth)) {
                bestChildScore = tierScore;
                bestChildWidth = w;
                bestChildHeight = h;
                bestChildBandwidth = bw;
                bestChildUrl = abs;
              }
            }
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
        const groupMatch = line.match(/GROUP-ID="([^"]+)"/i);
        const isDefault = /DEFAULT=YES/i.test(line);
        if (uriMatch) {
          try {
            const audUrl = new URL(uriMatch[1], effectiveBaseUrl).href;
            if (!/^https?:\/\//i.test(audUrl)) continue;
            masterAudioUrls.add(audUrl);
            emit({
              kind: "audio_track_ref",
              url: audUrl,
              label: nameMatch ? nameMatch[1] : inferSubtitleLabel(audUrl),
              language: langMatch ? langMatch[1] : "",
              isDefault,
              masterUrl: effectiveBaseUrl,
              groupId: groupMatch ? groupMatch[1] : ""
            });
            // Pre-cache alternate audio playlists from Safari's browser IP:
            // always prefetch on decrypted masters (since background.js guards encrypted hosts),
            // and for tokenized/path-tokenized CDN URLs so Sub/Dub switching never fails!
            const trackIndex = audioTrackIdx++;
            if (origFetch && (fromDecrypted || hasEphemeralTokenURL(audUrl) || hasEphemeralTokenURL(effectiveBaseUrl) || hasPathTokenURL(audUrl) || hasPathTokenURL(effectiveBaseUrl))) {
              prefetchTokenizedAudioTrack(audUrl, {
                groupId: groupMatch ? groupMatch[1] : "",
                isDefault,
                trackIndex,
                fromDecrypted
              });
            }
          } catch (_) {}
        }
      } else if (line.startsWith("#EXT-X-MEDIA:") && /TYPE=SUBTITLES/i.test(line)) {
        const uriMatch = line.match(/URI="([^"]+)"/i);
        const nameMatch = line.match(/NAME="([^"]+)"/i);
        const langMatch = line.match(/LANGUAGE="([^"]+)"/i);
        if (uriMatch && !/\.m3u8(\?|$)/i.test(uriMatch[1])) {
          try {
            const subUrl = new URL(uriMatch[1], effectiveBaseUrl).href;
            reportSubtitle(subUrl, nameMatch ? nameMatch[1] : "", langMatch ? langMatch[1] : "", "hls_media");
          } catch (_) {}
        }
      }
    }

    if (!isMaster && isMedia) {
      // Check exact master audio ref first, then filename-scoped tokens (avoiding CDN path versions like /_v8/ or hostnames like video.cdn)
      const firstSeg = lines.find((l) => l.trim() && !l.trim().startsWith("#")) || "";
      const baseFile = urlFilename(baseUrl);
      const segFile = `${urlFilename(mapUri)} ${urlFilename(firstSeg)}`.trim();
      const fileSample = `${baseFile} ${segFile}`.toLowerCase();
      const segHasVideoToken = /[-_]v[1-9](?:[-_.]|$)/.test(segFile);
      if (
        masterAudioUrls.has(baseUrl) ||
        (matchesUrlSet(masterAudioUrls, baseUrl) && !segHasVideoToken) ||
        /[-_]v0(?:[-_.]|$)/.test(fileSample) ||
        (/[-_]a\d+(?:[-_.]|$)/.test(fileSample) && !/[-_]v[1-9](?:[-_.]|$)/.test(fileSample)) ||
        (/\b(audio|aac|m4a|opus|mp4a)\b/.test(fileSample) && !/\b(video|avc|h264|hevc|1080|720|480)\b/.test(fileSample))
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
      maxWidth,
      maxHeight,
      bestChildUrl,
      bestChildWidth,
      bestChildHeight,
      masterVariants,
      duration: duration > 0 ? Math.round(duration) : 0,
      childUrls
    };
  }

  function emitDecryptedAudio(audUrl, text, opts = {}) {
    if (!audUrl || !text || typeof text !== "string" || text.length < 20 || text.length > MAX_PLAYLIST_TEXT_BYTES) return false;
    if (text.indexOf("#EXTM3U") === -1 || text.indexOf("#EXTINF:") === -1) return false;
    const canon = canonicalMediaUrl(audUrl);
    if (canon) {
      capturedAudioUrls.add(canon);
      pendingEncryptedAudioMap.delete(canon);
      if (opts.plaintextDirect) plaintextManifestUrls.add(canon);
    }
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
      url: opts.urlOverride || audUrl,
      baseUrl: audUrl.split("#")[0],
      audioManifest: text,
      duration: dur > 0 ? Math.round(dur) : 0,
      prefetched: !!opts.prefetched,
      decrypted: !!opts.decrypted,
      observedAt: Date.now()
    });
    return true;
  }

  function toUint8(val) {
    if (!val) return null;
    try {
      if (ArrayBuffer.isView(val)) {
        return new Uint8Array(val.buffer, val.byteOffset, val.byteLength).slice();
      }
      if (val instanceof ArrayBuffer || Object.prototype.toString.call(val) === "[object ArrayBuffer]") {
        return new Uint8Array(val).slice();
      }
    } catch (_) {}
    return null;
  }

  function decodeUtf8Bytes(bytes) {
    if (!bytes || !bytes.length) return "";
    if (origTextDecode) {
      try {
        return origTextDecode.call(new TextDecoder("utf-8"), bytes);
      } catch (_) {}
    }
    return "";
  }

  function findSubarray(haystack, needle) {
    if (!haystack || !needle || !needle.length || needle.length > haystack.length) return -1;
    const matchesAt = (offset) => {
      if (offset < 0 || offset + needle.length > haystack.length) return false;
      const len = needle.length;
      if (haystack[offset] !== needle[0] || haystack[offset + len - 1] !== needle[len - 1]) return false;
      for (let i = 1; i < len - 1; i++) {
        if (haystack[offset + i] !== needle[i]) return false;
      }
      return true;
    };
    const commonOffsets = [0, 4, 8, 12, 16, 20, 24, 32, haystack.length - needle.length];
    for (const off of commonOffsets) {
      if (matchesAt(off)) return off;
    }
    const maxScan = Math.min(haystack.length - needle.length, 4096);
    for (let i = 0; i <= maxScan; i++) {
      if (matchesAt(i)) return i;
    }
    return -1;
  }

  function decodeBase64ToBytes(raw) {
    if (!raw || typeof raw !== "string" || !origAtob) return null;
    const cleaned = raw.trim().replace(/-/g, "+").replace(/_/g, "/").replace(/\s+/g, "");
    if (cleaned.length < 12 || cleaned.length > 400000 || !/^[A-Za-z0-9+/]+=*$/.test(cleaned)) return null;
    try {
      const padLen = cleaned.length % 4;
      const padded = padLen ? cleaned + "=".repeat(4 - padLen) : cleaned;
      const bin = origAtob(padded);
      const out = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
      return out;
    } catch (_) {
      return null;
    }
  }

  function decodeHexToBytes(raw) {
    if (!raw || typeof raw !== "string") return null;
    const cleaned = raw.trim();
    if (cleaned.length < 16 || cleaned.length > 600000 || cleaned.length % 2 !== 0 || !/^[0-9a-f]+$/i.test(cleaned)) return null;
    const out = new Uint8Array(cleaned.length / 2);
    for (let i = 0; i < out.length; i++) {
      out[i] = parseInt(cleaned.slice(i * 2, i * 2 + 2), 16);
    }
    return out;
  }

  function recordEncryptedPayload(url, bytes, text) {
    if (!url || !bytes || !bytes.length || bytes.length > 300000) return;
    let origin = "";
    try { origin = new URL(url).origin; } catch (_) {}
    recentEncryptedPayloads.push({
      url: url.split("#")[0],
      origin,
      bytes,
      text: typeof text === "string" ? text : "",
      at: Date.now()
    });
    if (recentEncryptedPayloads.length > 8) recentEncryptedPayloads.shift();
  }

  function cloneAlgorithmTemplate(alg) {
    if (typeof alg === "string") return { name: alg };
    if (!alg || typeof alg !== "object") return null;
    const copy = { name: alg.name };
    if (typeof alg.tagLength === "number") copy.tagLength = alg.tagLength;
    if (typeof alg.length === "number") copy.length = alg.length;
    const aad = toUint8(alg.additionalData);
    if (aad) copy.additionalData = aad;
    return copy;
  }

  function learnWebCryptoRecipe(algorithm, key, dataBytes) {
    if (!algorithm || !key || !dataBytes || dataBytes.length < 16) return;
    const algTemplate = cloneAlgorithmTemplate(algorithm);
    if (!algTemplate || !algTemplate.name) return;
    const ivField = algorithm && algorithm.iv ? "iv" : (algorithm && algorithm.counter ? "counter" : "");
    const ivBytes = ivField ? toUint8(algorithm[ivField]) : null;
    const now = Date.now();

    const matchBuffer = (buf, encoding, extra = {}) => {
      if (!buf || buf.length < dataBytes.length) return null;
      const cipherOffset = findSubarray(buf, dataBytes);
      if (cipherOffset === -1) return null;
      const cipherTailTrim = buf.length - cipherOffset - dataBytes.length;
      let ivMode = "none";
      let ivOffset = -1;
      let ivLen = 0;
      let fixedIv = null;
      if (ivBytes) {
        const foundIv = findSubarray(buf, ivBytes);
        if (foundIv !== -1) {
          ivMode = "slice";
          ivOffset = foundIv;
          ivLen = ivBytes.length;
        } else {
          ivMode = "fixed";
          fixedIv = ivBytes.slice();
        }
      }
      return {
        algTemplate,
        key,
        encoding,
        ivField,
        ivMode,
        ivOffset,
        ivLen,
        fixedIv,
        cipherOffset,
        cipherTailTrim,
        ...extra
      };
    };

    for (let i = recentEncryptedPayloads.length - 1; i >= 0; i--) {
      const entry = recentEncryptedPayloads[i];
      if (now - entry.at > 20000) continue;

      let recipe = matchBuffer(entry.bytes, "raw");
      if (!recipe && entry.text) {
        const trimmed = entry.text.trim();
        if (trimmed.startsWith("{") && origJSONParse) {
          try {
            const obj = origJSONParse(trimmed);
            if (obj && typeof obj === "object" && !Array.isArray(obj)) {
              for (const k of Object.keys(obj)) {
                const v = obj[k];
                if (typeof v !== "string" || v.length < 16) continue;
                for (const [fmt, decoder] of [["base64", decodeBase64ToBytes], ["hex", decodeHexToBytes]]) {
                  const dec = decoder(v);
                  if (!dec) continue;
                  const candidate = matchBuffer(dec, "json", { jsonCipherKey: k, jsonCipherFmt: fmt });
                  if (candidate) {
                    if (ivBytes && candidate.ivMode === "fixed") {
                      for (const ik of Object.keys(obj)) {
                        if (ik === k || typeof obj[ik] !== "string") continue;
                        const ivB64 = decodeBase64ToBytes(obj[ik]);
                        if (ivB64 && ivB64.length === ivBytes.length && findSubarray(ivB64, ivBytes) === 0) {
                          candidate.ivMode = "json_field";
                          candidate.jsonIvKey = ik;
                          candidate.jsonIvFmt = "base64";
                          break;
                        }
                        const ivHex = decodeHexToBytes(obj[ik]);
                        if (ivHex && ivHex.length === ivBytes.length && findSubarray(ivHex, ivBytes) === 0) {
                          candidate.ivMode = "json_field";
                          candidate.jsonIvKey = ik;
                          candidate.jsonIvFmt = "hex";
                          break;
                        }
                      }
                    }
                    recipe = candidate;
                    break;
                  }
                }
                if (recipe) break;
              }
            }
          } catch (_) {}
        } else {
          const b64 = decodeBase64ToBytes(trimmed);
          if (b64) recipe = matchBuffer(b64, "base64");
        }
      }

      if (recipe) {
        recipe.origin = entry.origin || "*";
        webCryptoRecipesByOrigin.set(recipe.origin, recipe);
        latestWebCryptoRecipe = recipe;
        retryPendingEncryptedAudioWithWebCrypto();
        return;
      }
    }
  }

  function tryDecryptBytesWithWebCrypto(audUrl, rawBytes, rawText) {
    if (!origSubtleDecrypt || !window.crypto || !window.crypto.subtle || !rawBytes || !rawBytes.length) {
      return Promise.resolve(false);
    }
    let origin = "";
    try { origin = new URL(audUrl).origin; } catch (_) {}
    const recipe = webCryptoRecipesByOrigin.get(origin) || latestWebCryptoRecipe;
    if (!recipe || !recipe.key) return Promise.resolve(false);

    try {
      let buf = null;
      let parsedJson = null;
      if (recipe.encoding === "raw") {
        buf = rawBytes;
      } else if (recipe.encoding === "base64") {
        buf = decodeBase64ToBytes(rawText || decodeUtf8Bytes(rawBytes));
      } else if (recipe.encoding === "json" && origJSONParse) {
        parsedJson = origJSONParse((rawText || decodeUtf8Bytes(rawBytes)).trim());
        const field = parsedJson && parsedJson[recipe.jsonCipherKey];
        buf = recipe.jsonCipherFmt === "hex" ? decodeHexToBytes(field) : decodeBase64ToBytes(field);
      }
      if (!buf || buf.length <= recipe.cipherOffset + recipe.cipherTailTrim) return Promise.resolve(false);

      const cipherSlice = buf.slice(recipe.cipherOffset, buf.length - recipe.cipherTailTrim);
      const alg = { ...recipe.algTemplate };
      if (recipe.ivField) {
        if (recipe.ivMode === "slice") {
          if (recipe.ivOffset + recipe.ivLen > buf.length) return Promise.resolve(false);
          alg[recipe.ivField] = buf.slice(recipe.ivOffset, recipe.ivOffset + recipe.ivLen);
        } else if (recipe.ivMode === "fixed" && recipe.fixedIv) {
          alg[recipe.ivField] = recipe.fixedIv.slice();
        } else if (recipe.ivMode === "json_field" && parsedJson && recipe.jsonIvKey) {
          const ivRaw = parsedJson[recipe.jsonIvKey];
          const ivDecoded = recipe.jsonIvFmt === "hex" ? decodeHexToBytes(ivRaw) : decodeBase64ToBytes(ivRaw);
          if (!ivDecoded) return Promise.resolve(false);
          alg[recipe.ivField] = ivDecoded;
        }
      }

      return origSubtleDecrypt.call(window.crypto.subtle, alg, recipe.key, cipherSlice).then((plainBuf) => {
        const plainBytes = toUint8(plainBuf);
        const text = decodeUtf8Bytes(plainBytes);
        if (text && text.trimStart().startsWith("#EXTM3U") && text.includes("#EXTINF:")) {
          return emitDecryptedAudio(audUrl, text, { prefetched: true, decrypted: true });
        }
        return false;
      }).catch(() => false);
    } catch (_) {
      return Promise.resolve(false);
    }
  }

  function retryPendingEncryptedAudioWithWebCrypto() {
    for (const [canon, entry] of pendingEncryptedAudioMap.entries()) {
      if (capturedAudioUrls.has(canon) || !entry.rawBytes) continue;
      tryDecryptBytesWithWebCrypto(entry.url, entry.rawBytes, entry.rawText);
    }
  }

  function isHlsConfigObj(obj) {
    if (!obj || typeof obj !== "object") return false;
    try {
      const hasPLoader = typeof obj.pLoader === "function";
      const hasLoader = typeof obj.loader === "function";
      if (!hasPLoader && !hasLoader) return false;
      return (
        hasPLoader ||
        "enableWorker" in obj ||
        "maxBufferLength" in obj ||
        "xhrSetup" in obj ||
        "fetchSetup" in obj ||
        "playlistLoadPolicy" in obj ||
        "fragLoadPolicy" in obj ||
        "manifestLoadingTimeOut" in obj ||
        "lowLatencyMode" in obj ||
        "startLevel" in obj
      );
    } catch (_) {
      return false;
    }
  }

  function rememberHlsConfig(cfg) {
    if (!isHlsConfigObj(cfg)) return;
    const idx = capturedHlsConfigs.indexOf(cfg);
    if (idx !== -1) capturedHlsConfigs.splice(idx, 1);
    capturedHlsConfigs.push(cfg);
    if (capturedHlsConfigs.length > 8) capturedHlsConfigs.shift();
  }

  function discoverHlsConfigs() {
    const visited = typeof WeakSet !== "undefined" ? new WeakSet() : null;
    let budget = 160;
    const WRAPPER_KEYS = ["hls", "_hls", "hlsjs", "hlsPlayer", "player", "_player", "tech_", "provider", "current", "instance", "engine", "controller", "media"];

    const inspect = (obj, depth) => {
      if (!obj || typeof obj !== "object" || depth > 4 || budget <= 0) return;
      if (visited) {
        if (visited.has(obj)) return;
        visited.add(obj);
      }
      budget -= 1;
      try {
        if (isHlsConfigObj(obj)) {
          rememberHlsConfig(obj);
          return;
        }
        if (obj.config && isHlsConfigObj(obj.config)) {
          rememberHlsConfig(obj.config);
        }
        for (const k of WRAPPER_KEYS) {
          let child = null;
          try { child = obj[k]; } catch (_) {}
          if (child && typeof child === "object") inspect(child, depth + 1);
        }
      } catch (_) {}
    };

    try {
      if (window.Hls && window.Hls.DefaultConfig) rememberHlsConfig(window.Hls.DefaultConfig);
    } catch (_) {}

    // Inspect page-added global properties on window
    try {
      const keys = Object.getOwnPropertyNames(window);
      for (let i = 0; i < keys.length && budget > 0; i++) {
        const k = keys[i];
        if (initialWindowKeys.has(k) || k.startsWith("__safariCast")) continue;
        let val = null;
        try { val = window[k]; } catch (_) {}
        if (val && typeof val === "object") inspect(val, 0);
      }
    } catch (_) {}

    // Inspect common player registries (jwplayer / videojs)
    try {
      if (typeof window.jwplayer === "function") {
        const jw = window.jwplayer();
        if (jw && typeof jw === "object") {
          inspect(jw, 0);
          if (typeof jw.getProvider === "function") inspect(jw.getProvider(), 1);
        }
      }
    } catch (_) {}
    try {
      if (typeof window.videojs === "function" && typeof window.videojs.getAllPlayers === "function") {
        const players = window.videojs.getAllPlayers() || [];
        for (const p of players) inspect(p, 0);
      }
    } catch (_) {}

    // Inspect <video> elements, their ancestors, and React/Vue component state
    try {
      const videos = document.querySelectorAll ? document.querySelectorAll("video") : [];
      for (let i = 0; i < videos.length && i < 6 && budget > 0; i++) {
        let el = videos[i];
        for (let up = 0; el && up < 5 && budget > 0; up++) {
          inspect(el, 0);
          let ownKeys = [];
          try { ownKeys = Object.getOwnPropertyNames(el); } catch (_) {}
          for (const k of ownKeys) {
            if (budget <= 0) break;
            if (k.startsWith("__reactFiber$") || k.startsWith("__reactInternalInstance$")) {
              let fiber = null;
              try { fiber = el[k]; } catch (_) {}
              for (let fDepth = 0; fiber && fDepth < 16 && budget > 0; fDepth++) {
                if (fiber.memoizedProps) inspect(fiber.memoizedProps, 2);
                let hook = fiber.memoizedState;
                for (let hCount = 0; hook && hCount < 25 && budget > 0; hCount++) {
                  if (hook.memoizedState && typeof hook.memoizedState === "object") {
                    inspect(hook.memoizedState, 2);
                  }
                  hook = hook.next;
                }
                fiber = fiber.return;
              }
            } else if (k.startsWith("__reactProps$") || k === "__vue__" || k === "__vueParentComponent") {
              let ref = null;
              try { ref = el[k]; } catch (_) {}
              if (ref && typeof ref === "object") {
                inspect(ref, 1);
                if (ref.setupState) inspect(ref.setupState, 1);
                if (ref.ctx) inspect(ref.ctx, 1);
              }
            }
          }
          el = el.parentElement;
        }
      }
    } catch (_) {}

    return capturedHlsConfigs;
  }

  function tryDecryptWithHlsLoader(audUrl, meta = {}) {
    const configs = discoverHlsConfigs();
    if (!configs.length) return Promise.resolve(false);

    const candidates = [];
    const seenCtors = new Set();
    // Prioritize custom pLoader constructors (newest first), then custom loader constructors
    for (let i = configs.length - 1; i >= 0; i--) {
      const cfg = configs[i];
      if (typeof cfg.pLoader === "function" && !seenCtors.has(cfg.pLoader)) {
        seenCtors.add(cfg.pLoader);
        candidates.push({ cfg, LoaderCtor: cfg.pLoader });
      }
    }
    for (let i = configs.length - 1; i >= 0; i--) {
      const cfg = configs[i];
      if (typeof cfg.loader === "function" && !seenCtors.has(cfg.loader)) {
        seenCtors.add(cfg.loader);
        candidates.push({ cfg, LoaderCtor: cfg.loader });
      }
    }
    if (!candidates.length) return Promise.resolve(false);

    const canon = canonicalMediaUrl(audUrl);
    const runCandidate = (idx) => {
      if (idx >= candidates.length || (canon && capturedAudioUrls.has(canon))) {
        return Promise.resolve(canon ? capturedAudioUrls.has(canon) : false);
      }
      const { cfg, LoaderCtor } = candidates[idx];
      return new Promise((outerResolve) => {
        const startLoad = (doneQueue) => {
          let settled = false;
          let loader = null;
          let timer = 0;
          const finish = (ok) => {
            if (settled) return;
            settled = true;
            if (timer) clearTimeout(timer);
            if (canon) inFlightPrefetchAudioUrls.delete(canon);
            if (activePrefetchAudioUrl === audUrl) {
              activePrefetchAudioUrl = "";
              activePrefetchAudioAt = 0;
            }
            try { if (loader && typeof loader.destroy === "function") loader.destroy(); } catch (_) {}
            doneQueue();
            outerResolve(ok);
          };
          try {
            if (canon) inFlightPrefetchAudioUrls.add(canon);
            activePrefetchAudioUrl = audUrl;
            activePrefetchAudioAt = Date.now();
            loader = new LoaderCtor(cfg);
            if (!loader || typeof loader.load !== "function") {
              finish(false);
              return;
            }
            timer = setTimeout(() => finish(false), 8000);
            const loadCtx = {
              url: audUrl,
              type: "audioTrack",
              responseType: "text",
              level: null,
              id: typeof meta.trackIndex === "number" ? meta.trackIndex : 0,
              groupId: meta.groupId || "",
              deliveryDirectives: null
            };
            const loadCfg = {
              loadPolicy: (cfg.playlistLoadPolicy && cfg.playlistLoadPolicy.default) || {
                maxTimeToFirstByteMs: 8000,
                maxLoadTimeMs: 8000,
                timeoutRetry: null,
                errorRetry: null
              },
              timeout: 8000,
              maxRetry: 0,
              retryDelay: 0,
              maxRetryDelay: 0
            };
            const callbacks = {
              onSuccess(response) {
                try {
                  const raw = response && response.data;
                  const text = typeof raw === "string"
                    ? raw
                    : decodeUtf8Bytes(toUint8(raw));
                  if (text && text.trimStart().startsWith("#EXTM3U") && text.includes("#EXTINF:")) {
                    finish(emitDecryptedAudio(audUrl, text, { prefetched: true, decrypted: true }));
                    return;
                  }
                } catch (_) {}
                finish(false);
              },
              onError() { finish(false); },
              onTimeout() { finish(false); },
              onAbort() { finish(false); },
              onProgress() {}
            };
            loader.load(loadCtx, loadCfg, callbacks);
          } catch (_) {
            finish(false);
          }
        };
        hlsLoaderChain = hlsLoaderChain.then(() => new Promise((doneQueue) => {
          startLoad(doneQueue);
        })).catch(() => {});
      }).then((ok) => ok ? true : runCandidate(idx + 1));
    };

    return runCandidate(0);
  }

  function tryDecryptWithPageTransport(audUrl) {
    const canon = canonicalMediaUrl(audUrl);
    if (canon && capturedAudioUrls.has(canon)) return Promise.resolve(true);

    // 1. If the page overrode window.fetch (e.g. a transparent decrypting fetch wrapper), invoke it!
    if (typeof window.fetch === "function" && window.fetch !== ourFetchWrapper) {
      if (canon) inFlightPrefetchAudioUrls.add(canon);
      return Promise.resolve().then(() => window.fetch(audUrl)).then((resp) => {
        if (!resp || !resp.ok || typeof resp.text !== "function") return false;
        return resp.text().then((text) => {
          if (text && text.trimStart().startsWith("#EXTM3U") && text.includes("#EXTINF:")) {
            return emitDecryptedAudio(audUrl, text, { prefetched: true, decrypted: true });
          }
          return false;
        });
      }).catch(() => false).then((ok) => {
        if (canon) inFlightPrefetchAudioUrls.delete(canon);
        if (ok || (canon && capturedAudioUrls.has(canon))) return true;
        return tryDecryptWithPageXHR(audUrl);
      });
    }
    return tryDecryptWithPageXHR(audUrl);
  }

  function tryDecryptWithPageXHR(audUrl) {
    const canon = canonicalMediaUrl(audUrl);
    if (canon && capturedAudioUrls.has(canon)) return Promise.resolve(true);
    if (XMLHttpRequest.prototype.open === ourXHROpen && XMLHttpRequest.prototype.send === ourXHRSend) {
      return Promise.resolve(false);
    }
    return new Promise((resolve) => {
      let settled = false;
      const finish = (ok) => {
        if (settled) return;
        settled = true;
        if (canon) inFlightPrefetchAudioUrls.delete(canon);
        resolve(ok);
      };
      try {
        if (canon) inFlightPrefetchAudioUrls.add(canon);
        const xhr = new XMLHttpRequest();
        xhr.open("GET", audUrl, true);
        xhr.addEventListener("load", () => {
          try {
            let text = (!xhr.responseType || xhr.responseType === "text") && typeof xhr.responseText === "string"
              ? xhr.responseText
              : decodeUtf8Bytes(toUint8(xhr.response));
            if (text && text.trimStart().startsWith("#EXTM3U") && text.includes("#EXTINF:")) {
              finish(emitDecryptedAudio(audUrl, text, { prefetched: true, decrypted: true }));
              return;
            }
          } catch (_) {}
          finish(false);
        });
        xhr.addEventListener("error", () => finish(false));
        xhr.addEventListener("abort", () => finish(false));
        xhr.send();
      } catch (_) {
        finish(false);
      }
    });
  }

  function tryDecryptEncryptedAudio(audUrl) {
    const canon = canonicalMediaUrl(audUrl);
    if (!canon || capturedAudioUrls.has(canon)) return Promise.resolve(true);
    const entry = pendingEncryptedAudioMap.get(canon);
    if (!entry) return Promise.resolve(false);

    return tryDecryptBytesWithWebCrypto(entry.url, entry.rawBytes, entry.rawText).then((ok) => {
      if (ok || capturedAudioUrls.has(canon)) return true;
      return tryDecryptWithHlsLoader(entry.url, entry);
    }).then((ok) => {
      if (ok || capturedAudioUrls.has(canon)) return true;
      return tryDecryptWithPageTransport(entry.url);
    }).then((ok) => {
      if (ok || capturedAudioUrls.has(canon)) return true;
      if (entry.retryCount < 2) {
        entry.retryCount += 1;
        setTimeout(() => {
          if (!capturedAudioUrls.has(canon)) tryDecryptEncryptedAudio(entry.url);
        }, entry.retryCount === 1 ? 1200 : 3000);
      }
      return false;
    });
  }

  function prefetchTokenizedAudioTrack(audUrl, meta = {}) {
    const canon = canonicalMediaUrl(audUrl);
    if (!origFetch || !audUrl || (canon && capturedAudioUrls.has(canon)) || prefetchedAudioUrls.has(audUrl) || prefetchedAudioUrls.size >= 12) return;
    prefetchedAudioUrls.add(audUrl);
    const fetchPayload = (opts) => origFetch(audUrl, opts).then((resp) => {
      if (!resp) return { ok: false, status: 0, text: "", bytes: null };
      if (!resp.ok) return { ok: false, status: resp.status, text: "", bytes: null };
      if (typeof resp.arrayBuffer === "function") {
        return resp.arrayBuffer().then((buf) => {
          const bytes = new Uint8Array(buf);
          return { ok: true, status: resp.status, text: decodeUtf8Bytes(bytes), bytes };
        });
      }
      if (typeof resp.text === "function") {
        return resp.text().then((text) => ({
          ok: true,
          status: resp.status,
          text: text || "",
          bytes: typeof TextEncoder !== "undefined" ? new TextEncoder().encode(text || "") : null
        }));
      }
      return { ok: false, status: resp.status, text: "", bytes: null };
    });
    fetchPayload(undefined).then((res) => {
      if (!res.ok && (res.status === 401 || res.status === 403)) {
        return fetchPayload({ credentials: "include" });
      }
      return res;
    }).then((res) => {
      if (!res || !res.ok) {
        // Custom hls.js xhrSetup/fetchSetup or page fetch override may add required auth headers
        if (res && (res.status === 400 || res.status === 401 || res.status === 403)) {
          if (canon) {
            pendingEncryptedAudioMap.set(canon, {
              url: audUrl,
              groupId: meta.groupId || "",
              trackIndex: typeof meta.trackIndex === "number" ? meta.trackIndex : 0,
              rawBytes: null,
              rawText: "",
              retryCount: 0
            });
          }
          tryDecryptEncryptedAudio(audUrl);
        } else {
          prefetchedAudioUrls.delete(audUrl);
        }
        return;
      }
      const text = res.text;
      if (text && text.length <= MAX_INLINE_VOD_MANIFEST_BYTES && text.trimStart().startsWith("#EXTM3U") && text.includes("#EXTINF:")) {
        emitDecryptedAudio(audUrl, text, { prefetched: true, decrypted: false, plaintextDirect: true });
      } else {
        // Non-#EXTM3U payload on HTTP 200 means this audio playlist is encrypted:
        // guard against passing raw ciphertext to LocalMediaProxy, then try generic in-page decryption!
        emit({ kind: "encrypted_audio_ref", url: audUrl });
        if (canon && res.bytes && res.bytes.length <= 300000) {
          pendingEncryptedAudioMap.set(canon, {
            url: audUrl,
            groupId: meta.groupId || "",
            trackIndex: typeof meta.trackIndex === "number" ? meta.trackIndex : 0,
            rawBytes: res.bytes,
            rawText: text || "",
            retryCount: 0
          });
          tryDecryptEncryptedAudio(audUrl);
        }
      }
    }).catch(() => {
      prefetchedAudioUrls.delete(audUrl);
    });
  }

  function reportSubtitle(rawUrl, label, language, source = "network", sampleText = "") {
    const url = toAbsURL(rawUrl);
    if (!url) return;
    if (/thumb|sprite|preview|bif|storyboard|chapter|seek/i.test(url) && !/sub|cap|eng|en\b/i.test(url)) return;
    const explicitLabel = (label || "").trim();
    const explicitLang = (language || "").trim();
    const inferredLang = explicitLang || inferSubtitleLang(url, explicitLabel, sampleText);
    const finalLabel = explicitLabel || inferSubtitleLabel(url, inferredLang);
    emit({
      kind: "subtitle",
      url,
      label: finalLabel,
      language: inferredLang || "und",
      source,
      hasExplicitMeta: Boolean(explicitLabel || explicitLang)
    });
  }

  function sniffScriptLanguage(sampleText) {
    if (!sampleText || typeof sampleText !== "string") return "";
    // Strip WebVTT/ASS headers and timestamps before checking character script
    const body = sampleText.slice(0, 6000).replace(/^WEBVTT.*$/im, "").replace(/\d{1,2}:\d{2}[:.,\d\s\->]+/g, " ");
    const han = (body.match(/[\u4E00-\u9FFF]/g) || []).length;
    const kana = (body.match(/[\u3040-\u30FF]/g) || []).length;
    const hangul = (body.match(/[\uAC00-\uD7AF]/g) || []).length;
    const arabic = (body.match(/[\u0600-\u06FF]/g) || []).length;
    const cyrillic = (body.match(/[\u0400-\u04FF]/g) || []).length;
    if (kana >= 8) return "ja";
    if (han >= 12 && kana < 4) return "zh";
    if (hangul >= 10) return "ko";
    if (arabic >= 12) return "ar";
    if (cyrillic >= 15) return "ru";
    return "";
  }

  function urlPathOnly(url) {
    try {
      return new URL(url).pathname.toLowerCase();
    } catch (_) {
      return String(url || "").split(/[?#]/)[0].toLowerCase();
    }
  }

  function matchLangText(text, isPath = false) {
    const s = String(text || "").toLowerCase().trim();
    if (!s) return "";
    // Non-alphanumeric boundary helper (never allows trailing digits like hex hashes id9b/zh3f)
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
  }

  function inferSubtitleLabel(url, inferredLang = "") {
    const langMap = {
      en: "English", zh: "Chinese", es: "Spanish", fr: "French", de: "German",
      ja: "Japanese", ko: "Korean", pt: "Portuguese", ar: "Arabic", it: "Italian",
      ru: "Russian", id: "Indonesian", vi: "Vietnamese", th: "Thai", tr: "Turkish",
      pl: "Polish", ro: "Romanian"
    };
    const lang = inferredLang || matchLangText(urlPathOnly(url), true);
    if (lang && langMap[lang]) return langMap[lang];
    try {
      const seg = new URL(url).pathname.split("/").pop() || "Subtitles";
      return seg.replace(/\.(vtt|srt|ass|ssa)$/i, "");
    } catch (_) {
      return "Subtitles";
    }
  }

  function inferSubtitleLang(url, label, sampleText = "") {
    // Strict precedence: explicit label -> script sniff -> URL pathname (never hostname/TLD!)
    const fromLabel = matchLangText(label, false);
    if (fromLabel) return fromLabel;
    const fromScript = sniffScriptLanguage(sampleText);
    if (fromScript) return fromScript;
    const fromPath = matchLangText(urlPathOnly(url), true);
    if (fromPath) return fromPath;
    return "und";
  }

  function parseNumericSeconds(val) {
    if (typeof val === "number" && Number.isFinite(val)) return val;
    if (typeof val === "string") {
      const s = val.trim();
      if (!s) return NaN;
      if (/^\d+(?:\.\d+)?$/.test(s)) return Number(s);
      const parts = s.split(":").map(Number);
      if (parts.every((n) => Number.isFinite(n))) {
        if (parts.length === 2) return parts[0] * 60 + parts[1];
        if (parts.length === 3) return parts[0] * 3600 + parts[1] * 60 + parts[2];
      }
    }
    return NaN;
  }

  function classifyChapterTitle(rawTitle, durationSec) {
    const t = String(rawTitle || "").toLowerCase().trim();
    if (!t) return null;
    const has = (...words) => words.some((w) => t.includes(w));
    const hasWord = (w) => new RegExp(`(^|[^a-z])${w}([^a-z]|$)`).test(t);
    if (has("opening", "theme") || hasWord("op")) return "opening";
    if (has("outro", "closing", "credits", "credit", "ending") || hasWord("ed")) return "ending";
    if (has("intro")) {
      // Guard against falsely classifying a long cold-open story "Intro" as a skippable opening
      if (Number.isFinite(durationSec) && durationSec >= 35 && durationSec <= 125) return "opening";
      return null;
    }
    if (has("recap", "previously") && !has("prologue")) return "recap";
    if (has("next episode", "on the next", "preview", "to be continued")) return "preview";
    return null;
  }

  function reportSkipSegments(rawList) {
    if (!Array.isArray(rawList) || !rawList.length) return;
    const clean = [];
    for (const seg of rawList) {
      if (!seg || typeof seg !== "object") continue;
      const start = parseNumericSeconds(seg.start);
      const end = parseNumericSeconds(seg.end);
      if (!Number.isFinite(start) || !Number.isFinite(end)) continue;
      if (start < 0 || end <= start || end - start < 5 || end > 28800) continue;
      if (start === 0 && end === 0) continue;
      const kind = String(seg.kind || "").toLowerCase();
      if (!["opening", "ending", "recap", "preview", "post_credits"].includes(kind)) continue;
      const roundedStart = Math.round(start * 100) / 100;
      const roundedEnd = Math.round(end * 100) / 100;
      const sig = `${kind}|${roundedStart}|${roundedEnd}`;
      if (seenSkipSigs.has(sig)) continue;
      seenSkipSigs.add(sig);
      clean.push({
        kind,
        start: roundedStart,
        end: roundedEnd,
        title: typeof seg.title === "string" ? seg.title.slice(0, 64) : ""
      });
    }
    if (clean.length) {
      emit({ kind: "skip_segments", segments: clean });
    }
  }

  function reportChapterTrack(rawUrl) {
    const abs = toAbsURL(rawUrl);
    if (!abs || seenSkipSigs.has(`chtrack|${abs}`)) return;
    seenSkipSigs.add(`chtrack|${abs}`);
    emit({ kind: "chapter_track", url: abs });
  }

  function normalizeQualityTier(width, height, url) {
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
    if (url && typeof url === "string") {
      try {
        const segs = new URL(url).pathname.split("/").filter(Boolean);
        if (segs.length) {
          const fname = segs[segs.length - 1].replace(/\.[a-z0-9]{2,5}$/i, "").toLowerCase();
          const m = fname.match(/(?:^|[._-])(?:[svhqfr])?(2160|1440|1080|720|480|360)p(?:[._-]|$)/i);
          if (m) return parseInt(m[1], 10);
        }
      } catch (_) {}
    }
    return 0;
  }

  function formatQualityTierLabel(tier) {
    if (tier >= 2160) return "4K";
    if (tier >= 1440) return "1440p";
    if (tier >= 1080) return "1080p";
    if (tier >= 720) return "720p";
    if (tier >= 480) return "480p";
    if (tier >= 360) return "360p";
    return "";
  }

  function parseQualityHint(rawHint, url) {
    let tier = 0;
    if (typeof rawHint === "number" && Number.isFinite(rawHint) && rawHint >= 240 && rawHint <= 4320) {
      tier = normalizeQualityTier(0, rawHint, "");
    } else if (typeof rawHint === "string" && rawHint.trim()) {
      const s = rawHint.trim().toLowerCase();
      const pMatch = s.match(/(?:^|[^0-9])(2160|1440|1080|720|480|360)p?(?:[^0-9]|$)/);
      if (pMatch) tier = parseInt(pMatch[1], 10);
      else if (/\b(?:4k|uhd|ultra\s*hd)\b/.test(s)) tier = 2160;
      else if (/\b(?:2k|qhd)\b/.test(s)) tier = 1440;
      else if (/\b(?:fhd|full\s*hd)\b/.test(s)) tier = 1080;
      else if (/\bhd\b/.test(s)) tier = 720;
      else if (/\bsd\b/.test(s)) tier = 480;
    }
    if (!tier && url) tier = normalizeQualityTier(0, 0, url);
    return { tier, label: formatQualityTierLabel(tier) };
  }

  function prefetchQualityVariantManifest(variant) {
    if (!origFetch || !variant || !variant.url || typeof variant.url !== "string") return false;
    if (!/\.m3u8(\?|$)/i.test(variant.url)) return false;
    const canon = canonicalMediaUrl(variant.url);
    const exactKey = variant.url.split("#")[0];
    if (!canon || prefetchedQualityUrls.has(exactKey) || prefetchedQualityUrls.size >= 12) return false;
    if (plaintextManifestUrls.has(canon) || prefetchedVideoManifestUrls.has(canon)) return false;
    prefetchedQualityUrls.add(exactKey);
    prefetchedQualityUrls.add(canon);

    const doFetch = (opts) => origFetch(variant.url, opts).then((resp) => {
      if (!resp) return { ok: false, status: 0, url: variant.url, text: "" };
      if (!resp.ok) return { ok: false, status: resp.status, url: resp.url || variant.url, text: "" };
      const cl = parseInt((resp.headers && resp.headers.get && resp.headers.get("content-length")) || "0", 10);
      if (cl && cl > MAX_PLAYLIST_TEXT_BYTES) {
        try { resp.body && typeof resp.body.cancel === "function" && resp.body.cancel(); } catch (_) {}
        return { ok: false, status: 200, url: resp.url || variant.url, text: "" };
      }
      if (typeof resp.text !== "function") return { ok: false, status: resp.status, url: resp.url || variant.url, text: "" };
      return resp.text().then((text) => ({ ok: true, status: resp.status, url: resp.url || variant.url, text: text || "" }));
    });

    doFetch(undefined).then((res) => {
      if (!res.ok && (res.status === 401 || res.status === 403)) {
        return doFetch({ credentials: "include" });
      }
      return res;
    }).then((res) => {
      if (!res || !res.ok || !res.text || res.text.length > MAX_PLAYLIST_TEXT_BYTES) return;
      const trimmed = res.text.trimStart();
      if (!trimmed.startsWith("#EXTM3U")) return;
      const finalUrl = res.url || variant.url;
      const parsed = parseM3U8(res.text, finalUrl);
      if (!parsed || parsed.isMaster || !parsed.isMedia || parsed.isAudioOnly) return;
      if (!shouldInlineVODManifest(finalUrl, res.text, parsed)) return;
      plaintextManifestUrls.add(canonicalMediaUrl(finalUrl));
      plaintextManifestUrls.add(canon);
      emit({
        kind: "quality_manifest",
        url: variant.url,
        finalUrl,
        label: variant.label || "",
        width: variant.width || parsed.maxWidth || 0,
        height: variant.height || parsed.maxHeight || variant.tier || 0,
        duration: parsed.duration || 0,
        inlineManifest: res.text
      });
    }).catch(() => {});
    return true;
  }

  function activateQualityGroup(group, anchorUrl) {
    if (!group || !group.variants || group.variants.length < 2) return;
    const key = `${group.id}|${(anchorUrl || group.anchorUrl || "").split("#")[0]}`;
    if (activatedQualityGroupIds.has(key)) return;
    activatedQualityGroupIds.add(key);

    emit({
      kind: "quality_variants",
      anchorUrl: anchorUrl || group.anchorUrl || group.variants[0].url,
      variants: group.variants.map((v) => ({
        url: v.url,
        label: v.label,
        width: v.width || 0,
        height: v.height || v.tier || 0,
        bandwidth: v.bandwidth || 0
      }))
    });

    // For tokenized/IP-locked VOD .m3u8 groups, prefetch highest quality first (plus up to 3 lower tiers)
    // from Safari's browser session so SafariCast can auto-start in highest quality AND switch tiers seamlessly.
    let prefetchedCount = 0;
    for (const v of group.variants) {
      if (prefetchedCount >= 4) break;
      if (/\.m3u8(\?|$)/i.test(v.url) && (hasEphemeralTokenURL(v.url) || hasPathTokenURL(v.url))) {
        if (prefetchQualityVariantManifest(v)) {
          prefetchedCount += 1;
        }
      }
    }
  }

  function registerQualityVariantGroup(rawVariants, anchorUrl = "", autoActivate = false) {
    if (!Array.isArray(rawVariants) || rawVariants.length < 2) return;
    const byTier = new Map();
    const seenUrlsInGroup = new Set();
    for (const v of rawVariants) {
      if (!v || typeof v.url !== "string" || !/^https?:\/\//i.test(v.url)) continue;
      const noFrag = v.url.split("#")[0];
      const canon = canonicalMediaUrl(v.url);
      if (!noFrag || seenUrlsInGroup.has(noFrag)) continue;
      seenUrlsInGroup.add(noFrag);
      const tier = v.tier || normalizeQualityTier(v.width, v.height, v.url);
      const label = v.label || formatQualityTierLabel(tier);
      if (!tier && !v.bandwidth) continue;
      const tierKey = tier ? `t:${tier}` : `bw:${v.bandwidth}`;
      const existing = byTier.get(tierKey);
      if (!existing || ((v.bandwidth || 0) > (existing.bandwidth || 0))) {
        byTier.set(tierKey, {
          url: v.url,
          noFrag,
          canon,
          label: label || `${Math.round((v.bandwidth || 0) / 1000)}k`,
          width: v.width || 0,
          height: v.height || tier || 0,
          bandwidth: v.bandwidth || 0,
          tier
        });
      }
    }
    const variants = Array.from(byTier.values()).sort((a, b) => {
      if (b.tier !== a.tier) return b.tier - a.tier;
      return (b.bandwidth || 0) - (a.bandwidth || 0);
    });
    if (variants.length < 2) return;
    const id = variants.map((v) => v.noFrag).join("|");
    let group = qualityVariantGroups.find((g) => g.id === id);
    if (!group) {
      group = { id, anchorUrl, variants };
      qualityVariantGroups.push(group);
      if (qualityVariantGroups.length > 12) qualityVariantGroups.shift();
    }
    if (autoActivate) {
      activateQualityGroup(group, anchorUrl || variants[0].url);
      return;
    }
    // Only activate JSON-discovered quality groups once a member URL is actually loaded by the player!
    for (const u of seenUrls) {
      const noFragU = u.split("#")[0];
      const cu = canonicalMediaUrl(u);
      if (variants.some((v) => v.noFrag === noFragU || (cu && v.canon === cu))) {
        activateQualityGroup(group, u);
        break;
      }
    }
  }

  function tryExtractQualityVariantsFromArray(arr, baseUrl) {
    if (!Array.isArray(arr) || arr.length < 2 || arr.length > 16) return;
    // Reject movie/episode catalog lists (distinct IDs, titles/posters/overviews)
    const catalogIds = new Set();
    let looksLikeCatalog = false;
    for (const item of arr) {
      if (!item || typeof item !== "object" || Array.isArray(item)) continue;
      if (item.poster || item.poster_path || item.backdrop_path || item.overview || item.synopsis) {
        looksLikeCatalog = true;
        break;
      }
      const cid = item.tmdbId ?? item.imdbId ?? item.episodeNumber ?? item.episode_number ?? item.episode ?? item.ep ?? item.seasonNumber;
      if (cid != null) catalogIds.add(String(cid));
    }
    if (looksLikeCatalog || catalogIds.size >= 2) return;

    const extracted = [];
    for (const item of arr) {
      if (!item || typeof item !== "object" || Array.isArray(item)) continue;
      const rawUrl = item.url || item.file || item.src || item.uri || item.link;
      if (typeof rawUrl !== "string" || !rawUrl.trim()) continue;
      let abs = "";
      try { abs = new URL(rawUrl.trim(), baseUrl).href; } catch (_) { continue; }
      if (!/^https?:\/\//i.test(abs) || SUB_EXT_RE.test(abs)) continue;
      const itemType = String(item.type || item.mimeType || item.format || "").toLowerCase();
      const isMediaUrl = MEDIA_EXT_RE.test(abs) || /mpegurl|hls|mp4|webm|dash|video/.test(itemType);
      if (!isMediaUrl) continue;
      const hintVal = item.quality ?? item.resolution ?? item.res ?? item.size ?? item.label ?? item.name ?? item.height;
      const parsedHint = parseQualityHint(hintVal, abs);
      if (!parsedHint.tier) continue;
      extracted.push({
        url: abs,
        label: parsedHint.label,
        width: Number(item.width) || 0,
        height: Number(item.height) || parsedHint.tier,
        bandwidth: Number(item.bandwidth || item.bitrate) || 0,
        tier: parsedHint.tier
      });
    }
    if (extracted.length >= 2) {
      registerQualityVariantGroup(extracted, "", false);
    }
  }

  function tryExtractQualityVariantsFromMap(obj, baseUrl) {
    if (!obj || typeof obj !== "object" || Array.isArray(obj)) return;
    const keys = Object.keys(obj);
    if (keys.length < 2 || keys.length > 12) return;
    const extracted = [];
    for (const k of keys) {
      const val = obj[k];
      if (typeof val !== "string" || !val.trim()) continue;
      let abs = "";
      try { abs = new URL(val.trim(), baseUrl).href; } catch (_) { continue; }
      if (!/^https?:\/\//i.test(abs) || SUB_EXT_RE.test(abs) || !MEDIA_EXT_RE.test(abs)) continue;
      const parsedHint = parseQualityHint(k, "");
      if (!parsedHint.tier) continue;
      extracted.push({
        url: abs,
        label: parsedHint.label,
        width: 0,
        height: parsedHint.tier,
        bandwidth: 0,
        tier: parsedHint.tier
      });
    }
    if (extracted.length >= 2) {
      registerQualityVariantGroup(extracted, "", false);
    }
  }

  function looksLikeSubtitleOrSkipJSON(text) {
    if (!text || typeof text !== "string" || text.length < 24 || text.length > 300000) return false;
    let first = "";
    for (let i = 0; i < text.length && i < 32; i++) {
      const ch = text.charCodeAt(i);
      if (ch > 32) { first = text[i]; break; }
    }
    if (first !== "{" && first !== "[") return false;
    return /\.(?:vtt|srt|ass|ssa)/i.test(text) ||
      /"(?:tracks|subtitles|captions|intro|outro|opening|ending|chapters|skipTimes|skip_times)"/i.test(text) ||
      (/\.(?:m3u8|mp4|webm|mpd)/i.test(text) && /"(?:sources|qualities|streams|levels|files|variants|quality|resolution|2160p|1440p|1080p|720p|480p|4k)"/i.test(text));
  }

  function extractSubtitlesFromParsedObj(obj, baseUrl) {
    if (!obj || typeof obj !== "object") return;
    try {
      const foundSegments = [];
      const tryRangeObj = (val, kind, title) => {
        if (!val || typeof val !== "object" || Array.isArray(val)) return;
        const start = parseNumericSeconds(val.start ?? val.startTime ?? val.start_sec ?? val.from);
        const end = parseNumericSeconds(val.end ?? val.endTime ?? val.end_sec ?? val.to);
        if (Number.isFinite(start) && Number.isFinite(end) && end > start && !(start === 0 && end === 0)) {
          foundSegments.push({ kind, start, end, title: title || "" });
        }
      };
      const visit = (node, depth) => {
        if (!node || depth > 8) return;
        if (Array.isArray(node)) {
          tryExtractQualityVariantsFromArray(node, baseUrl);
          for (const item of node) visit(item, depth + 1);
          return;
        }
        if (typeof node === "object") {
          tryExtractQualityVariantsFromMap(node, baseUrl);
          const fileUrl = node.file || node.url || node.src || node.uri || node.link || node.path;
          const kind = String(node.kind || node.type || "").toLowerCase();
          if (typeof fileUrl === "string" && kind === "chapters") {
            try {
              reportChapterTrack(new URL(fileUrl, baseUrl).href);
            } catch (_) {}
          } else if (typeof fileUrl === "string" && (SUB_EXT_RE.test(fileUrl) || kind === "captions" || kind === "caption" || kind === "subtitles" || kind === "subtitle")) {
            if (kind !== "thumbnails" && kind !== "metadata") {
              try {
                const abs = new URL(fileUrl, baseUrl).href;
                reportSubtitle(
                  abs,
                  node.label || node.name || node.title || node.display || node.lang_name || "",
                  node.lang || node.language || node.srclang || node.langCode || node.languageCode || node.code || node.locale || "",
                  "json"
                );
              } catch (_) {}
            }
          }
          // Support language-keyed subtitle maps: { "en": "sub_1.vtt", "zh-CN": "sub_0.vtt" }
          for (const k of Object.keys(node)) {
            const val = node[k];
            if (typeof val === "string" && SUB_EXT_RE.test(val) && !/^(?:file|url|src|uri|link|path)$/i.test(k)) {
              try {
                const abs = new URL(val, baseUrl).href;
                const keyLang = matchLangText(k, false);
                reportSubtitle(abs, keyLang ? "" : k, keyLang || k, "json");
              } catch (_) {}
            }
          }

          // Generic direct intro/outro/opening/ending/recap objects
          tryRangeObj(node.intro, "opening", "Opening");
          tryRangeObj(node.opening, "opening", "Opening");
          tryRangeObj(node.op, "opening", "Opening");
          tryRangeObj(node.outro, "ending", "Ending");
          tryRangeObj(node.ending, "ending", "Ending");
          tryRangeObj(node.ed, "ending", "Ending");
          tryRangeObj(node.recap, "recap", "Recap");

          // Generic chapters array: [{ title/name/label, start/startTime, end/endTime }]
          if (Array.isArray(node.chapters)) {
            for (const ch of node.chapters) {
              if (!ch || typeof ch !== "object") continue;
              const start = parseNumericSeconds(ch.start ?? ch.startTime ?? ch.start_sec);
              const end = parseNumericSeconds(ch.end ?? ch.endTime ?? ch.end_sec);
              const chTitle = ch.title || ch.name || ch.label || "";
              const mapped = classifyChapterTitle(chTitle, end - start);
              if (mapped && Number.isFinite(start) && Number.isFinite(end) && end > start) {
                foundSegments.push({ kind: mapped, start, end, title: chTitle });
              }
            }
          }

          // Generic skipTimes / skip_times array
          const skipArr = Array.isArray(node.skipTimes) ? node.skipTimes : (Array.isArray(node.skip_times) ? node.skip_times : null);
          if (skipArr) {
            for (const entry of skipArr) {
              if (!entry || typeof entry !== "object") continue;
              const rawType = String(entry.skipType || entry.type || entry.kind || "").toLowerCase();
              const mapped =
                rawType === "op" || rawType === "mixed-op" || rawType === "intro" || rawType === "opening" ? "opening" :
                rawType === "ed" || rawType === "mixed-ed" || rawType === "outro" || rawType === "ending" ? "ending" :
                rawType === "recap" ? "recap" :
                rawType === "post_credits" || rawType === "post-credits" ? "post_credits" : null;
              if (!mapped) continue;
              const iv = entry.interval && typeof entry.interval === "object" ? entry.interval : entry;
              tryRangeObj(iv, mapped, entry.title || "");
            }
          }

          for (const k of Object.keys(node)) {
            visit(node[k], depth + 1);
          }
        }
      };
      visit(obj, 0);
      if (foundSegments.length) {
        reportSkipSegments(foundSegments);
      }
    } catch (_) {}
  }

  function extractSubtitlesFromJSON(text, baseUrl) {
    if (!text || text.length > 300000) return;
    if (
      !/\.(vtt|srt|ass|ssa)/i.test(text) &&
      !/"(?:tracks|subtitles|captions|intro|outro|opening|ending|chapters|skipTimes|skip_times)"/i.test(text) &&
      !(/\.(?:m3u8|mp4|webm|mpd)/i.test(text) && /"(?:sources|qualities|streams|levels|files|variants|quality|resolution|2160p|1440p|1080p|720p|480p|4k)"/i.test(text))
    ) return;
    try {
      const obj = origJSONParse ? origJSONParse(text) : JSON.parse(text);
      extractSubtitlesFromParsedObj(obj, baseUrl);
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
    return /[?&](?:token|sig|signature|expires|exp|auth|key|md5|hash|hmac|hdnts|policy|st|verify)=|[?&][a-z]=[A-Za-z0-9._-]{16,}|eyJ[A-Za-z0-9_-]{10,}/i.test(url);
  }

  function hasPathTokenURL(url) {
    if (!url || typeof url !== "string") return false;
    try {
      const segs = new URL(url).pathname.split("/").filter(Boolean);
      return segs.some((s) => s.length >= 24 && /[A-Za-z]/.test(s) && /[0-9_-]/.test(s));
    } catch (_) {
      return false;
    }
  }

  function shouldInlineVODManifest(url, text, parsed) {
    if (!parsed || !parsed.isMedia || parsed.isMaster) return false;
    if (!text || typeof text !== "string" || text.length > MAX_INLINE_VOD_MANIFEST_BYTES) return false;
    // Only inline VOD media playlists (#EXT-X-ENDLIST); inlining live sliding-window playlists freezes live streams!
    if (!/#EXT-X-ENDLIST\b/i.test(text)) return false;
    return hasEphemeralTokenURL(url) || hasPathTokenURL(url);
  }

  // On iPhone Safari, native <video src="...m3u8"> bypasses JS fetch/XHR so manifest metadata,
  // multi-language audio tracks, subtitles, and tokenized inline playlists are never seen unless prefetched once.
  function prefetchNativeVideoManifest(rawUrl, hintHeight = 0, hintWidth = 0) {
    if (!origFetch || !rawUrl || typeof rawUrl !== "string") return;
    const canon = canonicalMediaUrl(rawUrl);
    if (!canon || plaintextManifestUrls.has(canon) || seenNetworkPlaylistUrls.has(canon) || prefetchedVideoManifestUrls.has(canon) || prefetchedQualityUrls.has(canon) || prefetchedVideoManifestUrls.size >= 8) return;
    prefetchedVideoManifestUrls.add(canon);

    const doFetch = (opts) => origFetch(rawUrl, opts).then((resp) => {
      if (!resp) return { ok: false, status: 0, url: rawUrl, text: "" };
      if (!resp.ok) return { ok: false, status: resp.status, url: resp.url || rawUrl, text: "" };
      const cl = parseInt((resp.headers && resp.headers.get && resp.headers.get("content-length")) || "0", 10);
      if (cl && cl > MAX_PLAYLIST_TEXT_BYTES) {
        try { resp.body && typeof resp.body.cancel === "function" && resp.body.cancel(); } catch (_) {}
        return { ok: false, status: 200, url: resp.url || rawUrl, text: "" };
      }
      if (typeof resp.text !== "function") return { ok: false, status: resp.status, url: resp.url || rawUrl, text: "" };
      return resp.text().then((text) => ({ ok: true, status: resp.status, url: resp.url || rawUrl, text: text || "" }));
    });

    doFetch(undefined).then((res) => {
      if (!res.ok && (res.status === 401 || res.status === 403)) {
        return doFetch({ credentials: "include" });
      }
      return res;
    }).then((res) => {
      if (!res || !res.ok || !res.text || res.text.length > MAX_PLAYLIST_TEXT_BYTES) return;
      const trimmed = res.text.trimStart();
      if (!trimmed.startsWith("#EXTM3U")) return;
      const finalUrl = res.url || rawUrl;
      const parsed = parseM3U8(res.text, finalUrl);
      if (!parsed) return;
      plaintextManifestUrls.add(canonicalMediaUrl(finalUrl));
      plaintextManifestUrls.add(canon);
      if (parsed.isMedia && (parsed.isAudioOnly || looksAudioOnlyURL(finalUrl))) {
        emitDecryptedAudio(finalUrl, res.text, { prefetched: true, decrypted: false, plaintextDirect: true });
        return;
      }
      const shouldInline = shouldInlineVODManifest(finalUrl, res.text, parsed);
      reportCandidate(finalUrl, {
        contentType: "application/x-mpegurl",
        source: "fetch",
        inlineManifest: shouldInline ? res.text : "",
        width: parsed.maxWidth || hintWidth || 0,
        height: parsed.maxHeight || hintHeight || 0,
        ...parsed
      });
      // For native iPhone <video src="...master.m3u8?token=...">, also prefetch the highest-quality child variant
      // so tokenized/IP-locked VOD media playlists can be inlined from Safari's browser session.
      if (parsed.isMaster) {
        const bestChild = parsed.bestChildUrl || (parsed.childUrls && parsed.childUrls[0]) || "";
        if (bestChild && (
          hasEphemeralTokenURL(finalUrl) || hasPathTokenURL(finalUrl) ||
          hasEphemeralTokenURL(bestChild) || hasPathTokenURL(bestChild)
        )) {
          prefetchNativeVideoManifest(bestChild, parsed.bestChildHeight || parsed.maxHeight || 0, parsed.bestChildWidth || parsed.maxWidth || 0);
        }
        if (parsed.masterVariants && parsed.masterVariants.length >= 2) {
          registerQualityVariantGroup(parsed.masterVariants, finalUrl, true);
        }
      }
    }).catch(() => {});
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
      const inferredLang = inferSubtitleLang(url, "");
      const inferredLabel = inferredLang !== "und" ? inferSubtitleLabel(url) : "Audio";
      emit({
        kind: "audio_track_ref",
        url,
        label: inferredLabel,
        language: inferredLang !== "und" ? inferredLang : ""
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
    const canonReported = canonicalMediaUrl(url);
    for (const group of qualityVariantGroups) {
      if (group.variants.some((v) => v.url === url || (canonReported && v.canon === canonReported))) {
        activateQualityGroup(group, url);
      }
    }
    const isNativeVideoHLS =
      (meta.source === "video_src" || meta.source === "dom_video" || meta.source === "perf") &&
      !meta.inlineManifest &&
      (/\.m3u8(\?|$)/i.test(url) || ct.includes("mpegurl"));
    if (isNativeVideoHLS) {
      prefetchNativeVideoManifest(url);
    }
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
      width: meta.width || meta.maxWidth || 0,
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

  function handleDecryptedManifest(text, explicitBaseUrl = "") {
    if (!text || text.length < 20 || text.length > MAX_PLAYLIST_TEXT_BYTES) return;
    if (text.indexOf("#EXTM3U") === -1) return;
    if (text.indexOf("#EXT-X-STREAM-INF") === -1 && text.indexOf("#EXTINF:") === -1) return;

    const mid = Math.floor(text.length / 2);
    const hash = `${text.length}:${text.slice(0, 64)}:${text.slice(mid, mid + 64)}:${text.slice(-48)}`;
    if (seenDecryptedHashes.has(hash)) return;
    seenDecryptedHashes.add(hash);

    const now = Date.now();
    const isMasterText = text.indexOf("#EXT-X-STREAM-INF") !== -1;
    let textLooksAudio = false;
    let textHasVideoTok = false;
    if (!isMasterText) {
      const mLines = text.split(/\r?\n/);
      let firstSeg = "";
      let mapUri = "";
      for (let i = 0; i < mLines.length && (!firstSeg || !mapUri); i++) {
        const ml = mLines[i].trim();
        if (!ml) continue;
        if (!mapUri && ml.startsWith("#EXT-X-MAP:")) {
          const mm = ml.match(/URI="([^"]+)"/i);
          if (mm) mapUri = mm[1];
        } else if (!firstSeg && !ml.startsWith("#")) {
          firstSeg = ml;
        }
      }
      const segSample = `${urlFilename(mapUri)} ${urlFilename(firstSeg)}`.toLowerCase();
      textHasVideoTok = /[-_]v[1-9](?:[-_.]|$)/.test(segSample);
      textLooksAudio =
        /[-_]v0(?:[-_.]|$)/.test(segSample) ||
        (/[-_]a\d+(?:[-_.]|$)/.test(segSample) && !textHasVideoTok) ||
        (/\b(audio|aac|m4a|opus|mp4a)\b/.test(segSample) && !/\b(video|avc|h264|hevc|1080|720|480)\b/.test(segSample));
    }

    const freshVideo = (activeDecryptVideoUrl && now - activeDecryptVideoAt < 2500) ? activeDecryptVideoUrl : "";
    const freshAudio = (activeDecryptAudioUrl && now - activeDecryptAudioAt < 2500) ? activeDecryptAudioUrl : "";
    const freshPrefetchAudio = (activePrefetchAudioUrl && now - activePrefetchAudioAt < 8000) ? activePrefetchAudioUrl : "";
    const freshActive = (activeDecryptSourceUrl && now - activeDecryptSourceAt < 2500) ? activeDecryptSourceUrl : "";

    let pickedActive = "";
    if (!explicitBaseUrl) {
      if (isMasterText || textHasVideoTok) {
        pickedActive = freshVideo || freshActive;
      } else if (textLooksAudio) {
        pickedActive = freshAudio || freshPrefetchAudio || freshActive;
      } else {
        pickedActive = freshActive || freshVideo || freshAudio || freshPrefetchAudio;
      }
      if (pickedActive) {
        if (pickedActive === activeDecryptSourceUrl) { activeDecryptSourceUrl = ""; activeDecryptSourceAt = 0; }
        if (pickedActive === activeDecryptVideoUrl) { activeDecryptVideoUrl = ""; activeDecryptVideoAt = 0; }
        if (pickedActive === activeDecryptAudioUrl) { activeDecryptAudioUrl = ""; activeDecryptAudioAt = 0; }
        const qIdx = pendingEncryptedQueue.indexOf(pickedActive);
        if (qIdx !== -1) pendingEncryptedQueue.splice(qIdx, 1);
      }
    }
    const queuedUrl = (!explicitBaseUrl && !pickedActive && pendingEncryptedQueue.length > 0) ? pendingEncryptedQueue.shift() : "";
    const baseUrl = explicitBaseUrl || pickedActive || queuedUrl || lastEncryptedManifestUrl || lastMediaRequestUrl || location.href;
    const anchorBase = baseUrl.split("#")[0];
    const alreadyPlaintext = plaintextManifestUrls.has(canonicalMediaUrl(anchorBase));
    const parsed = parseM3U8(text, baseUrl, !alreadyPlaintext);
    if (!parsed) return;

    // If this decrypted playlist is an audio-only HLS rendition (e.g. #EXT-X-MEDIA:TYPE=AUDIO or -v0-a1 segments),
    // report it as a separate audio track so LocalMediaProxy can mux it with the video playlist via a synthesized master!
    if (parsed.isMedia && parsed.isAudioOnly) {
      const isPrefetch = matchesUrlSet(inFlightPrefetchAudioUrls, anchorBase);
      emitDecryptedAudio(anchorBase, text, {
        urlOverride: `${anchorBase}#safaricast-audio-${seenDecryptedHashes.size}.m3u8`,
        prefetched: isPrefetch,
        decrypted: !alreadyPlaintext
      });
      return;
    }

    // Create a stable synthetic key tied to the real CDN URL (so relative segment URIs resolve cleanly).
    // If this exact URL was already confirmed plaintext via fetch/XHR, tag as "fetch_decoded" so it never poisons encryptedHosts!
    const syntheticUrl = `${anchorBase}#safaricast-decrypted-${seenDecryptedHashes.size}.m3u8`;

    reportCandidate(syntheticUrl, {
      contentType: "application/x-mpegurl",
      source: alreadyPlaintext ? "fetch_decoded" : "decrypted_m3u8",
      inlineManifest: text,
      ...parsed
    });
  }

  // Generic hooks for client-side decrypted HLS manifests & configs (e.g. WebCrypto / JS decrypted .m3u8 / JSON)
  if (origObjectAssign) {
    try {
      Object.assign = function (target, source) {
        const res = origObjectAssign.apply(Object, arguments);
        if (res && typeof res === "object") {
          try {
            if (typeof res.pLoader === "function" || typeof res.loader === "function") {
              rememberHlsConfig(res);
            }
          } catch (_) {}
        }
        return res;
      };
    } catch (_) {}
  }

  if (subtleTarget && origSubtleDecrypt) {
    try {
      subtleTarget.decrypt = function (algorithm, key, data) {
        const dataBytes = toUint8(data);
        const promise = origSubtleDecrypt.apply(this, arguments);
        if (promise && typeof promise.then === "function") {
          promise.then((plainBuf) => {
            try {
              const plainBytes = toUint8(plainBuf);
              if (!plainBytes || plainBytes.length < 20 || plainBytes.length > 300000) return;
              const decoded = decodeUtf8Bytes(plainBytes);
              if (!decoded) return;
              if (decoded.indexOf("#EXTM3U") !== -1) {
                if (dataBytes) learnWebCryptoRecipe(algorithm, key, dataBytes);
                handleDecryptedManifest(decoded);
              } else if (looksLikeSubtitleOrSkipJSON(decoded)) {
                extractSubtitlesFromJSON(decoded, location.href);
              }
            } catch (_) {}
          }, () => {});
        }
        return promise;
      };
    } catch (_) {}
  }

  if (origTextDecode) {
    try {
      TextDecoder.prototype.decode = function () {
        const out = origTextDecode.apply(this, arguments);
        if (typeof out === "string" && out.length >= 20 && out.length <= 300000) {
          if (out.indexOf("#EXTM3U") !== -1) {
            handleDecryptedManifest(out);
          } else if (looksLikeSubtitleOrSkipJSON(out)) {
            extractSubtitlesFromJSON(out, location.href);
          }
        }
        return out;
      };
    } catch (_) {}
  }

  if (origJSONParse) {
    try {
      JSON.parse = function (text, reviver) {
        const res = origJSONParse.apply(JSON, arguments);
        if (!inJsonScan && typeof text === "string" && looksLikeSubtitleOrSkipJSON(text)) {
          inJsonScan = true;
          try {
            extractSubtitlesFromParsedObj(res, location.href);
          } finally {
            inJsonScan = false;
          }
        }
        return res;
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
              // Capture source URL synchronously before async Blob.text() resolves!
              const capturedBase = (activeDecryptSourceUrl && Date.now() - activeDecryptSourceAt < 2500)
                ? activeDecryptSourceUrl
                : (lastEncryptedManifestUrl || lastMediaRequestUrl || "");
              obj.text().then((txt) => {
                if (txt && txt.indexOf("#EXTM3U") !== -1) {
                  handleDecryptedManifest(txt, capturedBase);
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
    const isAudioUrl = matchesUrlSet(masterAudioUrls, abs) || looksAudioOnlyURL(abs);
    if (matchesUrlSet(inFlightPrefetchAudioUrls, abs)) {
      activePrefetchAudioUrl = abs;
      activePrefetchAudioAt = Date.now();
      return;
    }
    if (
      /\.m3u8(\?|$)/i.test(abs) ||
      isAudioUrl ||
      matchesUrlSet(masterVideoUrls, abs)
    ) {
      const now = Date.now();
      activeDecryptSourceUrl = abs;
      activeDecryptSourceAt = now;
      if (isAudioUrl) {
        activeDecryptAudioUrl = abs;
        activeDecryptAudioAt = now;
      } else {
        activeDecryptVideoUrl = abs;
        activeDecryptVideoAt = now;
      }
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
          const val = respDesc.get.call(this);
          try {
            const url = this.responseURL || this.__scUrl || "";
            notePlaylistResponseRead(url);
            if (url && !matchesUrlSet(inFlightPrefetchAudioUrls, url) && (/\.m3u8(\?|$)/i.test(url) || matchesUrlSet(masterAudioUrls, url) || matchesUrlSet(masterVideoUrls, url))) {
              if (typeof val === "string" && val.length > 0 && val.length <= 300000 && val.indexOf("#EXTM3U") === -1) {
                const enc = typeof TextEncoder !== "undefined" ? new TextEncoder().encode(val) : null;
                if (enc) recordEncryptedPayload(url, enc, val);
              } else {
                const bytes = toUint8(val);
                if (bytes && bytes.length > 0 && bytes.length <= 300000) {
                  const dec = decodeUtf8Bytes(bytes);
                  if (!dec || dec.indexOf("#EXTM3U") === -1) recordEncryptedPayload(url, bytes, dec);
                }
              }
            }
          } catch (_) {}
          return val;
        }
      });
    }
    const respTextDesc = Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, "responseText");
    if (respTextDesc && respTextDesc.get) {
      Object.defineProperty(XMLHttpRequest.prototype, "responseText", {
        configurable: true,
        enumerable: respTextDesc.enumerable,
        get: function () {
          const val = respTextDesc.get.call(this);
          try {
            const url = this.responseURL || this.__scUrl || "";
            notePlaylistResponseRead(url);
            if (typeof val === "string" && val.length > 0 && val.length <= 300000 && val.indexOf("#EXTM3U") === -1 &&
                (/\.m3u8(\?|$)/i.test(url) || matchesUrlSet(masterAudioUrls, url) || matchesUrlSet(masterVideoUrls, url)) &&
                !matchesUrlSet(inFlightPrefetchAudioUrls, url)) {
              const enc = typeof TextEncoder !== "undefined" ? new TextEncoder().encode(val) : null;
              if (enc) recordEncryptedPayload(url, enc, val);
            }
          } catch (_) {}
          return val;
        }
      });
    }
  } catch (_) {}

  // -------------------------------------------------------
  // Network Hooks: fetch + XHR + PerformanceObserver
  // -------------------------------------------------------
  if (origFetch) {
    ourFetchWrapper = function (input, init) {
      const reqUrl = typeof input === "string" ? input : (input && input.url) || "";
      const reqMethod = String((init && init.method) || (input && typeof input === "object" && input.method) || "GET").toUpperCase();
      const isProbeMethod = reqMethod === "HEAD" || reqMethod === "OPTIONS";
      const absReq = toAbsURL(reqUrl);
      const isOwnPrefetchReq = absReq ? matchesUrlSet(inFlightPrefetchAudioUrls, absReq) : false;
      if (absReq && !isOwnPrefetchReq && !isProbeMethod && (/\.m3u8(\?|$)/i.test(absReq) || matchesUrlSet(masterAudioUrls, absReq) || matchesUrlSet(masterVideoUrls, absReq))) {
        lastMediaRequestUrl = absReq;
        const canonReq = canonicalMediaUrl(absReq);
        if (canonReq) seenNetworkPlaylistUrls.add(canonReq);
      }
      const p = origFetch(input, init).then((resp) => {
        try {
          const finalUrl = resp.url || reqUrl;
          const isOwnPrefetch = matchesUrlSet(inFlightPrefetchAudioUrls, finalUrl);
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
                    if (!isOwnPrefetch && typeof val === "string" && val.length > 0 && val.length <= 300000 && val.indexOf("#EXTM3U") === -1) {
                      const enc = typeof TextEncoder !== "undefined" ? new TextEncoder().encode(val) : null;
                      if (enc) recordEncryptedPayload(finalUrl, enc, val);
                    }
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
                    if (!isOwnPrefetch) {
                      const bytes = toUint8(val);
                      if (bytes && bytes.length > 0 && bytes.length <= 300000) {
                        const dec = decodeUtf8Bytes(bytes);
                        if (!dec || dec.indexOf("#EXTM3U") === -1) recordEncryptedPayload(finalUrl, bytes, dec);
                      }
                    }
                    return val;
                  });
                };
              }
            } catch (_) {}
          }

          if (isLikelyPlaylistURL && !isProbeMethod) {
            const canonFinal = canonicalMediaUrl(finalUrl);
            if (canonFinal && !isOwnPrefetch) seenNetworkPlaylistUrls.add(canonFinal);
            const cl = parseInt((resp.headers && resp.headers.get("content-length")) || "0", 10);
            if (!cl || cl <= MAX_PLAYLIST_TEXT_BYTES) {
              const cloned = resp.clone();
              const readPlaylistBody = typeof cloned.arrayBuffer === "function"
                ? cloned.arrayBuffer().then((buf) => {
                    const bytes = new Uint8Array(buf);
                    return { bytes, text: decodeUtf8Bytes(bytes) };
                  })
                : cloned.text().then((text) => ({
                    bytes: typeof TextEncoder !== "undefined" ? new TextEncoder().encode(text || "") : null,
                    text: text || ""
                  }));
              readPlaylistBody.then(({ bytes, text }) => {
                if (bytes && bytes.length > MAX_PLAYLIST_TEXT_BYTES) return;
                if (text && text.length > MAX_PLAYLIST_TEXT_BYTES) return;
                const parsed = text ? parseM3U8(text, finalUrl) : null;
                if (parsed) {
                  plaintextManifestUrls.add(canonicalMediaUrl(finalUrl));
                  if (parsed.isMedia && (parsed.isAudioOnly || looksAudioOnlyURL(finalUrl))) {
                    emitDecryptedAudio(finalUrl, text, { prefetched: isOwnPrefetch, decrypted: false, plaintextDirect: true });
                  } else if (!isOwnPrefetch) {
                    const shouldInline = shouldInlineVODManifest(finalUrl, text, parsed);
                    reportCandidate(finalUrl, {
                      contentType: "application/x-mpegurl",
                      source: "fetch",
                      inlineManifest: shouldInline ? text : "",
                      ...parsed
                    });
                    if (parsed.isMaster && parsed.masterVariants && parsed.masterVariants.length >= 2) {
                      registerQualityVariantGroup(parsed.masterVariants, finalUrl, true);
                    }
                  }
                } else if (!isOwnPrefetch) {
                  // Non-#EXTM3U body (often client-side encrypted manifest) -> remember raw bytes & base URL and demote raw URL
                  if (bytes && bytes.length > 0) recordEncryptedPayload(finalUrl, bytes, text);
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
            if (!cl || cl <= MAX_PLAYLIST_TEXT_BYTES) {
              resp.clone().text().then((text) => {
                if (!text || text.length > MAX_PLAYLIST_TEXT_BYTES) return;
                const trimmed = text.trimStart();
                if (trimmed.startsWith("#EXTM3U")) {
                  const canonSniff = canonicalMediaUrl(finalUrl);
                  if (canonSniff && !isOwnPrefetch) seenNetworkPlaylistUrls.add(canonSniff);
                  const parsed = parseM3U8(text, finalUrl);
                  if (parsed) {
                    plaintextManifestUrls.add(canonicalMediaUrl(finalUrl));
                    if (parsed.isMedia && (parsed.isAudioOnly || looksAudioOnlyURL(finalUrl))) {
                      emitDecryptedAudio(finalUrl, text, { prefetched: isOwnPrefetch, decrypted: false, plaintextDirect: true });
                    } else if (!isOwnPrefetch) {
                      const shouldInline = shouldInlineVODManifest(finalUrl, text, parsed);
                      reportCandidate(finalUrl, {
                        contentType: "application/x-mpegurl",
                        source: "fetch_sniff",
                        inlineManifest: shouldInline ? text : "",
                        ...parsed
                      });
                    }
                  }
                } else if (text.length <= 250000 && (trimmed.startsWith("WEBVTT") || trimmed.startsWith("[Script Info]"))) {
                  reportSubtitle(finalUrl, "", "", "fetch", text);
                } else if (text.length <= 250000) {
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
    window.fetch = ourFetchWrapper;
  }

  ourXHROpen = function (method, url) {
    this.__scUrl = typeof url === "string" ? url : "";
    this.__scMethod = String(method || "GET").toUpperCase();
    const isProbeMethod = this.__scMethod === "HEAD" || this.__scMethod === "OPTIONS";
    const abs = toAbsURL(this.__scUrl);
    if (abs && !isProbeMethod && !matchesUrlSet(inFlightPrefetchAudioUrls, abs) && (/\.m3u8(\?|$)/i.test(abs) || matchesUrlSet(masterAudioUrls, abs) || matchesUrlSet(masterVideoUrls, abs))) {
      lastMediaRequestUrl = abs;
      const canonAbs = canonicalMediaUrl(abs);
      if (canonAbs) seenNetworkPlaylistUrls.add(canonAbs);
    }
    return origXHROpen.apply(this, arguments);
  };
  XMLHttpRequest.prototype.open = ourXHROpen;

  ourXHRSend = function () {
    this.addEventListener("load", function () {
      try {
        const finalUrl = this.responseURL || this.__scUrl || "";
        const isOwnPrefetch = matchesUrlSet(inFlightPrefetchAudioUrls, finalUrl);
        const ct = this.getResponseHeader("content-type") || "";
        const lower = finalUrl.toLowerCase();
        const canReadText = !this.responseType || this.responseType === "text";
        let respText = canReadText && typeof this.responseText === "string" ? this.responseText : "";
        let respBytes = null;
        // Mobile Safari / hls.js frequently loads plaintext .m3u8 via responseType="arraybuffer";
        // decode via origTextDecode before assuming the manifest is encrypted!
        if (!respText && this.responseType === "arraybuffer" && this.response instanceof ArrayBuffer && this.response.byteLength > 0 && this.response.byteLength <= MAX_PLAYLIST_TEXT_BYTES) {
          respBytes = new Uint8Array(this.response).slice();
          respText = decodeUtf8Bytes(respBytes);
        }
        const isProbeMethod = this.__scMethod === "HEAD" || this.__scMethod === "OPTIONS";
        const isKnownChildPlaylist = matchesUrlSet(masterAudioUrls, finalUrl) || matchesUrlSet(masterVideoUrls, finalUrl);
        if (!isProbeMethod && (lower.includes(".m3u8") || ct.toLowerCase().includes("mpegurl") || isKnownChildPlaylist)) {
          const canonXhr = canonicalMediaUrl(finalUrl);
          if (canonXhr && !isOwnPrefetch) seenNetworkPlaylistUrls.add(canonXhr);
          const parsed = respText ? parseM3U8(respText, finalUrl) : null;
          if (parsed) {
            plaintextManifestUrls.add(canonicalMediaUrl(finalUrl));
            if (parsed.isMedia && (parsed.isAudioOnly || looksAudioOnlyURL(finalUrl))) {
              emitDecryptedAudio(finalUrl, respText, { prefetched: isOwnPrefetch, decrypted: false, plaintextDirect: true });
            } else if (!isOwnPrefetch) {
              const shouldInline = shouldInlineVODManifest(finalUrl, respText, parsed);
              reportCandidate(finalUrl, {
                contentType: "application/x-mpegurl",
                source: "xhr",
                inlineManifest: shouldInline ? respText : "",
                ...parsed
              });
              if (parsed.isMaster && parsed.masterVariants && parsed.masterVariants.length >= 2) {
                registerQualityVariantGroup(parsed.masterVariants, finalUrl, true);
              }
            }
          } else if (!isOwnPrefetch) {
            const rawBytes = respBytes || (respText && typeof TextEncoder !== "undefined" ? new TextEncoder().encode(respText) : null);
            if (rawBytes && rawBytes.length > 0) recordEncryptedPayload(finalUrl, rawBytes, respText);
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
        } else if (respText.length > 0 && respText.length <= MAX_PLAYLIST_TEXT_BYTES) {
          const trimmed = respText.trimStart();
          if (trimmed.startsWith("#EXTM3U")) {
            const canonXhrSniff = canonicalMediaUrl(finalUrl);
            if (canonXhrSniff && !isOwnPrefetch) seenNetworkPlaylistUrls.add(canonXhrSniff);
            const parsed = parseM3U8(respText, finalUrl);
            if (parsed) {
              plaintextManifestUrls.add(canonicalMediaUrl(finalUrl));
              if (parsed.isMedia && (parsed.isAudioOnly || looksAudioOnlyURL(finalUrl))) {
                emitDecryptedAudio(finalUrl, respText, { prefetched: isOwnPrefetch, decrypted: false, plaintextDirect: true });
              } else if (!isOwnPrefetch) {
                const shouldInline = shouldInlineVODManifest(finalUrl, respText, parsed);
                reportCandidate(finalUrl, {
                  contentType: "application/x-mpegurl",
                  source: "xhr_sniff",
                  inlineManifest: shouldInline ? respText : "",
                  ...parsed
                });
              }
            }
          } else if (respText.length < 300000 && (trimmed.startsWith("WEBVTT") || trimmed.startsWith("[Script Info]"))) {
            reportSubtitle(finalUrl, "", "", "xhr", respText);
          } else if (respText.length < 300000 && (ct.toLowerCase().includes("json") || trimmed.startsWith("{") || trimmed.startsWith("["))) {
            extractSubtitlesFromJSON(respText, finalUrl);
          }
        }
      } catch (_) {}
    });
    return origXHRSend.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = ourXHRSend;

  if (origTrackSrcDesc && origTrackSrcDesc.set) {
    try {
      Object.defineProperty(HTMLTrackElement.prototype, "src", {
        configurable: true,
        enumerable: origTrackSrcDesc.enumerable,
        get: origTrackSrcDesc.get,
        set: function (val) {
          const el = this;
          const out = origTrackSrcDesc.set.call(el, val);
          if (typeof val === "string" && val.trim()) {
            Promise.resolve().then(() => {
              try {
                const kind = (el.kind || "").toLowerCase();
                if (kind === "chapters") {
                  reportChapterTrack(val);
                } else if (!kind || kind === "subtitles" || kind === "captions") {
                  reportSubtitle(val, el.label || "", el.srclang || "", "dom_track");
                }
              } catch (_) {}
            });
          }
          return out;
        }
      });
    } catch (_) {}
  }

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
    // Report only actual decoded media dimensions (never CSS rect size, which mislabels mobile 1080p/4K videos as 480p!)
    const width = v.videoWidth || 0;
    const height = v.videoHeight || 0;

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
      const isCurrentMedia = !v.currentSrc || u === v.currentSrc;
      reportCandidate(u, {
        fromVideoElement: true,
        source: "dom_video",
        duration: isCurrentMedia ? duration : 0,
        width: isCurrentMedia ? width : 0,
        height: isCurrentMedia ? height : 0,
        isPlaying: isCurrentMedia ? isPlaying : false,
        isMuted: !!v.muted || v.volume === 0,
        isLoop: !!v.loop,
        visibleArea,
        inAdContainer
      });
    }

    v.querySelectorAll("track[src]").forEach((t) => {
      const kind = (t.kind || "").toLowerCase();
      if (kind === "chapters") {
        reportChapterTrack(t.src);
      } else if (!kind || kind === "subtitles" || kind === "captions") {
        reportSubtitle(t.src, t.label || "", t.srclang || "", "dom_track");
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
  document.addEventListener("resize", (e) => {
    if (e.target && e.target.tagName === "VIDEO") inspectVideoElement(e.target);
  }, true);

  document.addEventListener("DOMContentLoaded", () => {
    scanDOMVideos(true);
    scanPerformanceResources();
    if (isCrossOriginSubframe) {
      setTimeout(() => removeClickjackOverlays(), 800);
      setTimeout(() => removeClickjackOverlays(), 2500);
    }
  });
  setInterval(() => scanDOMVideos(false), 6000);
})();
