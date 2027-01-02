import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { webcrypto } from "node:crypto";
import zlib from "node:zlib";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const RESOURCES_DIR = path.resolve(__dirname, "../Resources");

function loadBackgroundHarness({ nativeHandler = null } = {}) {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "background.js"), "utf8");
  const listeners = {
    onMessage: [],
    onRemoved: [],
    onUpdated: [],
  };
  const storageData = {};
  const sentTabMessages = [];
  const nativeMessages = [];

  const browser = {
    storage: {
      local: {
        async get(keys) {
          if (Array.isArray(keys)) {
            const out = {};
            for (const k of keys) out[k] = storageData[k];
            return out;
          }
          return { [keys]: storageData[keys] };
        },
        async set(obj) {
          Object.assign(storageData, obj);
        },
      },
    },
    declarativeNetRequest: {
      async getDynamicRules() { return []; },
      async updateDynamicRules() {},
    },
    action: {
      setBadgeText() {},
      setBadgeBackgroundColor() {},
    },
    tabs: {
      onRemoved: { addListener(fn) { listeners.onRemoved.push(fn); } },
      onUpdated: { addListener(fn) { listeners.onUpdated.push(fn); } },
      async sendMessage(tabId, payload) { sentTabMessages.push({ tabId, payload }); },
    },
    runtime: {
      onMessage: { addListener(fn) { listeners.onMessage.push(fn); } },
      onInstalled: { addListener() {} },
      onStartup: { addListener() {} },
      async sendNativeMessage(appId, msg) {
        nativeMessages.push({ appId, msg });
        if (nativeHandler) return await nativeHandler(appId, msg);
        return { ok: true, devices: [] };
      },
    },
    alarms: {
      create() {},
      onAlarm: { addListener() {} },
    },
  };

  const sandbox = {
    browser,
    URL,
    URLSearchParams,
    Map,
    Set,
    Date,
    Math,
    Promise,
    setTimeout: () => 0,
    clearTimeout: () => {},
    console,
    fetch: async () => ({ ok: false, text: async () => "" }),
  };

  vm.runInNewContext(src, sandbox, { filename: "background.js" });

  async function send(msg, sender = { tab: { id: 1 }, frameId: 0 }) {
    for (const fn of listeners.onMessage) {
      const res = fn(msg, sender);
      if (res !== undefined) return await res;
    }
    return undefined;
  }

  function triggerTabUpdated(tabId, changeInfo, tab = {}) {
    for (const fn of listeners.onUpdated) {
      fn(tabId, changeInfo, tab);
    }
  }

  return { send, sentTabMessages, nativeMessages, storageData, triggerTabUpdated };
}

function loadDetectorHarness({ href = "https://player.example/e/episode-2", fetchImpl = null, cryptoObj = null } = {}) {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "detector_main.js"), "utf8");
  const emitted = [];

  class FakeXHR {
    constructor() {
      this._listeners = new Map();
      this.readyState = 0;
      this.status = 0;
      this.responseType = "";
      this.responseText = "";
      this.response = null;
      this._headers = {};
    }
    open(method, url) {
      this._method = method;
      this._url = url;
    }
    addEventListener(type, fn) {
      if (!this._listeners.has(type)) this._listeners.set(type, []);
      this._listeners.get(type).push(fn);
    }
    getResponseHeader(name) {
      return this._headers[String(name).toLowerCase()] || null;
    }
    send() {}
    _complete({ status = 200, responseType = "", response = null, responseText = "", headers = {} }) {
      this.readyState = 4;
      this.status = status;
      this.responseType = responseType;
      this.response = response;
      this.responseText = responseText;
      this._headers = Object.fromEntries(Object.entries(headers).map(([k, v]) => [k.toLowerCase(), v]));
      for (const fn of this._listeners.get("load") || []) fn.call(this);
      if (typeof this.onload === "function") this.onload();
    }
  }

  function FakeHTMLMediaElement() {}
  Object.defineProperty(FakeHTMLMediaElement.prototype, "src", {
    configurable: true,
    get() { return this._src || ""; },
    set(v) { this._src = v; },
  });
  function FakeHTMLVideoElement() {}
  FakeHTMLVideoElement.prototype = Object.create(FakeHTMLMediaElement.prototype);
  FakeHTMLVideoElement.prototype.querySelectorAll = function () { return []; };
  function FakeHTMLSourceElement() {}
  Object.defineProperty(FakeHTMLSourceElement.prototype, "src", {
    configurable: true,
    get() { return this._src || ""; },
    set(v) { this._src = v; },
  });
  function FakeHTMLTrackElement() {}
  Object.defineProperty(FakeHTMLTrackElement.prototype, "src", {
    configurable: true,
    get() { return this._src || ""; },
    set(v) { this._src = v; },
  });
  function FakeElement() {}
  FakeElement.prototype.setAttribute = function () {};

  const locationObj = new URL(href);
  const windowListeners = new Map();
  const windowObj = {
    location: locationObj,
    top: null,
    addEventListener(type, fn) {
      if (!windowListeners.has(type)) windowListeners.set(type, []);
      windowListeners.get(type).push(fn);
    },
    dispatchEvent(ev) {
      if (ev && ev.type === "safaricast:candidate:v1") {
        emitted.push(ev.detail);
      }
      if (ev && ev.type && windowListeners.has(ev.type)) {
        for (const fn of windowListeners.get(ev.type)) fn(ev);
      }
    },
    CustomEvent: class CustomEvent {
      constructor(type, init = {}) {
        this.type = type;
        this.detail = init.detail;
      }
    },
    XMLHttpRequest: FakeXHR,
    fetch: fetchImpl || (async () => ({
      ok: true,
      headers: { get: () => "text/plain" },
      clone() { return this; },
      text: async () => "",
    })),
    crypto: cryptoObj || undefined,
    atob: (s) => Buffer.from(s, "base64").toString("binary"),
    btoa: (s) => Buffer.from(s, "binary").toString("base64"),
    Blob,
    URL: {
      createObjectURL: () => "blob:https://player.example/fake",
      revokeObjectURL: () => {},
    },
    TextDecoder,
    JSON: { parse: (...args) => JSON.parse(...args), stringify: (...args) => JSON.stringify(...args) },
    MediaSource: undefined,
    HTMLMediaElement: FakeHTMLMediaElement,
    HTMLVideoElement: FakeHTMLVideoElement,
    HTMLSourceElement: FakeHTMLSourceElement,
    HTMLTrackElement: FakeHTMLTrackElement,
    Element: FakeElement,
    MutationObserver: class { observe() {} disconnect() {} },
    PerformanceObserver: undefined,
    performance: { getEntriesByType: () => [] },
    document: {
      querySelectorAll: () => [],
      addEventListener() {},
      documentElement: {},
      readyState: "complete",
    },
    setTimeout: () => 0,
    setInterval: () => 0,
    clearTimeout: () => {},
    clearInterval: () => {},
  };
  windowObj.top = windowObj;
  windowObj.window = windowObj;
  windowObj.self = windowObj;
  windowObj.globalThis = windowObj;

  const sandbox = {
    ...windowObj,
    URL,
    URLSearchParams,
    Uint8Array,
    ArrayBuffer,
    TextEncoder,
    TextDecoder,
    CustomEvent: windowObj.CustomEvent,
    console,
  };
  // Preserve createObjectURL stub on URL inside detector
  sandbox.URL = Object.assign(function FakeURL(...args) { return new URL(...args); }, {
    createObjectURL: () => "blob:https://player.example/fake",
    revokeObjectURL: () => {},
  });
  sandbox.window.URL = sandbox.URL;

  vm.runInNewContext(src, sandbox, { filename: "detector_main.js" });
  return { sandbox, emitted };
}

test("background.js: English subtitles always beat Chinese & bilingual tracks, and unknown tracks stay 'und'", async () => {
  const { send } = loadBackgroundHarness();
  const sender = { tab: { id: 1 }, frameId: 2 };

  await send({
    type: "VIDEO_CANDIDATE",
    candidate: {
      url: "https://fetch8.flixcloud.cc/_v8/token/video.m3u8",
      contentType: "application/x-mpegURL",
      duration: 1455,
      height: 1080,
      frameUrl: "https://flixcloud.cc/e/ep2",
    },
  }, sender);

  const subs = [
    { url: "https://cdn.example/subs/zh_CN.vtt", label: "Chinese (Simplified)", language: "zh_CN", source: "json" },
    { url: "https://cdn.example/subs/bi.vtt", label: "Chinese & English", language: "en", source: "json" },
    { url: "https://cdn.example/subs/opaque123.vtt", label: "", language: "", source: "xhr" },
    { url: "https://cdn.example/subs/en_full.vtt", label: "English", language: "en", source: "json" },
  ];
  for (const subtitle of subs) {
    await send({ type: "SUBTITLE_CANDIDATE", subtitle }, sender);
  }

  const res = await send({ type: "GET_OVERLAY_STATE", tabId: 1 });
  assert.equal(res.subtitles[0].url, "https://cdn.example/subs/en_full.vtt");
  assert.equal(res.subtitles[0].language, "en");

  const opaque = res.subtitles.find((s) => s.url.includes("opaque123"));
  assert.ok(opaque, "Opaque subtitle track must be kept");
  assert.equal(opaque.language, "und", "Opaque subtitle without language must NEVER default to 'en'");
  assert.notEqual(opaque.label, "Spanish", "Empty label must not fall back to Spanish");
});

test("background.js: played audio manifest beats prefetched manifest and iframe unload prunes stale tracks", async () => {
  const { send } = loadBackgroundHarness();
  const senderFrameA = { tab: { id: 1 }, frameId: 10 };
  const senderFrameB = { tab: { id: 1 }, frameId: 20 };

  await send({
    type: "VIDEO_CANDIDATE",
    candidate: {
      url: "https://fetch8.flixcloud.cc/_v8/tok/video.m3u8",
      contentType: "application/x-mpegURL",
      duration: 1455,
      height: 1080,
      frameUrl: "https://flixcloud.cc/e/sub",
    },
  }, senderFrameA);

  // Actively played Japanese audio manifest arrives first
  await send({
    type: "AUDIO_MANIFEST",
    audio: {
      url: "https://fetch8.flixcloud.cc/_v8/tok/jp.m3u8",
      baseUrl: "https://fetch8.flixcloud.cc/_v8/tok/jp.m3u8",
      audioManifest: "#EXTM3U\n#EXTINF:6.0,\njp_0.ts\n",
      prefetched: false,
      observedAt: 1000,
      frameUrl: "https://flixcloud.cc/e/sub",
    },
  }, senderFrameA);

  // Background prefetch of same key must NOT overwrite actively played manifest
  await send({
    type: "AUDIO_MANIFEST",
    audio: {
      url: "https://fetch8.flixcloud.cc/_v8/tok/jp.m3u8",
      baseUrl: "https://fetch8.flixcloud.cc/_v8/tok/jp.m3u8",
      audioManifest: "#EXTM3U\n#EXTINF:6.0,\nprefetched_overwrite.ts\n",
      prefetched: true,
      observedAt: 2000,
      frameUrl: "https://flixcloud.cc/e/sub",
    },
  }, senderFrameA);

  await send({
    type: "AUDIO_TRACK_REF",
    audioRef: {
      url: "https://fetch8.flixcloud.cc/_v8/tok/jp.m3u8",
      label: "Japanese",
      language: "ja",
      isDefault: true,
      frameUrl: "https://flixcloud.cc/e/sub",
    },
  }, senderFrameA);

  await send({
    type: "AUDIO_TRACK_REF",
    audioRef: {
      url: "https://fetch8.flixcloud.cc/_v8/tok/en.m3u8",
      label: "English",
      language: "en",
      isDefault: false,
      frameUrl: "https://flixcloud.cc/e/sub",
    },
  }, senderFrameA);

  // A different iframe (frameB) tracks must NOT be grafted onto frameA's video
  await send({
    type: "AUDIO_TRACK_REF",
    audioRef: {
      url: "https://other.cdn/stale_dub.m3u8",
      label: "Stale Other Frame Dub",
      language: "es",
      isDefault: false,
      frameUrl: "https://other.host/e/dub",
    },
  }, senderFrameB);

  const res = await send({ type: "GET_OVERLAY_STATE", tabId: 1 });
  assert.ok(res.topStream, "Expected top stream");
  const jpTrack = (res.topStream.audioTracks || []).find((t) => t.url.includes("jp.m3u8"));
  assert.ok(jpTrack, "Expected Japanese audio track");
  assert.ok((jpTrack.inlineManifest || "").includes("jp_0.ts"), "Played audio manifest must not be overwritten by prefetch");
  const urls = (res.topStream.audioTracks || []).map((t) => t.url);
  assert.equal(urls.length, 2, "Both Japanese and English audio tracks must be attached");
  assert.ok(!urls.some((u) => u.includes("stale_dub")), "Cross-frame audio tracks must never be grafted");

  // Unloading frameA must prune its audio & video entries cleanly
  await send({ type: "FRAME_UNLOAD", frameUrl: "https://flixcloud.cc/e/sub" }, senderFrameA);
  const afterUnload = await send({ type: "GET_OVERLAY_STATE", tabId: 1 });
  assert.equal(afterUnload.topStream, null);
});

test("detector_main.js: iPhone Safari XHR arraybuffer plaintext HLS is NOT falsely flagged as encrypted", () => {
  const { sandbox, emitted } = loadDetectorHarness();
  const xhr = new sandbox.XMLHttpRequest();
  xhr.open("GET", "https://fetch8.flixcloud.cc/_v8/7rspih/master.m3u8");
  xhr.send();

  const masterText = [
    "#EXTM3U",
    '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Japanese",LANGUAGE="ja",DEFAULT=YES,URI="https://fetch8.flixcloud.cc/_v8/7rspih/ja.m3u8"',
    '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=NO,URI="https://fetch8.flixcloud.cc/_v8/7rspih/en.m3u8"',
    '#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1920x1080,AUDIO="aud"',
    "https://fetch8.flixcloud.cc/_v8/7rspih/video.m3u8",
  ].join("\n");
  const buf = new TextEncoder().encode(masterText).buffer;

  xhr._complete({
    status: 200,
    responseType: "arraybuffer",
    response: buf,
    headers: { "content-type": "application/vnd.apple.mpegurl" },
  });

  const videoEvt = emitted.find((e) => e.kind === "video" && e.url.includes("master.m3u8"));
  assert.ok(videoEvt, "Plaintext arraybuffer master.m3u8 must emit a video candidate");
  assert.equal(videoEvt.isEncryptedManifest, false, "iPhone arraybuffer plaintext HLS must NEVER set isEncryptedManifest=true");

  const audioRefs = emitted.filter((e) => e.kind === "audio_track_ref");
  assert.equal(audioRefs.length, 2, "Both Japanese and English audio refs must be emitted from arraybuffer HLS master");
  assert.deepEqual(
    audioRefs.map((a) => a.language).sort(),
    ["en", "ja"]
  );
});

test("detector_main.js: generic player JSON skip timestamps extract OP/ED while filtering short generic intros and prologues", () => {
  const { sandbox, emitted } = loadDetectorHarness();
  const payload = JSON.stringify({
    intro: { start: 85, end: 173 },
    outro: { start: 1320, end: 1410 },
    chapters: [
      { title: "Prologue", start: 0, end: 85 },
      { title: "Intro", start: 0, end: 12 },
      { title: "Recap", start: 15, end: 65 },
    ],
  });

  const xhr = new sandbox.XMLHttpRequest();
  xhr.open("GET", "https://player.example/api/episode-sources");
  xhr.send();
  xhr._complete({
    status: 200,
    responseText: payload,
    headers: { "content-type": "application/json" },
  });

  const skipEvt = emitted.find((e) => e.kind === "skip_segments");
  assert.ok(skipEvt, "Generic skip JSON payload must emit skip_segments");
  const byKind = new Map(skipEvt.segments.map((s) => [s.kind, s]));
  assert.equal(byKind.get("opening")?.start, 85);
  assert.equal(byKind.get("opening")?.end, 173);
  assert.equal(byKind.get("ending")?.start, 1320);
  assert.equal(byKind.get("ending")?.end, 1410);
  assert.equal(byKind.get("recap")?.start, 15);
  assert.equal(byKind.get("recap")?.end, 65);
  assert.ok(!skipEvt.segments.some((s) => s.title === "Prologue"), "Prologue must never be emitted as skippable");
  assert.ok(!skipEvt.segments.some((s) => s.start === 0 && s.end === 12), "Short generic 'Intro' (<35s) must be ignored");
});

async function flushMicrotasks(rounds = 12) {
  for (let i = 0; i < rounds; i++) {
    await new Promise((r) => setImmediate(r));
  }
}

async function relayEmittedToBackground(emitted, send, sender, frameUrl) {
  for (const detail of emitted) {
    if (detail.kind === "video") {
      await send({ type: "VIDEO_CANDIDATE", candidate: { ...detail, frameUrl, referer: frameUrl } }, sender);
    } else if (detail.kind === "decrypted_audio") {
      await send({
        type: "AUDIO_MANIFEST",
        audio: {
          url: detail.url,
          baseUrl: detail.baseUrl,
          audioManifest: detail.audioManifest,
          duration: detail.duration || 0,
          prefetched: !!detail.prefetched,
          decrypted: !!detail.decrypted,
          observedAt: detail.observedAt || Date.now(),
          frameUrl,
        },
      }, sender);
    } else if (detail.kind === "audio_track_ref") {
      await send({ type: "AUDIO_TRACK_REF", audioRef: { ...detail, frameUrl } }, sender);
    } else if (detail.kind === "encrypted_audio_ref") {
      await send({ type: "ENCRYPTED_AUDIO_REF", url: detail.url, frameUrl }, sender);
    } else if (detail.kind === "subtitle") {
      await send({ type: "SUBTITLE_CANDIDATE", subtitle: { ...detail, frameUrl } }, sender);
    }
  }
}

test("detector_main.js + background.js: WebCrypto-encrypted HLS automatically decrypts alternate audio track while guarding undecryptable tracks", async () => {
  const key = await webcrypto.subtle.generateKey({ name: "AES-GCM", length: 128 }, true, ["encrypt", "decrypt"]);
  const encryptWithPrependedIV = async (plaintext, ivSeed) => {
    const iv = new Uint8Array(12).fill(ivSeed);
    const ct = new Uint8Array(await webcrypto.subtle.encrypt({ name: "AES-GCM", iv }, key, new TextEncoder().encode(plaintext)));
    const combined = new Uint8Array(12 + ct.length);
    combined.set(iv, 0);
    combined.set(ct, 12);
    return combined;
  };

  const base = "https://cdn.example/_v8/opaquePathToken1234567890abcd";
  const masterPlain = [
    "#EXTM3U",
    `#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Native",LANGUAGE="jpn",DEFAULT=YES,URI="audio/native.m3u8"`,
    `#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="eng",DEFAULT=NO,URI="audio/english.m3u8"`,
    `#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Broken",LANGUAGE="fra",DEFAULT=NO,URI="audio/broken.m3u8"`,
    `#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1920x1080,AUDIO="aud"`,
    "video.m3u8",
  ].join("\n");
  const videoPlain = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nhttps://seg.example/seg-0-f1-v1-a0.webp\n#EXT-X-ENDLIST\n";
  const nativePlain = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nhttps://seg.example/seg-0-f1-v0-a1.webp\n#EXT-X-ENDLIST\n";
  const englishPlain = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nhttps://seg.example/seg-0-f1-v0-a2.webp\n#EXT-X-ENDLIST\n";

  const payloads = new Map([
    [`${base}/master.m3u8`, await encryptWithPrependedIV(masterPlain, 1)],
    [`${base}/video.m3u8`, await encryptWithPrependedIV(videoPlain, 2)],
    [`${base}/audio/native.m3u8`, await encryptWithPrependedIV(nativePlain, 3)],
    [`${base}/audio/english.m3u8`, await encryptWithPrependedIV(englishPlain, 4)],
    [`${base}/audio/broken.m3u8`, new Uint8Array([0xde, 0xad, 0xbe, 0xef, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10])],
  ]);

  const makeResp = (url, bytes) => ({
    ok: true,
    status: 200,
    url,
    headers: { get: (k) => (String(k).toLowerCase() === "content-type" ? "application/octet-stream" : null) },
    clone() { return makeResp(url, bytes); },
    arrayBuffer: async () => bytes.slice().buffer,
    text: async () => new TextDecoder().decode(bytes),
  });

  const cryptoMock = {
    subtle: {
      decrypt: (alg, k, data) => webcrypto.subtle.decrypt(alg, k, data),
    },
  };

  const { sandbox, emitted } = loadDetectorHarness({
    href: "https://embed.example/e/ep2",
    fetchImpl: async (url) => {
      const bytes = payloads.get(String(url));
      assert.ok(bytes, `Unexpected fetch URL: ${url}`);
      return makeResp(String(url), bytes);
    },
    cryptoObj: cryptoMock,
  });

  // Simulate player fetching & decrypting master, video, and ONLY the default audio track (Native)
  async function playerFetchAndDecrypt(url) {
    const resp = await sandbox.window.fetch(url);
    const buf = new Uint8Array(await resp.arrayBuffer());
    const plain = await sandbox.crypto.subtle.decrypt({ name: "AES-GCM", iv: buf.slice(0, 12) }, key, buf.slice(12));
    return new sandbox.TextDecoder().decode(plain);
  }

  await playerFetchAndDecrypt(`${base}/master.m3u8`);
  await playerFetchAndDecrypt(`${base}/video.m3u8`);
  await playerFetchAndDecrypt(`${base}/audio/native.m3u8`);
  await flushMicrotasks();

  const { send } = loadBackgroundHarness();
  const sender = { tab: { id: 1 }, frameId: 5 };
  await relayEmittedToBackground(emitted, send, sender, "https://embed.example/e/ep2");

  const overlay = await send({ type: "GET_OVERLAY_STATE", tabId: 1 });
  assert.ok(overlay.topStream, "Expected top stream");
  assert.ok(overlay.topStream.inlineManifest.includes("seg-0-f1-v1-a0.webp"), "Top stream must carry decrypted video playlist");
  assert.equal(overlay.topStream.audioTracks.length, 2, "Both Native and English audio tracks must be captured (Broken stays blocked)");
  assert.equal(overlay.topStream.audioTracks[0].label, "Native", "Actively played Native track must remain primary (#1)");
  assert.ok(overlay.topStream.audioTracks[0].inlineManifest.includes("seg-0-f1-v0-a1.webp"));
  assert.equal(overlay.topStream.audioTracks[1].label, "English", "Auto-decrypted English track must be attached (#2)");
  assert.ok(overlay.topStream.audioTracks[1].inlineManifest.includes("seg-0-f1-v0-a2.webp"));
});

test("detector_main.js + background.js: closed-IIFE hls.js custom pLoader (pure-JS cipher) captures alternate audio tracks without switching playback", async () => {
  const xorBytes = (input, mask = 0x5a) => {
    const src = typeof input === "string" ? new TextEncoder().encode(input) : input;
    const out = new Uint8Array(src.length);
    for (let i = 0; i < src.length; i++) out[i] = src[i] ^ mask;
    return out;
  };

  const base = "https://cdn.example/_v8/closedIifeToken9876543210xyz";
  const masterPlain = [
    "#EXTM3U",
    `#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Native",LANGUAGE="jpn",DEFAULT=YES,URI="audio/native.m3u8"`,
    `#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="eng",DEFAULT=NO,URI="audio/english.m3u8"`,
    `#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1920x1080,AUDIO="aud"`,
    "video.m3u8",
  ].join("\n");
  const videoPlain = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nhttps://seg.example/seg-0-f1-v1-a0.webp\n#EXT-X-ENDLIST\n";
  const nativePlain = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nhttps://seg.example/seg-0-f1-v0-a1.webp\n#EXT-X-ENDLIST\n";
  const englishPlain = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nhttps://seg.example/seg-0-f1-v0-a2.webp\n#EXT-X-ENDLIST\n";

  const wirePayloads = new Map([
    [`${base}/master.m3u8`, xorBytes(masterPlain)],
    [`${base}/video.m3u8`, xorBytes(videoPlain)],
    [`${base}/audio/native.m3u8`, xorBytes(nativePlain)],
    [`${base}/audio/english.m3u8`, xorBytes(englishPlain)],
  ]);

  const makeResp = (url, bytes) => ({
    ok: true,
    status: 200,
    url,
    headers: { get: () => "application/octet-stream" },
    clone() { return makeResp(url, bytes); },
    arrayBuffer: async () => bytes.slice().buffer,
    text: async () => new TextDecoder().decode(bytes),
  });

  const { sandbox, emitted } = loadDetectorHarness({
    href: "https://embed.example/e/ep2",
    fetchImpl: async (url) => makeResp(String(url), wirePayloads.get(String(url))),
  });

  // Simulate bundled hls.js inside a closed IIFE (zero globals!) merging config via Object.assign
  vm.runInNewContext(`
    (() => {
      class CustomXorPlaylistLoader {
        constructor(config) { this.config = config; }
        load(context, _cfg, callbacks) {
          window.fetch(context.url).then((r) => r.arrayBuffer()).then((buf) => {
            const bytes = new Uint8Array(buf);
            const dec = new Uint8Array(bytes.length);
            for (let i = 0; i < bytes.length; i++) dec[i] = bytes[i] ^ 0x5a;
            const text = new TextDecoder().decode(dec);
            callbacks.onSuccess({ url: context.url, data: text }, {}, context, null);
          });
        }
        destroy() {}
      }
      const defaultConfig = { enableWorker: true, maxBufferLength: 30, loader: function DefaultLoader() {} };
      const hlsConfig = Object.assign({}, defaultConfig, { pLoader: CustomXorPlaylistLoader });
      const loader = new hlsConfig.pLoader(hlsConfig);
      // Player only loads master, video, and default Native audio (never English!)
      const noop = { onSuccess() {}, onError() {}, onTimeout() {} };
      loader.load({ url: "${base}/master.m3u8", type: "manifest" }, {}, {
        onSuccess() {
          loader.load({ url: "${base}/video.m3u8", type: "level" }, {}, noop);
          loader.load({ url: "${base}/audio/native.m3u8", type: "audioTrack" }, {}, noop);
        },
        onError() {},
        onTimeout() {},
      });
    })();
  `, sandbox);

  await flushMicrotasks(20);

  const { send } = loadBackgroundHarness();
  const sender = { tab: { id: 1 }, frameId: 7 };
  await relayEmittedToBackground(emitted, send, sender, "https://embed.example/e/ep2");

  const overlay = await send({ type: "GET_OVERLAY_STATE", tabId: 1 });
  assert.ok(overlay.topStream, "Expected top stream");
  assert.equal(overlay.topStream.audioTracks.length, 2, "pLoader must capture both Native and English audio tracks");
  assert.equal(overlay.topStream.audioTracks[0].label, "Native");
  assert.ok(overlay.topStream.audioTracks[0].inlineManifest.includes("seg-0-f1-v0-a1.webp"));
  assert.equal(overlay.topStream.audioTracks[1].label, "English");
  assert.ok(overlay.topStream.audioTracks[1].inlineManifest.includes("seg-0-f1-v0-a2.webp"));
});

test("detector_main.js: page-overridden window.fetch decryption shim captures encrypted alternate audio track", async () => {
  const base = "https://cdn.example/_v8/fetchShimToken1122334455667788";
  const masterPlain = [
    "#EXTM3U",
    `#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Native",LANGUAGE="jpn",DEFAULT=YES,URI="audio/native.m3u8"`,
    `#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="eng",DEFAULT=NO,URI="audio/english.m3u8"`,
    `#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1920x1080,AUDIO="aud"`,
    "video.m3u8",
  ].join("\n");
  const englishPlain = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nhttps://seg.example/en-seg-0.ts\n#EXT-X-ENDLIST\n";

  // Raw wire fetch returns obfuscated ciphertext
  const { sandbox, emitted } = loadDetectorHarness({
    href: "https://embed.example/e/ep2",
    fetchImpl: async (url) => ({
      ok: true,
      status: 200,
      url: String(url),
      headers: { get: () => "application/octet-stream" },
      clone() { return this; },
      arrayBuffer: async () => new TextEncoder().encode("ENCRYPTED_BLOB_PAYLOAD").buffer,
      text: async () => "ENCRYPTED_BLOB_PAYLOAD",
    }),
  });

  // Page wraps window.fetch after detector_main.js runs to transparently decrypt .m3u8
  const prevFetch = sandbox.window.fetch;
  sandbox.window.fetch = async (url) => {
    if (String(url).endsWith("audio/english.m3u8")) {
      return {
        ok: true,
        status: 200,
        url: String(url),
        headers: { get: () => "application/vnd.apple.mpegurl" },
        text: async () => englishPlain,
      };
    }
    return prevFetch(url);
  };

  // Master arrives encrypted via XHR then decrypted via TextDecoder
  const xhr = new sandbox.XMLHttpRequest();
  xhr.open("GET", `${base}/master.m3u8`);
  xhr.send();
  xhr._complete({ status: 200, responseText: "ENCRYPTED_BLOB_PAYLOAD" });
  new sandbox.TextDecoder().decode(new TextEncoder().encode(masterPlain));

  await flushMicrotasks(15);

  const enAudio = emitted.find((e) => e.kind === "decrypted_audio" && e.baseUrl.endsWith("audio/english.m3u8"));
  assert.ok(enAudio, "Page-overridden window.fetch must be invoked to capture encrypted alternate audio track");
  assert.ok(enAudio.audioManifest.includes("en-seg-0.ts"));
  assert.equal(enAudio.prefetched, true);
  assert.equal(enAudio.decrypted, true);
});

test("detector_main.js: client-side decrypted JSON configs emit all subtitle tracks via TextDecoder and JSON.parse", () => {
  const { sandbox, emitted } = loadDetectorHarness();
  const decryptedConfig = JSON.stringify({
    tracks: [
      { file: "https://subs.example/en.vtt", label: "English", kind: "captions", lang: "en" },
      { file: "https://subs.example/es.vtt", label: "Spanish", kind: "captions", lang: "es" },
      { file: "https://subs.example/fr.vtt", label: "French", kind: "captions", lang: "fr" },
    ],
  });

  sandbox.JSON.parse(decryptedConfig);
  const subs = emitted.filter((e) => e.kind === "subtitle");
  assert.equal(subs.length, 3, "All subtitles from parsed player config JSON must be emitted");
  assert.deepEqual(subs.map((s) => s.language).sort(), ["en", "es", "fr"]);
});

test("background.js: initial #ep=1 hydration preserves Cast button, while switching #ep=1 -> #ep=2 resets tab state", async () => {
  const { send, sentTabMessages, triggerTabUpdated } = loadBackgroundHarness();
  const sender = { tab: { id: 1 }, frameId: 0 };

  // Initial page load without hash must NOT emit a spurious SPA_RESET
  triggerTabUpdated(1, { url: "https://anime.example/watch/show" }, { url: "https://anime.example/watch/show" });
  assert.equal(
    sentTabMessages.filter((m) => m.tabId === 1 && m.payload.type === "SPA_RESET").length,
    0,
    "First URL observation must never send SPA_RESET"
  );

  await send({
    type: "VIDEO_CANDIDATE",
    candidate: {
      url: "https://cdn.example/ep1/master.m3u8",
      contentType: "application/x-mpegURL",
      duration: 1440,
      height: 1080,
      source: "fetch",
      observedAt: 1000,
      frameUrl: "https://anime.example/watch/show",
    },
  }, sender);

  // Page hydration appending #ep=1 after video loaded must NOT wipe the video or Cast button!
  triggerTabUpdated(1, { url: "https://anime.example/watch/show#ep=1" }, { url: "https://anime.example/watch/show#ep=1" });
  let state = await send({ type: "GET_OVERLAY_STATE", tabId: 1 });
  assert.equal(state.topStream?.url, "https://cdn.example/ep1/master.m3u8", "Hydrating hashless -> #ep=1 must preserve detected video");

  // Navigating from #ep=1 -> #ep=2 must clear Ep 1 and broadcast SPA_RESET
  const prevMsgCount = sentTabMessages.length;
  triggerTabUpdated(1, { url: "https://anime.example/watch/show#ep=2" }, { url: "https://anime.example/watch/show#ep=2" });
  assert.ok(
    sentTabMessages.slice(prevMsgCount).some((m) => m.tabId === 1 && m.payload.type === "SPA_RESET"),
    "Switching #ep=1 -> #ep=2 must broadcast SPA_RESET"
  );
  state = await send({ type: "GET_OVERLAY_STATE", tabId: 1 });
  assert.equal(state.topStream, null, "Stale Ep 1 stream must be cleared on #ep=2 navigation");

  // Benign anchor jump from a hashless URL to #comments must NOT wipe the detected video
  triggerTabUpdated(2, { url: "https://video.example/watch/movie" }, { url: "https://video.example/watch/movie" });
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: {
      url: "https://cdn.example/movie.m3u8",
      contentType: "application/x-mpegURL",
      duration: 5400,
      height: 1080,
      source: "fetch",
      observedAt: 2000,
      frameUrl: "https://video.example/watch/movie",
    },
  }, { tab: { id: 2 }, frameId: 0 });
  triggerTabUpdated(2, { url: "https://video.example/watch/movie#comments" }, { url: "https://video.example/watch/movie#comments" });
  const movieState = await send({ type: "GET_OVERLAY_STATE", tabId: 2 });
  assert.equal(movieState.topStream?.url, "https://cdn.example/movie.m3u8");
});

test("background.js: newer same-frame episode stream overwrites older video even without URL change, and passive DOM polls cannot steal #1 back", async () => {
  const { send } = loadBackgroundHarness();
  const sender = { tab: { id: 1 }, frameId: 3 };
  const frameUrl = "https://player.example/embed";

  await send({
    type: "FRAME_PLAYBACK",
    playback: {
      isPlaying: true,
      visibleArea: 240000,
      duration: 1440,
      height: 1080,
      lastInteractionAt: 1000,
      frameUrl,
    },
  }, sender);

  await send({
    type: "VIDEO_CANDIDATE",
    candidate: {
      url: "https://cdn.example/ep1/video.m3u8",
      contentType: "application/x-mpegURL",
      duration: 1440,
      height: 1080,
      source: "fetch",
      observedAt: 1000,
      frameUrl,
    },
  }, sender);

  // User clicks Next Episode inside the same iframe without changing page URL
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: {
      url: "https://cdn.example/ep2/video.m3u8",
      contentType: "application/x-mpegURL",
      duration: 1440,
      height: 1080,
      source: "fetch",
      observedAt: 5000,
      frameUrl,
    },
  }, sender);

  // Passive 6-second DOM scan re-reporting paused Ep 1 must not bump Ep 1 above Ep 2
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: {
      url: "https://cdn.example/ep1/video.m3u8",
      contentType: "application/x-mpegURL",
      duration: 1440,
      height: 1080,
      source: "dom_video",
      isPlaying: false,
      observedAt: 9000,
      frameUrl,
    },
  }, sender);

  const state = await send({ type: "GET_OVERLAY_STATE", tabId: 1 });
  assert.equal(state.topStream?.url, "https://cdn.example/ep2/video.m3u8", "Newly loaded Ep 2 must overwrite Ep 1 as topStream");
});

test("background.js: SPA_NAV message clears stale episode when pushState changes route", async () => {
  const { send, sentTabMessages } = loadBackgroundHarness();
  const sender = { tab: { id: 1 }, frameId: 0 };

  await send({ type: "SPA_NAV", url: "https://spa.example/watch/ep-1" }, sender);
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: {
      url: "https://cdn.example/ep1.mp4",
      contentType: "video/mp4",
      duration: 1200,
      height: 1080,
      source: "fetch",
      observedAt: 1000,
      frameUrl: "https://spa.example/watch/ep-1",
    },
  }, sender);

  const prevCount = sentTabMessages.length;
  await send({ type: "SPA_NAV", url: "https://spa.example/watch/ep-2" }, sender);
  assert.ok(sentTabMessages.slice(prevCount).some((m) => m.payload.type === "SPA_RESET"));
  const state = await send({ type: "GET_OVERLAY_STATE", tabId: 1 });
  assert.equal(state.topStream, null);
});

// -------------------------------------------------------
// Browser Device Confirmation Prompt Regression Tests
// -------------------------------------------------------

class FakeClassList {
  constructor(owner) {
    this.owner = owner;
    this._set = new Set();
  }
  _syncFromString(str) {
    this._set = new Set(String(str || "").split(/\s+/).filter(Boolean));
  }
  toString() { return Array.from(this._set).join(" "); }
  add(...names) { for (const n of names) if (n) this._set.add(n); }
  remove(...names) { for (const n of names) this._set.delete(n); }
  contains(name) { return this._set.has(name); }
  toggle(name, force) {
    if (force === true) { this._set.add(name); return true; }
    if (force === false) { this._set.delete(name); return false; }
    if (this._set.has(name)) { this._set.delete(name); return false; }
    this._set.add(name); return true;
  }
}

class FakeElement {
  constructor(tagName = "div", id = "") {
    this.tagName = String(tagName).toUpperCase();
    this.id = id;
    this.children = [];
    this.parentNode = null;
    this.classList = new FakeClassList(this);
    this.style = {};
    this.attributes = new Map();
    this.listeners = new Map();
    this.disabled = false;
    this._textContent = "";
    this.href = "";
    this.offsetWidth = 96;
    this.offsetHeight = 34;
    this.onclick = null;
    this._shadow = null;
  }
  get className() { return this.classList.toString(); }
  set className(v) { this.classList._syncFromString(v); }
  get textContent() {
    if (this.children.length === 0) return this._textContent;
    return this.children.map((c) => c.textContent).join("");
  }
  set textContent(v) {
    this._textContent = String(v ?? "");
    this.children = [];
  }
  get innerHTML() { return this._innerHTML || ""; }
  set innerHTML(v) {
    this._innerHTML = String(v ?? "");
    this.children = [];
    this._textContent = "";
    if (this._innerHTML.includes("sc-lbl")) {
      const span = new FakeElement("span");
      span.className = "sc-lbl";
      span.textContent = "Cast";
      this.appendChild(span);
    }
  }
  appendChild(child) {
    child.parentNode = this;
    this.children.push(child);
    return child;
  }
  remove() {
    if (!this.parentNode) return;
    const idx = this.parentNode.children.indexOf(this);
    if (idx >= 0) this.parentNode.children.splice(idx, 1);
    this.parentNode = null;
  }
  setAttribute(k, v) { this.attributes.set(k, String(v)); }
  getAttribute(k) { return this.attributes.has(k) ? this.attributes.get(k) : null; }
  addEventListener(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, []);
    this.listeners.get(type).push(fn);
  }
  attachShadow() {
    this._shadow = new FakeElement("#shadow");
    return this._shadow;
  }
  querySelector(sel) {
    const match = (el) => {
      if (sel.startsWith(".")) return el.classList.contains(sel.slice(1));
      if (sel.startsWith("#")) return el.id === sel.slice(1);
      return el.tagName.toLowerCase() === sel.toLowerCase();
    };
    const walk = (node) => {
      for (const ch of node.children) {
        if (match(ch)) return ch;
        const found = walk(ch);
        if (found) return found;
      }
      return null;
    };
    return walk(this);
  }
  querySelectorAll(sel) {
    const out = [];
    const match = (el) => {
      if (sel.startsWith(".")) return el.classList.contains(sel.slice(1));
      if (sel.startsWith("#")) return el.id === sel.slice(1);
      return el.tagName.toLowerCase() === sel.toLowerCase();
    };
    const walk = (node) => {
      for (const ch of node.children) {
        if (match(ch)) out.push(ch);
        walk(ch);
      }
    };
    walk(this);
    return out;
  }
  click() {
    if (this.disabled) return;
    const ev = {
      target: this,
      preventDefault() {},
      stopPropagation() {},
    };
    if (typeof this.onclick === "function") this.onclick(ev);
    for (const fn of this.listeners.get("click") || []) fn.call(this, ev);
  }
}

function decodeDeepLinkPayload(url) {
  const u = new URL(url);
  assert.equal(u.protocol, "safaricast:");
  const p = u.searchParams.get("p");
  assert.ok(p, `Expected uncompressed p= param in test harness URL: ${url}`);
  let b64 = p.replace(/-/g, "+").replace(/_/g, "/");
  while (b64.length % 4) b64 += "=";
  return JSON.parse(Buffer.from(b64, "base64").toString("utf8"));
}

test("background.js: DISCOVER_DEVICES caches devices and SAVE_LAST_DEVICE persists chosen TV", async () => {
  const { send, nativeMessages } = loadBackgroundHarness({
    nativeHandler: async () => ({
      ok: true,
      devices: [
        { id: "tv-living", name: "Living Room TV", model: "Google TV" },
        { id: "tv-bedroom", name: "Bedroom TV", model: "Chromecast" },
      ],
    }),
  });

  const initial = await send({ type: "GET_CAST_DEVICES" }, {});
  assert.equal(initial.devices.length, 0);
  assert.equal(initial.lastDevice, null);
  assert.equal(nativeMessages.length, 0);

  const disc = await send({ type: "DISCOVER_DEVICES" }, {});
  assert.equal(nativeMessages.length, 1);
  assert.equal(disc.devices.length, 2);

  await send({ type: "SAVE_LAST_DEVICE", device: { id: "tv-bedroom", name: "Bedroom TV" } }, {});

  const cached = await send({ type: "GET_CAST_DEVICES" }, {});
  assert.equal(cached.devices.length, 2);
  assert.equal(cached.lastDevice.id, "tv-bedroom");
  assert.equal(cached.lastDevice.name, "Bedroom TV");
});

test("popup.js: single-screen popup pre-selects last used TV inline, allows switching before casting, and stays disabled when no last-used match", async () => {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "popup.js"), "utf8");
  const ids = [
    "shieldBtn", "shieldText", "deviceScanBtn", "content", "emptyState", "emptyRescanBtn",
    "heroSection", "heroStatus", "heroTitle", "heroMeta", "heroDomain",
    "heroCastBtn", "heroCopyBtn", "otherSection", "drawerToggle", "drawerLabel",
    "drawerArrow", "otherList", "confirmDot", "confirmStatusText",
    "confirmDeviceList", "toast",
  ];
  const elements = new Map(ids.map((id) => [id, new FakeElement("div", id)]));
  elements.get("heroCastBtn").disabled = true;

  const sentTabMessages = [];
  const savedDevices = [];
  let popupClosed = false;
  let mockDevices = [
    { id: "tv-living", name: "Living Room TV", model: "Google TV" },
    { id: "tv-bedroom", name: "Bedroom TV", model: "Chromecast" },
  ];
  let mockLastDevice = { id: "tv-bedroom", name: "Bedroom TV" };

  const browser = {
    tabs: {
      async query() {
        return [{ id: 42, url: "https://watch.example/ep1", title: "Episode 1" }];
      },
      async sendMessage(tabId, msg) {
        sentTabMessages.push({ tabId, msg });
        if (msg.type === "GET_PAGE_META") return { title: "Episode 1", artworkUrl: "", pageMeta: null };
        return { opened: true };
      },
    },
    runtime: {
      async sendMessage(msg) {
        if (msg.type === "GET_CAST_DEVICES" || msg.type === "DISCOVER_DEVICES") {
          return { devices: mockDevices, lastDevice: mockLastDevice, error: "", fromCache: false };
        }
        if (msg.type === "SAVE_LAST_DEVICE") {
          savedDevices.push(msg.device);
          return { ok: true };
        }
        if (msg.type === "GET_TAB_STREAMS") {
          return {
            shieldEnabled: true,
            shieldBlocked: 0,
            hiddenAdCount: 0,
            subtitles: [],
            embeddedSegments: [],
            chapterTrackUrl: "",
            streams: [{
              url: "https://cdn.example/ep1.m3u8",
              title: "Episode 1",
              format: "HLS",
              resolution: "1080p",
              duration: 1440,
              host: "cdn.example",
              contentType: "application/x-mpegurl",
              isPlaying: true,
            }],
          };
        }
        return {};
      },
    },
  };

  const sandbox = {
    browser,
    document: {
      getElementById: (id) => elements.get(id) || null,
      createElement: (tag) => new FakeElement(tag),
    },
    window: { close: () => { popupClosed = true; } },
    navigator: { clipboard: { writeText: async () => {} } },
    URL,
    TextEncoder,
    btoa: (s) => Buffer.from(s, "binary").toString("base64"),
    setTimeout: () => 0,
    clearTimeout: () => {},
    console,
  };

  vm.runInNewContext(src, sandbox, { filename: "popup.js" });
  await flushMicrotasks(15);

  const heroCastBtn = elements.get("heroCastBtn");
  const deviceList = elements.get("confirmDeviceList");

  // Last used TV (Bedroom TV) is visibly pre-selected on the single-screen popup, with 0 auto-casts
  assert.equal(heroCastBtn.disabled, false);
  assert.equal(heroCastBtn.textContent, "Cast to Bedroom TV");
  assert.equal(sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST").length, 0);

  // Switching to Living Room TV updates CTA without casting yet
  const livingBtn = deviceList.children.find((el) => el.textContent.includes("Living Room TV"));
  assert.ok(livingBtn, "Expected Living Room TV option inline in popup");
  livingBtn.click();
  await flushMicrotasks(10);

  assert.equal(heroCastBtn.textContent, "Cast to Living Room TV");
  assert.equal(sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST").length, 0);

  // Tapping primary Cast button opens SafariCast with Living Room TV
  heroCastBtn.click();
  await flushMicrotasks(10);

  const openCalls = sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST");
  assert.equal(openCalls.length, 1);
  const decoded = decodeDeepLinkPayload(openCalls[0].msg.url);
  assert.equal(decoded.deviceId, "tv-living");
  assert.equal(decoded.deviceName, "Living Room TV");
  assert.equal(savedDevices[0].id, "tv-living");
  assert.equal(popupClosed, true);

  // When 0 TVs are discovered and last-used TV is absent, button disables safely and SharePlay remains selectable
  mockDevices = [];
  mockLastDevice = { id: "tv-other-home", name: "Old TV" };
  elements.get("deviceScanBtn").click();
  await flushMicrotasks(10);
  assert.equal(heroCastBtn.disabled, true, "Unavailable device must clear selection instead of guessing");
  assert.equal(heroCastBtn.textContent, "Select a Device");
  assert.ok(!deviceList.children.some((el) => el.textContent.includes("Choose TV in SafariCast")), "Choose TV in SafariCast option must be removed");

  const sharePlayBtn = deviceList.children.find((el) => el.textContent.includes("SharePlay (This Device)"));
  assert.ok(sharePlayBtn);
  sharePlayBtn.click();
  await flushMicrotasks(10);
  assert.equal(heroCastBtn.textContent, "Watch with SharePlay");
  heroCastBtn.click();
  await flushMicrotasks(10);
  const openCalls2 = sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST");
  assert.equal(openCalls2.length, 2);
  const decodedLocal = decodeDeepLinkPayload(openCalls2[1].msg.url);
  assert.equal(decodedLocal.deviceId, "__local__");
  assert.equal(decodedLocal.deviceName, "SharePlay (This Device)");
});

test("bridge.js: Floating on-video Cast button opens confirmation modal without auto-casting, confirms chosen TV, and closes on SPA_RESET", async () => {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "bridge.js"), "utf8");
  const messageListeners = [];
  const docElement = new FakeElement("html");
  const docBody = new FakeElement("body");
  docElement.appendChild(docBody);

  const triggeredDeepLinks = [];
  const originalCreateElement = (tag) => {
    const el = new FakeElement(tag);
    if (String(tag).toLowerCase() === "a") {
      const baseClick = el.click.bind(el);
      el.click = () => {
        if (el.href && el.href.startsWith("safaricast://")) {
          triggeredDeepLinks.push(el.href);
        }
        baseClick();
      };
    }
    return el;
  };

  const videoEl = {
    getBoundingClientRect: () => ({ top: 40, left: 20, right: 660, bottom: 400, width: 640, height: 360 }),
  };

  const browser = {
    runtime: {
      onMessage: { addListener: (fn) => messageListeners.push(fn) },
      async sendMessage(msg) {
        if (msg.type === "GET_SHIELD_STATE") return { enabled: true };
        if (msg.type === "GET_OVERLAY_STATE") {
          return {
            type: "OVERLAY_STATE",
            topStream: {
              url: "https://cdn.example/show-ep1.m3u8",
              title: "Show Ep 1",
              format: "HLS",
              resolution: "1080p",
              duration: 1400,
              contentType: "application/x-mpegurl",
            },
            subtitles: [],
            embeddedSegments: [],
            chapterTrackUrl: "",
            device: { id: "tv-bedroom", name: "Bedroom TV" },
          };
        }
        if (msg.type === "GET_CAST_DEVICES" || msg.type === "DISCOVER_DEVICES") {
          return {
            devices: [
              { id: "tv-living", name: "Living Room TV", model: "Google TV" },
              { id: "tv-bedroom", name: "Bedroom TV", model: "Chromecast" },
            ],
            lastDevice: { id: "tv-bedroom", name: "Bedroom TV" },
            error: "",
          };
        }
        if (msg.type === "SAVE_LAST_DEVICE") return { ok: true };
        return {};
      },
    },
  };

  const windowObj = {
    innerWidth: 800,
    innerHeight: 600,
    location: new URL("https://watch.example/ep1"),
    addEventListener() {},
    dispatchEvent() {},
    CustomEvent: class CustomEvent { constructor(t, i) { this.type = t; this.detail = i?.detail; } },
  };
  windowObj.top = windowObj;
  windowObj.window = windowObj;

  const sandbox = {
    browser,
    window: windowObj,
    location: windowObj.location,
    navigator: { userAgent: "TestSafari" },
    document: {
      title: "Show Ep 1",
      cookie: "",
      hidden: false,
      documentElement: docElement,
      head: docElement,
      body: docBody,
      createElement: originalCreateElement,
      querySelector: () => null,
      querySelectorAll: (sel) => (sel === "video" ? [videoEl] : []),
      addEventListener() {},
    },
    CustomEvent: windowObj.CustomEvent,
    URL,
    TextEncoder,
    btoa: (s) => Buffer.from(s, "binary").toString("base64"),
    setTimeout: () => 0,
    clearTimeout: () => {},
    setInterval: () => 0,
    console,
  };

  vm.runInNewContext(src, sandbox, { filename: "bridge.js" });
  await flushMicrotasks(15);

  const hostEl = docElement.children.find((c) => c.id === "safaricast-video-overlay-host");
  assert.ok(hostEl && hostEl._shadow, "Expected floating Cast overlay shadow host");
  const shadow = hostEl._shadow;

  const castBtn = shadow.querySelector(".sc-cast-btn");
  const lbl = shadow.querySelector(".sc-lbl");
  const backdrop = shadow.querySelector(".sc-backdrop");
  const confirmBtn = shadow.querySelector(".sc-btn-confirm");
  const devList = shadow.querySelector(".sc-dev-list");

  assert.equal(lbl.textContent, "Cast", "Floating Cast pill must stay 'Cast' and never imply auto-casting to old TV");

  // Step 1: Tap floating Cast button -> opens modal with Last Used TV pre-selected, triggers ZERO deep links
  castBtn.click();
  await flushMicrotasks(15);

  assert.equal(backdrop.classList.contains("open"), true, "Confirmation modal must open on floating Cast tap");
  assert.equal(triggeredDeepLinks.length, 0, "Tapping floating Cast button must NOT trigger safaricast:// directly");
  assert.equal(confirmBtn.disabled, false, "Last used TV (Bedroom TV) must be pre-selected in modal");
  assert.equal(confirmBtn.textContent, "Cast to Bedroom TV");

  // Step 2: SPA_RESET closes open confirmation modal cleanly
  for (const fn of messageListeners) fn({ type: "SPA_RESET" });
  assert.equal(backdrop.classList.contains("open"), false, "SPA_RESET must close an open confirmation modal");

  // Restore stream and open modal again
  for (const fn of messageListeners) {
    fn({
      type: "OVERLAY_STATE",
      topStream: {
        url: "https://cdn.example/show-ep2.m3u8",
        title: "Show Ep 2",
        format: "HLS",
        resolution: "1080p",
        duration: 1450,
        contentType: "application/x-mpegurl",
      },
      subtitles: [],
      embeddedSegments: [],
      chapterTrackUrl: "",
      device: { id: "tv-bedroom", name: "Bedroom TV" },
    });
  }
  castBtn.click();
  await flushMicrotasks(15);

  // Step 3: Select Living Room TV -> prebuilds deep link & enables Confirm button
  const livingOpt = devList.children.find((el) => el.textContent.includes("Living Room TV"));
  assert.ok(livingOpt, "Expected Living Room TV in modal device list");
  livingOpt.click();
  await flushMicrotasks(10);

  assert.equal(confirmBtn.disabled, false);
  assert.equal(confirmBtn.textContent, "Cast to Living Room TV");
  assert.equal(triggeredDeepLinks.length, 0, "Selecting a device must wait for Confirm tap before opening SafariCast");

  // Step 4: Tap Confirm -> synchronously opens safaricast:// with Living Room TV
  confirmBtn.click();
  assert.equal(backdrop.classList.contains("open"), false, "Modal must close after confirming");
  assert.equal(triggeredDeepLinks.length, 1, "Confirm must trigger safaricast:// synchronously without awaiting");
  const decoded = decodeDeepLinkPayload(triggeredDeepLinks[0]);
  assert.equal(decoded.url, "https://cdn.example/show-ep2.m3u8");
  assert.equal(decoded.deviceId, "tv-living");
  assert.equal(decoded.deviceName, "Living Room TV");
});

test("bridge.js: slower GET_CAST_DEVICES never overwrites fresh DISCOVER_DEVICES, late OVERLAY_STATE refreshes modal payload, and null stream closes modal", async () => {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "bridge.js"), "utf8");
  const messageListeners = [];
  const docElement = new FakeElement("html");
  const docBody = new FakeElement("body");
  docElement.appendChild(docBody);

  const triggeredDeepLinks = [];
  const originalCreateElement = (tag) => {
    const el = new FakeElement(tag);
    if (String(tag).toLowerCase() === "a") {
      const baseClick = el.click.bind(el);
      el.click = () => {
        if (el.href && el.href.startsWith("safaricast://")) {
          triggeredDeepLinks.push(el.href);
        }
        baseClick();
      };
    }
    return el;
  };

  let resolveSlowCache = null;
  const videoEl = {
    getBoundingClientRect: () => ({ top: 40, left: 20, right: 660, bottom: 400, width: 640, height: 360 }),
  };

  const browser = {
    runtime: {
      onMessage: { addListener: (fn) => messageListeners.push(fn) },
      sendMessage(msg) {
        if (msg.type === "GET_SHIELD_STATE") return Promise.resolve({ enabled: true });
        if (msg.type === "GET_OVERLAY_STATE") {
          return Promise.resolve({
            type: "OVERLAY_STATE",
            topStream: {
              url: "https://cdn.example/live-ep.m3u8",
              title: "Live Ep",
              format: "HLS",
              resolution: "1080p",
              duration: 1400,
              contentType: "application/x-mpegurl",
            },
            subtitles: [],
            embeddedSegments: [],
            chapterTrackUrl: "",
            device: null,
          });
        }
        if (msg.type === "GET_CAST_DEVICES") {
          // Resolves AFTER DISCOVER_DEVICES with stale cached list
          return new Promise((resolve) => {
            resolveSlowCache = () => resolve({
              devices: [{ id: "tv-stale", name: "Stale Cached TV", model: "Old" }],
              lastDevice: null,
            });
          });
        }
        if (msg.type === "DISCOVER_DEVICES") {
          return Promise.resolve({
            devices: [{ id: "tv-fresh", name: "Fresh TV", model: "Google TV" }],
            lastDevice: null,
            error: "",
            fromCache: false,
          });
        }
        return Promise.resolve({ ok: true });
      },
    },
  };

  const windowObj = {
    innerWidth: 800,
    innerHeight: 600,
    location: new URL("https://watch.example/live-ep"),
    addEventListener() {},
    dispatchEvent() {},
    CustomEvent: class CustomEvent { constructor(t, i) { this.type = t; this.detail = i?.detail; } },
  };
  windowObj.top = windowObj;
  windowObj.window = windowObj;

  const sandbox = {
    browser,
    window: windowObj,
    location: windowObj.location,
    navigator: { userAgent: "TestSafari" },
    document: {
      title: "Live Ep",
      cookie: "",
      hidden: false,
      documentElement: docElement,
      head: docElement,
      body: docBody,
      createElement: originalCreateElement,
      querySelector: () => null,
      querySelectorAll: (sel) => (sel === "video" ? [videoEl] : []),
      addEventListener() {},
    },
    CustomEvent: windowObj.CustomEvent,
    URL,
    TextEncoder,
    btoa: (s) => Buffer.from(s, "binary").toString("base64"),
    setTimeout: () => 0,
    clearTimeout: () => {},
    setInterval: () => 0,
    console,
  };

  vm.runInNewContext(src, sandbox, { filename: "bridge.js" });
  await flushMicrotasks(15);

  const shadow = docElement.children.find((c) => c.id === "safaricast-video-overlay-host")._shadow;
  const castBtn = shadow.querySelector(".sc-cast-btn");
  const backdrop = shadow.querySelector(".sc-backdrop");
  const devList = shadow.querySelector(".sc-dev-list");
  const confirmBtn = shadow.querySelector(".sc-btn-confirm");

  castBtn.click();
  await flushMicrotasks(10);

  // Fresh TV is present; now resolve slow stale cache and verify it does NOT overwrite Fresh TV
  assert.ok(devList.children.some((el) => el.textContent.includes("Fresh TV")));
  assert.ok(!devList.children.some((el) => el.textContent.includes("Choose TV in SafariCast")), "Choose TV in SafariCast option must not be shown");
  resolveSlowCache();
  await flushMicrotasks(10);

  assert.ok(devList.children.some((el) => el.textContent.includes("Fresh TV")), "Slow GET_CAST_DEVICES must NOT overwrite fresh DISCOVER_DEVICES");
  assert.ok(!devList.children.some((el) => el.textContent.includes("Stale Cached TV")));

  // Select Fresh TV, then late-arriving OVERLAY_STATE adds English subtitles + inline audio while modal is open
  devList.children.find((el) => el.textContent.includes("Fresh TV")).click();
  await flushMicrotasks(10);

  for (const fn of messageListeners) {
    fn({
      type: "OVERLAY_STATE",
      topStream: {
        url: "https://cdn.example/live-ep.m3u8",
        title: "Live Ep",
        format: "HLS",
        resolution: "1080p",
        duration: 1400,
        contentType: "application/x-mpegurl",
        inlineAudioManifest: "#EXTM3U\n#EXTINF:6,\naudio.ts\n",
      },
      subtitles: [{ url: "https://cdn.example/en.vtt", label: "English", language: "en" }],
      embeddedSegments: [],
      chapterTrackUrl: "",
      device: null,
    });
  }
  await flushMicrotasks(10);

  confirmBtn.click();
  assert.equal(triggeredDeepLinks.length, 1);
  const decoded = decodeDeepLinkPayload(triggeredDeepLinks[0]);
  assert.equal(decoded.deviceId, "tv-fresh");
  assert.equal(decoded.subtitles.length, 1, "Late-arriving subtitles while modal is open must refresh prebuilt deep link");
  assert.ok(decoded.inlineAudioManifest.includes("audio.ts"), "Late-arriving audio manifest while modal is open must refresh prebuilt deep link");

  // Reopen modal and verify null topStream (e.g. FRAME_UNLOAD) closes it
  castBtn.click();
  await flushMicrotasks(10);
  assert.equal(backdrop.classList.contains("open"), true);
  for (const fn of messageListeners) {
    fn({ type: "OVERLAY_STATE", topStream: null, subtitles: [], embeddedSegments: [], chapterTrackUrl: "", device: null });
  }
  assert.equal(backdrop.classList.contains("open"), false, "Null topStream must close open confirmation modal");
});

test("popup.js: mini-cast uses selected inline device, surfaces discovery error with cached TVs, and 1.5s re-check updates prebuilt hero link", async () => {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "popup.js"), "utf8");
  const ids = [
    "shieldBtn", "shieldText", "deviceScanBtn", "content", "emptyState", "emptyRescanBtn",
    "heroSection", "heroStatus", "heroTitle", "heroMeta", "heroDomain",
    "heroCastBtn", "heroCopyBtn", "otherSection", "drawerToggle", "drawerLabel",
    "drawerArrow", "otherList", "confirmDot", "confirmStatusText",
    "confirmDeviceList", "toast",
  ];
  const elements = new Map(ids.map((id) => [id, new FakeElement("div", id)]));
  elements.get("heroCastBtn").disabled = true;

  const scheduledTimers = [];
  const sentTabMessages = [];
  let streamCallCount = 0;

  const browser = {
    tabs: {
      async query() { return [{ id: 9, url: "https://watch.example/ep2", title: "Ep 2" }]; },
      async sendMessage(tabId, msg) {
        sentTabMessages.push({ tabId, msg });
        if (msg.type === "GET_PAGE_META") return { title: "Ep 2", artworkUrl: "", pageMeta: null };
        return { opened: true };
      },
    },
    runtime: {
      async sendMessage(msg) {
        if (msg.type === "GET_CAST_DEVICES") {
          return { devices: [{ id: "tv-cached", name: "Cached TV", model: "Chromecast" }], lastDevice: null };
        }
        if (msg.type === "DISCOVER_DEVICES") {
          return {
            devices: [{ id: "tv-cached", name: "Cached TV", model: "Chromecast" }],
            lastDevice: null,
            error: "Local Network denied",
            fromCache: true,
          };
        }
        if (msg.type === "GET_TAB_STREAMS") {
          streamCallCount += 1;
          const hasDecryptedAudio = streamCallCount >= 2;
          return {
            shieldEnabled: true,
            shieldBlocked: 0,
            hiddenAdCount: 0,
            subtitles: hasDecryptedAudio ? [{ url: "https://cdn.example/en.vtt", label: "English", language: "en" }] : [],
            embeddedSegments: [],
            chapterTrackUrl: "",
            streams: [
              {
                url: "https://cdn.example/main.m3u8",
                title: "Ep 2",
                format: "HLS",
                resolution: "1080p",
                duration: 1400,
                host: "cdn.example",
                contentType: "application/x-mpegurl",
                needsAudioPlayHint: !hasDecryptedAudio,
                inlineAudioManifest: hasDecryptedAudio ? "#EXTM3U\n#EXTINF:6,\ndecrypted.ts\n" : "",
              },
              {
                url: "https://cdn.example/alt-720.m3u8",
                title: "Ep 2 Alt",
                format: "HLS",
                resolution: "720p",
                duration: 1400,
                host: "cdn.example",
                contentType: "application/x-mpegurl",
              },
            ],
          };
        }
        return { ok: true };
      },
    },
  };

  const sandbox = {
    browser,
    document: {
      getElementById: (id) => elements.get(id) || null,
      createElement: (tag) => new FakeElement(tag),
    },
    window: { close: () => {} },
    navigator: { clipboard: { writeText: async () => {} } },
    URL,
    TextEncoder,
    btoa: (s) => Buffer.from(s, "binary").toString("base64"),
    setTimeout: (fn, ms) => { scheduledTimers.push({ fn, ms }); return scheduledTimers.length; },
    clearTimeout: () => {},
    console,
  };

  vm.runInNewContext(src, sandbox, { filename: "popup.js" });
  await flushMicrotasks(15);

  // Without a last-used device, both heroCastBtn and mini-cast stay disabled until a device is picked
  const miniCast = elements.get("otherList").querySelector(".mini-cast");
  assert.ok(miniCast, "Expected mini-cast button in other streams list");
  assert.equal(miniCast.disabled, true, "mini-cast must stay disabled when no device is selected");
  assert.ok(
    elements.get("confirmStatusText").textContent.includes("Local Network unavailable"),
    "Discovery error must still surface even when cached TVs are displayed"
  );
  assert.ok(
    !elements.get("confirmDeviceList").children.some((el) => el.textContent.includes("Choose TV in SafariCast")),
    "Choose TV in SafariCast option must not be shown"
  );

  // Select Cached TV -> enables hero and mini-cast, then fire 1.5s re-check timer
  elements.get("confirmDeviceList").children.find((el) => el.textContent.includes("Cached TV")).click();
  await flushMicrotasks(10);
  assert.equal(miniCast.disabled, false);

  const recheck = scheduledTimers.find((t) => t.ms === 1500);
  assert.ok(recheck, "Expected 1.5s recheck timer when needsAudioPlayHint was true");
  recheck.fn();
  await flushMicrotasks(15);

  elements.get("heroCastBtn").click();
  await flushMicrotasks(10);

  const opens = sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST");
  assert.equal(opens.length, 1);
  const decoded = decodeDeepLinkPayload(opens[0].msg.url);
  assert.equal(decoded.subtitles.length, 1, "1.5s recheck must update hero deep link subtitles");
  assert.ok(decoded.inlineAudioManifest.includes("decrypted.ts"), "1.5s recheck must update hero deep link audio manifest");
});

test("end-to-end extension integration: detector_main.js -> bridge.js -> background.js -> popup.js -> bridge.js emits deflate-compressed safaricast:// with confirmed TV", async () => {
  // 1. Load real background.js with native discovery returning 2 TVs and a stale saved Bedroom TV
  const { send: bgSend, storageData } = loadBackgroundHarness({
    nativeHandler: async (_appId, msg) => {
      assert.equal(msg.action, "discover_devices");
      return {
        ok: true,
        devices: [
          { id: "tv-living", name: "Living Room TV", model: "Google TV" },
          { id: "tv-bedroom", name: "Bedroom TV", model: "Chromecast" },
        ],
      };
    },
  });
  storageData["safaricast_selected_tv"] = { id: "tv-bedroom", name: "Bedroom TV" };

  // 2. Wire real bridge.js talking directly to real background.js
  const bridgeSrc = fs.readFileSync(path.join(RESOURCES_DIR, "bridge.js"), "utf8");
  const bridgeMsgListeners = [];
  const docElement = new FakeElement("html");
  const docBody = new FakeElement("body");
  docElement.appendChild(docBody);
  const openedDeepLinks = [];
  const videoRect = { top: 20, left: 20, right: 660, bottom: 380, width: 640, height: 360 };
  const windowListeners = new Map();

  const bridgeWindow = {
    innerWidth: 800,
    innerHeight: 600,
    location: new URL("https://stream.example/watch/ep5"),
    addEventListener(type, fn) {
      if (!windowListeners.has(type)) windowListeners.set(type, []);
      windowListeners.get(type).push(fn);
    },
    dispatchEvent(ev) {
      for (const fn of windowListeners.get(ev.type) || []) fn(ev);
    },
    CustomEvent: class CustomEvent { constructor(t, i) { this.type = t; this.detail = i?.detail; } },
  };
  bridgeWindow.top = bridgeWindow;
  bridgeWindow.window = bridgeWindow;

  vm.runInNewContext(bridgeSrc, {
    browser: {
      runtime: {
        onMessage: { addListener: (fn) => bridgeMsgListeners.push(fn) },
        sendMessage: (msg) => bgSend(msg, { tab: { id: 77 }, frameId: 0 }),
      },
    },
    window: bridgeWindow,
    location: bridgeWindow.location,
    navigator: { userAgent: "IntegrationSafari" },
    document: {
      title: "Integration Anime Ep 5",
      cookie: "",
      hidden: false,
      documentElement: docElement,
      head: docElement,
      body: docBody,
      createElement(tag) {
        const el = new FakeElement(tag);
        if (String(tag).toLowerCase() === "a") {
          const baseClick = el.click.bind(el);
          el.click = () => {
            if (el.href && el.href.startsWith("safaricast://")) openedDeepLinks.push(el.href);
            baseClick();
          };
        }
        return el;
      },
      querySelector: () => null,
      querySelectorAll: (sel) => (sel === "video" ? [{ getBoundingClientRect: () => videoRect }] : []),
      addEventListener() {},
    },
    CustomEvent: bridgeWindow.CustomEvent,
    CompressionStream: globalThis.CompressionStream,
    URL,
    TextEncoder,
    Uint8Array,
    btoa: (s) => Buffer.from(s, "binary").toString("base64"),
    setTimeout: () => 0,
    clearTimeout: () => {},
    setInterval: () => 0,
    console,
  }, { filename: "bridge.js" });

  // 3. Run real detector_main.js and pipe its CustomEvents straight into bridge.js -> background.js
  const { sandbox: detSandbox, emitted } = loadDetectorHarness({ href: "https://stream.example/watch/ep5" });
  const xhr = new detSandbox.XMLHttpRequest();
  xhr.open("GET", "https://cdn.example/ep5/master.m3u8");
  xhr.send();
  xhr._complete({
    status: 200,
    responseText: [
      "#EXTM3U",
      "#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1920x1080",
      "https://cdn.example/ep5/1080p.m3u8",
    ].join("\n"),
    headers: { "content-type": "application/vnd.apple.mpegurl" },
  });
  for (const detail of emitted) {
    bridgeWindow.dispatchEvent(new bridgeWindow.CustomEvent("safaricast:candidate:v1", { detail }));
  }
  await flushMicrotasks(20);

  // 4. Load real popup.js talking directly to real background.js and real bridge.js
  const popupSrc = fs.readFileSync(path.join(RESOURCES_DIR, "popup.js"), "utf8");
  const ids = [
    "shieldBtn", "shieldText", "deviceScanBtn", "content", "emptyState", "emptyRescanBtn",
    "heroSection", "heroStatus", "heroTitle", "heroMeta", "heroDomain",
    "heroCastBtn", "heroCopyBtn", "otherSection", "drawerToggle", "drawerLabel",
    "drawerArrow", "otherList", "confirmDot", "confirmStatusText",
    "confirmDeviceList", "toast",
  ];
  const elements = new Map(ids.map((id) => [id, new FakeElement("div", id)]));
  elements.get("heroCastBtn").disabled = true;

  vm.runInNewContext(popupSrc, {
    browser: {
      tabs: {
        async query() { return [{ id: 77, url: "https://stream.example/watch/ep5", title: "Integration Anime Ep 5" }]; },
        async sendMessage(_tabId, msg) {
          for (const fn of bridgeMsgListeners) {
            const res = fn(msg);
            if (res !== undefined) return await res;
          }
          return undefined;
        },
      },
      runtime: {
        sendMessage: (msg) => bgSend(msg, {}),
      },
    },
    document: {
      getElementById: (id) => elements.get(id) || null,
      createElement: (tag) => new FakeElement(tag),
    },
    window: { close() {} },
    navigator: { clipboard: { writeText: async () => {} } },
    CompressionStream: globalThis.CompressionStream,
    URL,
    TextEncoder,
    Uint8Array,
    btoa: (s) => Buffer.from(s, "binary").toString("base64"),
    setTimeout: () => 0,
    clearTimeout: () => {},
    console,
  }, { filename: "popup.js" });

  await flushMicrotasks(25);

  // Popup opens with Last Used (Bedroom TV) visibly pre-selected on one screen, 0 auto-casts
  assert.equal(openedDeepLinks.length, 0);
  assert.equal(elements.get("heroCastBtn").textContent, "Cast to Bedroom TV");

  // User switches to Living Room TV inline and taps Cast to Living Room TV
  const livingOpt = elements.get("confirmDeviceList").children.find((el) => el.textContent.includes("Living Room TV"));
  assert.ok(livingOpt, "Expected Living Room TV discovered via real background.js");
  livingOpt.click();
  await flushMicrotasks(25);
  assert.equal(elements.get("heroCastBtn").textContent, "Cast to Living Room TV");
  elements.get("heroCastBtn").click();
  await flushMicrotasks(25);

  assert.equal(openedDeepLinks.length, 1, "Confirming must trigger real bridge.js OPEN_SAFARICAST deep link");
  const u = new URL(openedDeepLinks[0]);
  assert.equal(u.protocol, "safaricast:");
  const zParam = u.searchParams.get("z");
  assert.ok(zParam, "Expected deflate-raw compressed z= deep link");
  let b64 = zParam.replace(/-/g, "+").replace(/_/g, "/");
  while (b64.length % 4) b64 += "=";
  const payload = JSON.parse(zlib.inflateRawSync(Buffer.from(b64, "base64")).toString("utf8"));
  assert.equal(payload.url, "https://cdn.example/ep5/master.m3u8");
  assert.equal(payload.title, "Integration Anime Ep 5");
  assert.equal(payload.deviceId, "tv-living");
  assert.equal(payload.deviceName, "Living Room TV");
});

function loadShieldDetectorHarness({ href = "https://www.viduki.net/1/movie/1003596", crossOriginSubframe = true } = {}) {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "detector_main.js"), "utf8");
  const emitted = [];
  const winListeners = new Map();
  const nativeCalls = {
    windowOpen: [],
    childWindowOpen: [],
    anchorClick: [],
    anchorDispatch: [],
    formSubmit: [],
    appendedNodes: [],
    scriptSrcAssigned: [],
    scriptAttrSet: [],
  };

  class FakeEventTarget {
    dispatchEvent(ev) {
      nativeCalls.anchorDispatch.push({ target: this, type: ev && ev.type });
      return true;
    }
  }

  class FakeNode extends FakeEventTarget {
    constructor(tagName = "DIV") {
      super();
      this.tagName = tagName;
      this.attributes = new Map();
      this.children = [];
      this.isConnected = true;
      this.style = {
        props: {},
        setProperty(k, v) { this.props[k] = v; },
      };
      this.innerText = "";
      this._rect = { width: 100, height: 40, top: 0, left: 0, right: 100, bottom: 40 };
      this._computedStyle = { position: "static", zIndex: "auto", opacity: "1", backgroundColor: "rgb(0, 0, 0)", pointerEvents: "auto", display: "block", visibility: "visible" };
      this._subNodes = [];
    }
    getAttribute(name) { return this.attributes.get(String(name).toLowerCase()) ?? null; }
    hasAttribute(name) { return this.attributes.has(String(name).toLowerCase()); }
    setAttribute(name, val) {
      const k = String(name).toLowerCase();
      this.attributes.set(k, String(val));
      if (this.tagName === "SCRIPT" && k === "src") {
        nativeCalls.scriptAttrSet.push(String(val));
      }
    }
    removeAttribute(name) { this.attributes.delete(String(name).toLowerCase()); }
    remove() {
      if (this.parentNode) {
        const idx = this.parentNode.children.indexOf(this);
        if (idx !== -1) this.parentNode.children.splice(idx, 1);
      }
    }
    appendChild(child) {
      child.parentNode = this;
      nativeCalls.appendedNodes.push(child);
      this.children.push(child);
      return child;
    }
    insertBefore(child) {
      child.parentNode = this;
      nativeCalls.appendedNodes.push(child);
      this.children.push(child);
      return child;
    }
    replaceChild(newChild, oldChild) {
      newChild.parentNode = this;
      nativeCalls.appendedNodes.push(newChild);
      this.children.push(newChild);
      return oldChild;
    }
    insertAdjacentElement(_pos, el) {
      el.parentNode = this;
      nativeCalls.appendedNodes.push(el);
      this.children.push(el);
      return el;
    }
    append(...nodes) {
      for (const n of nodes) {
        if (n && typeof n === "object") n.parentNode = this;
        nativeCalls.appendedNodes.push(n);
        this.children.push(n);
      }
    }
    prepend(...nodes) { this.append(...nodes); }
    after(...nodes) { this.append(...nodes); }
    before(...nodes) { this.append(...nodes); }
    getBoundingClientRect() { return this._rect; }
    querySelectorAll(sel) {
      if (sel === "script") return this.children.filter((c) => c && c.tagName === "SCRIPT");
      if (sel === "iframe") return this.children.filter((c) => c && c.tagName === "IFRAME");
      return this._subNodes;
    }
    contains() { return false; }
    closest(sel) {
      if (sel === "a[href]" && this.tagName === "A" && (this.hasAttribute("href") || this.href)) return this;
      return null;
    }
  }

  class FakeElement extends FakeNode {}

  class FakeHTMLAnchorElement extends FakeElement {
    constructor(hrefVal = "", targetVal = "") {
      super("A");
      if (hrefVal) this.setAttribute("href", hrefVal);
      if (targetVal) this.setAttribute("target", targetVal);
    }
    get href() { return this.getAttribute("href") || ""; }
    set href(v) { this.setAttribute("href", v); }
    get target() { return this.getAttribute("target") || ""; }
    set target(v) { this.setAttribute("target", v); }
    click() {
      nativeCalls.anchorClick.push({ href: this.href, target: this.target });
    }
  }

  class FakeHTMLFormElement extends FakeElement {
    constructor(actionVal = "", targetVal = "") {
      super("FORM");
      if (actionVal) this.setAttribute("action", actionVal);
      if (targetVal) this.setAttribute("target", targetVal);
    }
    get action() { return this.getAttribute("action") || ""; }
    set action(v) { this.setAttribute("action", v); }
    get target() { return this.getAttribute("target") || ""; }
    set target(v) { this.setAttribute("target", v); }
    submit() {
      nativeCalls.formSubmit.push({ action: this.action, target: this.target });
    }
    requestSubmit() {
      nativeCalls.formSubmit.push({ action: this.action, target: this.target });
    }
  }

  class FakeHTMLScriptElement extends FakeElement {
    constructor() {
      super("SCRIPT");
      this._src = "";
    }
  }
  Object.defineProperty(FakeHTMLScriptElement.prototype, "src", {
    configurable: true,
    enumerable: true,
    get() { return this._src; },
    set(v) {
      this._src = v;
      nativeCalls.scriptSrcAssigned.push(v);
    },
  });

  class FakeHTMLIFrameElement extends FakeElement {
    constructor() {
      super("IFRAME");
      this._cw = {
        open(url, target) {
          nativeCalls.childWindowOpen.push({ url, target });
          return { closed: false };
        },
      };
    }
  }
  Object.defineProperty(FakeHTMLIFrameElement.prototype, "contentWindow", {
    configurable: true,
    enumerable: true,
    get() { return this._cw; },
  });

  function FakeHTMLMediaElement() {}
  Object.defineProperty(FakeHTMLMediaElement.prototype, "src", {
    configurable: true,
    get() { return this._src || ""; },
    set(v) { this._src = v; },
  });
  function FakeHTMLTrackElement() {}
  Object.defineProperty(FakeHTMLTrackElement.prototype, "src", {
    configurable: true,
    get() { return this._src || ""; },
    set(v) { this._src = v; },
  });

  const bodyOverlays = [];
  const locationObj = new URL(href);
  const topStub = crossOriginSubframe
    ? {
        get location() {
          throw new Error("SecurityError: cross-origin");
        },
      }
    : null;

  const windowObj = {
    location: locationObj,
    innerWidth: 390,
    innerHeight: 844,
    open(url, target) {
      nativeCalls.windowOpen.push({ url, target });
      return { closed: false };
    },
    getComputedStyle(el) {
      return el && el._computedStyle ? el._computedStyle : { position: "static", zIndex: "auto", opacity: "1", backgroundColor: "rgb(0,0,0)" };
    },
    addEventListener(type, fn) {
      if (!winListeners.has(type)) winListeners.set(type, []);
      winListeners.get(type).push(fn);
    },
    dispatchEvent(ev) {
      if (ev && ev.type === "safaricast:candidate:v1") {
        emitted.push(ev.detail);
        return true;
      }
      for (const fn of winListeners.get(ev.type) || []) fn(ev);
      return true;
    },
    CustomEvent: class CustomEvent {
      constructor(type, init = {}) {
        this.type = type;
        this.detail = init.detail;
      }
    },
    XMLHttpRequest: class { open() {} send() {} addEventListener() {} },
    fetch: async () => ({ ok: true, headers: { get: () => "text/plain" }, clone() { return this; }, text: async () => "" }),
    atob: (s) => Buffer.from(s, "base64").toString("binary"),
    btoa: (s) => Buffer.from(s, "binary").toString("base64"),
    TextDecoder,
    JSON: { parse: (...args) => JSON.parse(...args), stringify: (...args) => JSON.stringify(...args) },
    EventTarget: FakeEventTarget,
    Node: FakeNode,
    Element: FakeElement,
    HTMLAnchorElement: FakeHTMLAnchorElement,
    HTMLFormElement: FakeHTMLFormElement,
    HTMLScriptElement: FakeHTMLScriptElement,
    HTMLIFrameElement: FakeHTMLIFrameElement,
    HTMLMediaElement: FakeHTMLMediaElement,
    HTMLTrackElement: FakeHTMLTrackElement,
    performance: { getEntriesByType: () => [] },
    document: {
      body: new FakeElement("BODY"),
      documentElement: new FakeElement("HTML"),
      hidden: false,
      querySelectorAll(sel) {
        if (sel === "a, div, ins") return bodyOverlays;
        return [];
      },
      addEventListener() {},
    },
    setTimeout: () => 0,
    setInterval: () => 0,
    clearTimeout: () => {},
    clearInterval: () => {},
  };
  windowObj.top = crossOriginSubframe ? topStub : windowObj;
  windowObj.window = windowObj;
  windowObj.self = windowObj;
  windowObj.globalThis = windowObj;

  const sandbox = {
    ...windowObj,
    URL: Object.assign(function FakeURL(...args) { return new URL(...args); }, {
      createObjectURL: () => "blob:https://player.example/fake",
      revokeObjectURL: () => {},
    }),
    URLSearchParams,
    Uint8Array,
    ArrayBuffer,
    TextEncoder,
    TextDecoder,
    console,
  };
  sandbox.window.URL = sandbox.URL;

  vm.runInNewContext(src, sandbox, { filename: "detector_main.js" });
  return { sandbox, emitted, nativeCalls, bodyOverlays, winListeners };
}

test("detector_main.js shield: blocks external-embed popups, iframe.contentWindow.open, synthetic anchor/form popunders, and rotating ad scripts", () => {
  const { sandbox, emitted, nativeCalls, bodyOverlays, winListeners } = loadShieldDetectorHarness({
    href: "https://www.viduki.net/1/movie/1003596",
    crossOriginSubframe: true,
  });

  // 1. window.open blocked in cross-origin embed (both third-party AND same-origin redirector)
  assert.equal(sandbox.window.open("https://sketchy-casino.xyz/go", "_blank"), null);
  assert.equal(sandbox.window.open("/out?to=ad", "_blank"), null);
  assert.equal(sandbox.window.open("about:blank", "_blank"), null);
  assert.equal(nativeCalls.windowOpen.length, 0);

  // 2. about:blank iframe.contentWindow.open escape blocked
  const blankIframe = new sandbox.HTMLIFrameElement();
  assert.equal(blankIframe.contentWindow.open("https://monetag-pop.xyz/click", "_blank"), null);
  assert.equal(nativeCalls.childWindowOpen.length, 0);

  // 3. Synthetic <a target="_blank">.click() and dispatchEvent(click) blocked
  const popAnchor = new sandbox.HTMLAnchorElement("https://sketchy-ads.top/offer", "_blank");
  popAnchor.isConnected = false;
  popAnchor.click();
  assert.equal(popAnchor.dispatchEvent({ type: "click" }), false);
  assert.equal(nativeCalls.anchorClick.length, 0);
  assert.equal(nativeCalls.anchorDispatch.length, 0);

  // 4. <form target="_blank">.submit() blocked, while same-tab form.submit() still works
  const popForm = new sandbox.HTMLFormElement("https://sketchy-ads.top/go", "_blank");
  popForm.submit();
  assert.equal(nativeCalls.formSubmit.length, 0);
  const okForm = new sandbox.HTMLFormElement("/search", "_self");
  okForm.submit();
  assert.equal(nativeCalls.formSubmit.length, 1);

  // 5. Capture-phase click guard blocks third-party _blank link in embed, allows same-origin visible link
  const clickHandlers = winListeners.get("click") || [];
  let preventedThirdParty = false;
  const thirdPartyLink = new sandbox.HTMLAnchorElement("https://random-ad.biz/promo", "_blank");
  for (const fn of clickHandlers) {
    fn({
      type: "click",
      isTrusted: true,
      target: thirdPartyLink,
      preventDefault() { preventedThirdParty = true; },
      stopImmediatePropagation() {},
    });
  }
  assert.equal(preventedThirdParty, true, "Third-party target=_blank click inside cross-origin embed must be blocked");

  let preventedSameOrigin = false;
  const sameOriginLink = new sandbox.HTMLAnchorElement("https://www.viduki.net/watch", "_blank");
  for (const fn of clickHandlers) {
    fn({
      type: "click",
      isTrusted: true,
      target: sameOriginLink,
      preventDefault() { preventedSameOrigin = true; },
      stopImmediatePropagation() {},
    });
  }
  assert.equal(preventedSameOrigin, false, "Visible same-origin user link inside embed must not be blocked");

  // 6. Rotating Monetag / PropellerAds (data-zone + tag.min.js) & Adsterra hash-path scripts blocked before fetch
  const mercuryScript = new sandbox.HTMLScriptElement();
  mercuryScript.src = "https://llvpn.com/tag.min.js";
  mercuryScript.setAttribute("data-zone", "10798788");
  sandbox.document.body.appendChild(mercuryScript);

  // Brand-new unseen rotating domain carrying data-zone (set AFTER src, caught on appendChild)
  const futureMonetag = new sandbox.HTMLScriptElement();
  futureMonetag.src = "https://unseen-rotator-2027.xyz/loader.js";
  futureMonetag.setAttribute("data-zone", "9999999");
  sandbox.document.body.appendChild(futureMonetag);

  // Adsterra 3-byte hex directory hash script set via setAttribute("src", ...)
  const adsterraScript = new sandbox.HTMLScriptElement();
  adsterraScript.setAttribute("src", "https://rotator.example/ab/cd/ef/0123456789abcdef0123456789abcdef.js");

  // Legitimate video player library MUST still load cleanly
  const hlsScript = new sandbox.HTMLScriptElement();
  hlsScript.src = "https://cdn.jsdelivr.net/npm/hls.js@latest";
  sandbox.document.body.appendChild(hlsScript);

  assert.equal(nativeCalls.appendedNodes.length, 1, "Only legitimate hls.js script may be appended");
  assert.equal(nativeCalls.appendedNodes[0], hlsScript);
  assert.equal(nativeCalls.scriptAttrSet.length, 0, "Blocked setAttribute('src', adsterra) must not pass through");

  // 7. Clickjack transparent <a> overlay removed on pointerdown even before <video> mounts,
  //    while pointer-events:none subtitle layers and faded opacity:0 player controls survive!
  const overlayAnchor = new sandbox.HTMLAnchorElement("https://www.viduki.net/out", "_blank");
  overlayAnchor._rect = { width: 390, height: 800, top: 0, left: 0, right: 390, bottom: 800 };
  overlayAnchor._computedStyle = { position: "fixed", zIndex: "2147483647", opacity: "0", backgroundColor: "transparent", pointerEvents: "auto", display: "block", visibility: "visible" };

  const captionLayer = new sandbox.Node("DIV");
  captionLayer._rect = { width: 390, height: 800, top: 0, left: 0, right: 390, bottom: 800 };
  captionLayer._computedStyle = { position: "absolute", zIndex: "1000", opacity: "1", backgroundColor: "transparent", pointerEvents: "none", display: "block", visibility: "visible" };

  const fadedControls = new sandbox.Node("DIV");
  fadedControls._rect = { width: 390, height: 800, top: 0, left: 0, right: 390, bottom: 800 };
  fadedControls._computedStyle = { position: "absolute", zIndex: "1000", opacity: "0", backgroundColor: "rgba(0,0,0,0.4)", pointerEvents: "auto", display: "block", visibility: "visible" };
  fadedControls._subNodes = [{ tagName: "BUTTON" }];

  bodyOverlays.push(overlayAnchor, captionLayer, fadedControls);
  for (const fn of winListeners.get("pointerdown") || []) fn({});
  assert.equal(overlayAnchor.style.props.display, "none");
  assert.equal(overlayAnchor.style.props["pointer-events"], "none");
  assert.equal(captionLayer.style.props.display, undefined, "pointer-events:none caption layer must NEVER be hidden");
  assert.equal(fadedControls.style.props.display, undefined, "Faded opacity:0 player controls with buttons must NEVER be hidden");

  // 7b. Verify bypasses caught: DocumentFragment script scrub, URL-object src, insertAdjacentElement, replaceChild return value, capture-phase form submit, and inserted iframe patching
  const urlObjScript = new sandbox.HTMLScriptElement();
  urlObjScript.src = new URL("https://llvpn.com/tag.min.js");
  assert.equal(urlObjScript.__safariCastBlockedScript, true, "s.src = new URL(...) must be blocked");

  const frag = new sandbox.Node("#document-fragment");
  const fragAdScript = new sandbox.HTMLScriptElement();
  fragAdScript.src = "https://unseen-frag.xyz/x.js";
  fragAdScript.setAttribute("data-zone", "42");
  frag.children.push(fragAdScript);
  fragAdScript.parentNode = frag;
  sandbox.document.body.appendChild(frag);
  assert.equal(frag.children.length, 0, "Blocked ad script inside DocumentFragment must be scrubbed before insertion");

  const adjScript = new sandbox.HTMLScriptElement();
  adjScript.src = "https://unseen-adj.xyz/x.js";
  adjScript.setAttribute("data-zone", "77");
  sandbox.document.body.insertAdjacentElement("beforeend", adjScript);
  assert.ok(!sandbox.document.body.children.includes(adjScript), "insertAdjacentElement must block ad scripts");

  const oldNode = new sandbox.Node("DIV");
  const replaceRet = sandbox.document.body.replaceChild(adjScript, oldNode);
  assert.equal(replaceRet, oldNode, "Blocked replaceChild must return oldChild per DOM spec");

  // Capture-phase submit guard blocks <form target="_blank"> native button submit
  let formPrevented = false;
  const nativeSubmitForm = new sandbox.HTMLFormElement("https://evil-submit.xyz/ad", "_blank");
  for (const fn of winListeners.get("submit") || []) {
    fn({
      type: "submit",
      target: nativeSubmitForm,
      preventDefault() { formPrevented = true; },
      stopImmediatePropagation() {},
    });
  }
  assert.equal(formPrevented, true, "Capture-phase submit listener must block target=_blank form popunder");

  // Inserted iframe gets patched even without accessing iframe.contentWindow getter beforehand
  const insertedIframe = new sandbox.HTMLIFrameElement();
  const rawChildWin = insertedIframe._cw;
  sandbox.document.body.appendChild(insertedIframe);
  assert.equal(rawChildWin.open("https://frames-bypass.xyz/pop", "_blank"), null, "Appended iframe child window must be patched immediately");
  assert.equal(nativeCalls.childWindowOpen.length, 0);

  const blockReasons = new Set(emitted.filter((e) => e.kind === "shield_block").map((e) => e.reason));
  assert.ok(blockReasons.has("popunder"));
  assert.ok(blockReasons.has("iframe_popunder"));
  assert.ok(blockReasons.has("anchor_popunder"));
  assert.ok(blockReasons.has("anchor_dispatch_popunder"));
  assert.ok(blockReasons.has("form_popunder"));
  assert.ok(blockReasons.has("click_hijack"));
  assert.ok(blockReasons.has("ad_script"));
  assert.ok(blockReasons.has("clickjack_overlay"));

  // 8. Disabling Shield via SET_SHIELD allows window.open again cleanly
  sandbox.window.dispatchEvent(new sandbox.CustomEvent("safaricast:cmd:v1", { detail: { type: "SET_SHIELD", enabled: false } }));
  assert.ok(sandbox.window.open("https://example.com/ok", "_blank"));
  assert.equal(nativeCalls.windowOpen.length, 1);
});

test("detector_main.js shield: top-level frame preserves legitimate user links, downloads, same-origin popups, and safaricast:// deep links", () => {
  const { sandbox, nativeCalls } = loadShieldDetectorHarness({
    href: "https://example.org/movie/123",
    crossOriginSubframe: false,
  });

  // Same-origin window.open works in top frame; third-party popup is blocked
  assert.ok(sandbox.window.open("/watch-party", "_blank"));
  assert.equal(sandbox.window.open("https://sketchy-ads.xyz/pop", "_blank"), null);
  assert.equal(nativeCalls.windowOpen.length, 1);

  // safaricast:// deep link anchor click is NEVER blocked
  const castLink = new sandbox.HTMLAnchorElement("safaricast://cast?z=abc", "");
  castLink.isConnected = false;
  castLink.click();
  assert.equal(nativeCalls.anchorClick.length, 1);

  // Same-origin <a download>, blob: download, and data: download all work in top frame
  const dlLink = new sandbox.HTMLAnchorElement("/export.json", "_blank");
  dlLink.setAttribute("download", "export.json");
  dlLink.click();
  const blobDl = new sandbox.HTMLAnchorElement("blob:https://example.org/550e8400-e29b-41d4-a716-446655440000", "");
  blobDl.setAttribute("download", "report.csv");
  blobDl.isConnected = false;
  blobDl.click();
  const dataDl = new sandbox.HTMLAnchorElement("data:text/plain;charset=utf-8,hello", "");
  dataDl.setAttribute("download", "hello.txt");
  dataDl.isConnected = false;
  dataDl.click();
  assert.equal(nativeCalls.anchorClick.length, 4, "Same-origin, blob:, and data: downloads must all succeed in top frame");

  // Synthetic detached third-party <a target="_blank">.click() IS blocked even in top frame
  const popAnchor = new sandbox.HTMLAnchorElement("https://evil-pop.biz/ad", "_blank");
  popAnchor.isConnected = false;
  popAnchor.click();
  assert.equal(nativeCalls.anchorClick.length, 4);
});

test("background.js + ubo_ads.json: static DNR rules cover external-embed ad hosts, compiler supports uBO from=, and GET_SHIELD_STATE checks tab host", async () => {
  const rulesPath = path.join(RESOURCES_DIR, "rules/ubo_ads.json");
  const rules = JSON.parse(fs.readFileSync(rulesPath, "utf8"));
  const bgSrc = fs.readFileSync(path.join(RESOURCES_DIR, "background.js"), "utf8");
  const countMatch = bgSrc.match(/const STATIC_CORE_RULE_COUNT = (\d+);/);
  assert.ok(countMatch, "Expected STATIC_CORE_RULE_COUNT in background.js");
  assert.equal(Number(countMatch[1]), rules.length, "STATIC_CORE_RULE_COUNT must match ubo_ads.json length");

  const ids = new Set(rules.map((r) => r.id));
  assert.equal(ids.size, rules.length, "All DNR rule IDs must be unique");
  const filters = new Set(rules.map((r) => r.condition.urlFilter));
  assert.ok(filters.has("||llvpn.com^"), "Must block viduki mercury.js Monetag domain llvpn.com");
  assert.ok(filters.has("||fubuki-rybbit.com^"), "Must block embed tracker fubuki-rybbit.com");
  assert.ok(filters.has("/pfe/current/tag.min.js"), "Must block Monetag tag.min.js path");
  assert.ok(filters.has("/ntfc.php"), "Must block PropellerAds ntfc.php path");

  // Exercise real parseABPLineToDNR in background.js via updateFilterLists mock
  const installedDynamic = [];
  const storageData = {};
  const listeners = { onMessage: [] };
  const sandbox = {
    browser: {
      storage: {
        local: {
          async get(k) { return { [k]: storageData[k] }; },
          async set(obj) { Object.assign(storageData, obj); },
        },
      },
      declarativeNetRequest: {
        async getDynamicRules() { return []; },
        async updateDynamicRules({ addRules = [] }) { installedDynamic.push(...addRules); },
      },
      action: { setBadgeText() {}, setBadgeBackgroundColor() {} },
      tabs: {
        onRemoved: { addListener() {} },
        onUpdated: { addListener() {} },
        async sendMessage() {},
      },
      runtime: {
        onMessage: { addListener(fn) { listeners.onMessage.push(fn); } },
      },
    },
    URL,
    URLSearchParams,
    Map,
    Set,
    Date,
    Math,
    Promise,
    setTimeout: () => 0,
    clearTimeout: () => {},
    console,
    fetch: async () => ({
      ok: true,
      text: async () => [
        "||poprotator.xyz^$script,3p,from=viduki.net|vidrock.to",
        "||scopedwild.xyz^$script,from=vidrock.*",
        "||mixedwild.xyz^$script,from=vidrock.*|~good.com",
        "||droppedexc.xyz^$script,from=~safe.*|~other.com",
        "||safariinvalid.xyz^$script,from=example.com|~sub.example.com",
        "||globalbad.xyz^$popup",
      ].join("\n"),
    }),
  };
  vm.runInNewContext(bgSrc, sandbox, { filename: "background.js" });
  await new Promise((r) => setTimeout(r, 20));

  const fromRule = installedDynamic.find((r) => r.condition.urlFilter === "||poprotator.xyz^");
  assert.ok(fromRule, "Modern uBO from= rule must compile into DNR initiatorDomains");
  assert.deepEqual(Array.from(fromRule.condition.initiatorDomains), ["viduki.net", "vidrock.to"]);
  assert.equal(fromRule.condition.domainType, "thirdParty");

  assert.equal(installedDynamic.find((r) => r.condition.urlFilter === "||scopedwild.xyz^"), undefined, "Wildcard-only from= rule must be dropped");
  assert.equal(installedDynamic.find((r) => r.condition.urlFilter === "||mixedwild.xyz^"), undefined, "Mixed wildcard positive + negation from= must be dropped rather than widening to global block");
  assert.equal(installedDynamic.find((r) => r.condition.urlFilter === "||droppedexc.xyz^"), undefined, "Rule with dropped wildcard exclusion must be dropped");
  assert.equal(installedDynamic.find((r) => r.condition.urlFilter === "||safariinvalid.xyz^"), undefined, "Rule combining initiatorDomains + excludedInitiatorDomains must be dropped for Safari DNR compatibility");

  const popupRule = installedDynamic.find((r) => r.condition.urlFilter === "||globalbad.xyz^");
  assert.ok(popupRule, "$popup rule must compile as thirdParty subresource block");
  assert.equal(popupRule.condition.domainType, "thirdParty");

  // GET_SHIELD_STATE: enabled by default on external embed, respects pausing parent tab host
  const callMsg = async (msg, sender) => {
    for (const fn of listeners.onMessage) {
      const res = fn(msg, sender);
      if (res !== undefined) return await res;
    }
    return undefined;
  };
  const defState = await callMsg(
    { type: "GET_SHIELD_STATE", host: "www.viduki.net" },
    { tab: { id: 1, url: "https://1waves.gd/movies/1003596?streaming=true" }, frameId: 5 }
  );
  assert.equal(defState.enabled, true);

  await callMsg({ type: "TOGGLE_SHIELD", host: "1waves.gd", tabId: 1 }, {});
  const pausedEmbed = await callMsg(
    { type: "GET_SHIELD_STATE", host: "www.viduki.net" },
    { tab: { id: 1, url: "https://1waves.gd/movies/1003596?streaming=true" }, frameId: 5 }
  );
  assert.equal(pausedEmbed.enabled, false, "Pausing Shield on parent host must also pause its subframes");
});

test("bridge.js: mounts Cast button inside active modal <dialog> with Top Layer popover, prefers modal iframe over background video, and rescues host on dialog close", async () => {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "bridge.js"), "utf8");
  const messageListeners = [];
  const docListeners = [];
  const winListeners = [];
  const intervals = [];
  let mutationCb = null;
  const docElement = new FakeElement("html");
  const docBody = new FakeElement("body");
  docElement.appendChild(docBody);

  // Track popover lifecycle & deep-link anchor parents
  let throwOnShowPopover = false;
  let showPopoverCalls = 0;
  let hidePopoverCalls = 0;
  const deepLinkAnchors = [];
  const createElement = (tag) => {
    const el = new FakeElement(tag);
    el._popoverOpen = false;
    el.isConnected = true;
    const origAppend = el.appendChild.bind(el);
    el.appendChild = (child) => {
      if (child.parentNode && child.parentNode !== el && Array.isArray(child.parentNode.children)) {
        const idx = child.parentNode.children.indexOf(child);
        if (idx !== -1) child.parentNode.children.splice(idx, 1);
        child._popoverOpen = false; // Spec: moving an open popover in DOM closes it
      }
      child.parentNode = el;
      child.isConnected = true;
      return origAppend(child);
    };
    el.hasAttribute = (k) => el.attributes.has(k);
    el.removeAttribute = (k) => el.attributes.delete(k);
    el.matches = (sel) => sel === ":popover-open" && el._popoverOpen;
    el.showPopover = () => {
      showPopoverCalls += 1;
      if (throwOnShowPopover) throw new Error("InvalidStateError");
      el._popoverOpen = true;
    };
    el.hidePopover = () => {
      hidePopoverCalls += 1;
      el._popoverOpen = false;
    };
    if (String(tag).toLowerCase() === "a") {
      const baseClick = el.click.bind(el);
      el.click = () => {
        if (el.href && el.href.startsWith("safaricast://")) {
          deepLinkAnchors.push({ href: el.href, parent: el.parentNode, hidden: el.hidden });
        }
        baseClick();
      };
    }
    return el;
  };

  const patchContainer = (container) => {
    const baseAppend = container.appendChild.bind(container);
    container.appendChild = (child) => {
      if (child.parentNode && child.parentNode !== container && Array.isArray(child.parentNode.children)) {
        const idx = child.parentNode.children.indexOf(child);
        if (idx !== -1) child.parentNode.children.splice(idx, 1);
        child._popoverOpen = false;
      }
      child.parentNode = container;
      child.isConnected = true;
      return baseAppend(child);
    };
    container.hasAttribute = (k) => container.attributes.has(k);
  };
  patchContainer(docElement);
  patchContainer(docBody);

  // Obscured background promo <video> outside modal <dialog> (like 1waves.gd's festival video)
  const bgPromoVideo = {
    getBoundingClientRect: () => ({ top: 420, left: 10, right: 380, bottom: 700, width: 370, height: 280 }),
  };

  // Active player <iframe> inside <dialog id="streaming">
  const modalIframe = {
    getAttribute: (k) => (k === "src" ? "https://www.viduki.net/1/movie/1003596" : ""),
    getBoundingClientRect: () => ({ top: 24, left: 16, right: 374, bottom: 226, width: 358, height: 202 }),
  };

  const streamingDialog = new FakeElement("dialog", "streaming");
  streamingDialog.setAttribute("open", "");
  patchContainer(streamingDialog);
  streamingDialog.querySelectorAll = (sel) => (sel === "iframe" ? [modalIframe] : []);

  const earlierDialog = new FakeElement("dialog", "earlier-in-dom");
  patchContainer(earlierDialog);
  earlierDialog.querySelectorAll = (sel) => (sel === "iframe" ? [modalIframe] : []);

  let activeModals = [streamingDialog];

  const browser = {
    runtime: {
      onMessage: { addListener: (fn) => messageListeners.push(fn) },
      async sendMessage(msg) {
        if (msg.type === "GET_SHIELD_STATE") return { enabled: true };
        if (msg.type === "GET_OVERLAY_STATE") {
          return {
            type: "OVERLAY_STATE",
            topStream: {
              url: "https://cdn.viduki.net/movie/master.m3u8",
              referer: "https://www.viduki.net/1/movie/1003596",
              title: "Avengers: Doomsday",
              format: "HLS",
              resolution: "1080p",
              duration: 9000,
              contentType: "application/x-mpegurl",
            },
            subtitles: [],
            embeddedSegments: [],
            chapterTrackUrl: "",
            device: null,
          };
        }
        if (msg.type === "GET_CAST_DEVICES" || msg.type === "DISCOVER_DEVICES") {
          return { devices: [{ id: "tv-1", name: "Living Room TV", model: "Google TV" }], lastDevice: { id: "tv-1", name: "Living Room TV" }, error: "" };
        }
        if (msg.type === "SAVE_LAST_DEVICE") return { ok: true };
        return {};
      },
    },
  };

  const windowObj = {
    innerWidth: 390,
    innerHeight: 844,
    location: new URL("https://1waves.gd/movies/1003596-avengers-doomsday?streaming=true"),
    addEventListener(type, fn, opts) { winListeners.push({ type, fn, opts }); },
    dispatchEvent() {},
    CustomEvent: class CustomEvent { constructor(t, i) { this.type = t; this.detail = i?.detail; } },
  };
  windowObj.top = windowObj;
  windowObj.window = windowObj;

  const sandbox = {
    browser,
    window: windowObj,
    location: windowObj.location,
    navigator: { userAgent: "TestSafari" },
    MutationObserver: class {
      constructor(cb) { mutationCb = cb; }
      observe() {}
      disconnect() {}
    },
    document: {
      title: "Avengers: Doomsday",
      cookie: "",
      hidden: false,
      documentElement: docElement,
      head: docElement,
      body: docBody,
      createElement,
      querySelector: () => null,
      querySelectorAll: (sel) => {
        if (sel === "dialog:modal") return activeModals;
        if (sel === "video") return [bgPromoVideo];
        if (sel === "iframe") return [modalIframe];
        return [];
      },
      addEventListener(type, fn, opts) { docListeners.push({ type, fn, opts }); },
    },
    CustomEvent: windowObj.CustomEvent,
    URL,
    TextEncoder,
    btoa: (s) => Buffer.from(s, "binary").toString("base64"),
    setTimeout: () => 0,
    clearTimeout: () => {},
    setInterval: (fn) => { intervals.push(fn); return 0; },
    console,
  };

  vm.runInNewContext(src, sandbox, { filename: "bridge.js" });
  await flushMicrotasks(15);

  // Verify capture-phase registration for non-bubbling dialog "close" and "cancel" events
  assert.ok(docListeners.some((l) => l.type === "close" && l.opts === true), "dialog close listener MUST use capture phase");
  assert.ok(docListeners.some((l) => l.type === "cancel" && l.opts === true), "dialog cancel listener MUST use capture phase");

  // 1. Host uses autonomous custom tag, injects ::backdrop suppression style, mounts INSIDE <dialog id="streaming">, and opens popover
  const backdropStyle = docElement.children.find((c) => c.id === "safaricast-overlay-host-style");
  assert.ok(backdropStyle && backdropStyle.textContent.includes("#safaricast-video-overlay-host::backdrop"), "Must suppress light-DOM ::backdrop on overlay host");

  const hostEl = streamingDialog.children.find((c) => c.id === "safaricast-video-overlay-host");
  assert.ok(hostEl, "Overlay host must be mounted inside the active modal <dialog>");
  assert.equal(hostEl.tagName, "SAFARICAST-OVERLAY-HOST", "Host tag must not match site dialog > div selectors");
  assert.equal(hostEl.getAttribute("popover"), "manual");
  assert.equal(hostEl._popoverOpen, true, "showPopover() must promote host into Top Layer above modal <dialog>");
  assert.ok(hostEl.style.cssText.includes("all:initial !important"), "Host must reset inherited/site CSS via all:initial !important");

  // 2. Cast button must position over modalIframe (top=24 -> 36px), NOT obscured bgPromoVideo (top=420 -> 432px)
  const wrap = hostEl._shadow.querySelector(".sc-wrap");
  assert.ok(wrap.classList.contains("visible"), "Floating Cast button must be visible");
  assert.equal(wrap.style.top, "36px", "Cast button must anchor to modal iframe, not background promo video");
  assert.equal(wrap.style.left, "28px");

  // 3. Out-of-DOM-order modal dialogs: earlierDialog is BEFORE streamingDialog in DOM, but opened SECOND -> must mount into earlierDialog!
  earlierDialog.setAttribute("open", "");
  activeModals = [earlierDialog, streamingDialog]; // DOM order puts earlierDialog first
  mutationCb([{ target: earlierDialog }]);
  assert.equal(hostEl.parentNode, earlierDialog, "Host must mount into most recently opened modal dialog even when earlier in DOM order");
  assert.equal(hostEl._popoverOpen, true);

  // 4. Re-opening dialog without close event (open attribute re-added) forces hide+show re-promotion above dialog
  const beforeShow = showPopoverCalls;
  const beforeHide = hidePopoverCalls;
  mutationCb([{ target: earlierDialog }]);
  assert.ok(hidePopoverCalls > beforeHide && showPopoverCalls > beforeShow, "Re-opened dialog must re-promote popover to Top Layer");

  // 5. Clicking Cast opens confirmation modal (re-promoting popover) and confirming appends <a href="safaricast://"> INSIDE active modal dialog (non-inert)
  const beforeModalShow = showPopoverCalls;
  hostEl._shadow.querySelector(".sc-cast-btn").click();
  await flushMicrotasks(20);
  assert.ok(showPopoverCalls > beforeModalShow, "openConfirmModal must re-promote popover above any site popovers");
  hostEl._shadow.querySelector(".sc-btn-confirm").click();
  await flushMicrotasks(10);
  assert.equal(deepLinkAnchors.length, 1);
  assert.equal(deepLinkAnchors[0].parent, earlierDialog, "Deep-link anchor must append inside active modal <dialog> so modal inertness never blocks activation");
  assert.equal(deepLinkAnchors[0].hidden, true, "Deep-link anchor must have hidden=true to avoid Tailwind space-y selectors");

  // 6. Dismissing via close button (×) tears down popover and moves host back to documentElement
  hostEl._shadow.querySelector(".sc-close").click();
  assert.equal(hostEl.parentNode, docElement, "Dismissing Cast pill must rescue host back to documentElement");
  assert.equal(hostEl.hasAttribute("popover"), false);
  assert.equal(hostEl._popoverOpen, false);

  // 7. Reset via SPA_RESET + re-show, then close all modal dialogs via capture-phase close event
  for (const fn of messageListeners) fn({ type: "SPA_RESET" });
  activeModals = [streamingDialog];
  for (const fn of messageListeners) {
    fn({
      type: "OVERLAY_STATE",
      topStream: {
        url: "https://cdn.viduki.net/movie/master.m3u8",
        referer: "https://www.viduki.net/1/movie/1003596",
        title: "Avengers: Doomsday",
        format: "HLS",
      },
      subtitles: [],
    });
  }
  assert.equal(hostEl.parentNode, streamingDialog);
  activeModals = [];
  for (const l of docListeners.filter((x) => x.type === "close")) l.fn({});
  assert.equal(hostEl.parentNode, docElement, "Host must return to documentElement once modal closes");
  assert.equal(hostEl.hasAttribute("popover"), false);
  assert.equal(hostEl._popoverOpen, false);

  // 8. Defensive fallback: if showPopover() throws, remove [popover] and retain all:initial !important reset
  throwOnShowPopover = true;
  activeModals = [streamingDialog];
  for (const fn of messageListeners) fn({ type: "RESCAN" });
  assert.equal(hostEl.parentNode, streamingDialog, "Host must still mount inside modal <dialog> when showPopover throws");
  assert.equal(hostEl.hasAttribute("popover"), false, "Failed showPopover must remove [popover] so host never gets display:none");
  assert.ok(hostEl.style.cssText.includes("all:initial !important"), "Fallback HOST_CSS_BASE must keep all:initial !important");

  // 9. Unmounted/detached <dialog> is rescued unconditionally on interval tick even if dismissed
  hostEl.isConnected = false;
  activeModals = [];
  for (const fn of intervals) fn();
  assert.equal(hostEl.parentNode, docElement, "Detached host inside unmounted React <dialog> must be rescued back to documentElement");
});

test("detector_main.js: native iPhone <video src='...m3u8'> prefetches and inlines tokenized media manifests and extracts duration", async () => {
  const playlistBody = [
    "#EXTM3U",
    "#EXT-X-VERSION:3",
    "#EXT-X-TARGETDURATION:6",
    "#EXTINF:6.0,",
    "seg_001.ts?s=abc",
    "#EXTINF:6.0,",
    "seg_002.ts?s=abc",
    "#EXT-X-ENDLIST",
  ].join("\n");

  const fetchedUrls = [];
  const { sandbox, emitted } = loadDetectorHarness({
    href: "https://embed.example/movie/123",
    fetchImpl: async (url) => {
      fetchedUrls.push(url);
      return {
        ok: true,
        status: 200,
        url,
        headers: { get: (k) => (k.toLowerCase() === "content-type" ? "application/vnd.apple.mpegurl" : null) },
        text: async () => playlistBody,
      };
    },
  });

  const tokenizedUrl = "https://cdn.example/vd/ck1SRnVJWTR0RkVUTUFUal96YjdUQTpGQU1BTnVo/index-1080p.m3u8?s=s1.1798854132.4.ZoN8yvvEWb_KLP3KOWQwwT";
  const video = new sandbox.HTMLVideoElement();
  video.src = tokenizedUrl;
  // Second assignment of the same URL must be deduplicated (no duplicate prefetch)
  video.src = tokenizedUrl;
  await new Promise((r) => setTimeout(r, 20));

  assert.equal(fetchedUrls.length, 1, "Native <video src='.m3u8'> must prefetch manifest exactly once");
  const prefetchedEvt = emitted.find((e) => e.kind === "video" && e.source === "fetch" && e.inlineManifest);
  assert.ok(prefetchedEvt, "Tokenized native iPhone HLS playlist must emit inlineManifest");
  assert.equal(prefetchedEvt.inlineManifest, playlistBody);
  assert.equal(prefetchedEvt.duration, 12);
  assert.equal(prefetchedEvt.isMedia, true);

  // Live HLS media playlist (no #EXT-X-ENDLIST) must retry 403 with credentials and MUST NOT emit inlineManifest
  const liveBody = [
    "#EXTM3U",
    "#EXT-X-VERSION:3",
    "#EXT-X-MEDIA-SEQUENCE:401",
    "#EXTINF:4.0,",
    "live_401.ts?s=xyz",
    "#EXTINF:4.0,",
    "live_402.ts?s=xyz",
  ].join("\n");
  const liveAttempts = [];
  const { sandbox: liveSandbox, emitted: liveEmitted } = loadDetectorHarness({
    href: "https://live.example/channel/1",
    fetchImpl: async (url, opts) => {
      liveAttempts.push({ url, credentials: opts && opts.credentials });
      if (!opts || opts.credentials !== "include") {
        return { ok: false, status: 403, url, headers: { get: () => null }, text: async () => "Forbidden" };
      }
      return {
        ok: true,
        status: 200,
        url,
        headers: { get: () => "application/vnd.apple.mpegurl" },
        text: async () => liveBody,
      };
    },
  });
  const liveVideo = new liveSandbox.HTMLVideoElement();
  liveVideo.src = "https://cdn.live.example/ch1/index.m3u8?token=abcdefgh1234567890";
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(liveAttempts.length, 2, "403 must retry once with credentials:'include'");
  assert.equal(liveAttempts[1].credentials, "include");
  const liveEvt = liveEmitted.find((e) => e.kind === "video" && e.source === "fetch");
  assert.ok(liveEvt, "Live playlist metadata must still be emitted");
  assert.equal(liveEvt.inlineManifest, "", "Live HLS playlist without #EXT-X-ENDLIST must NEVER be inlined statically");
  assert.equal(liveEvt.duration, 8);
});

test("detector_main.js: feature-length 240KB fMP4 VOD manifest is prefetched/inlined and fetch+perf does not double-fetch", async () => {
  // Build a realistic ~240 KB 2.5-hour fMP4 VOD playlist (1,500 6s segments + #EXT-X-MAP)
  const longToken = "ck1SRnVJWTR0RkVUTUFUal96YjdUQTpGQU1BTnVoTlpVM2ZJTWFqeXhZMVRHNFRUbjdZcFJSOG8wY0FNLXM5emMw";
  const lines = [
    "#EXTM3U",
    "#EXT-X-TARGETDURATION:6",
    "#EXT-X-PLAYLIST-TYPE:VOD",
    "#EXT-X-VERSION:6",
    "#EXT-X-MEDIA-SEQUENCE:1",
    `#EXT-X-MAP:URI="https://segments.example/vd/${longToken}/init-1080p.mp4"`,
  ];
  for (let i = 1; i <= 1500; i++) {
    lines.push("#EXTINF:6.000,");
    lines.push(`https://segments.example/vd/${longToken}/seg-${i}-s1080p-v1-a1.m4s`);
  }
  lines.push("#EXT-X-ENDLIST");
  const largeVodManifest = lines.join("\n");
  assert.ok(largeVodManifest.length > 220000 && largeVodManifest.length < 300000, `Fixture should be ~240KB, got ${largeVodManifest.length}`);

  // 1. Native <video src> with 240KB VOD fMP4 playlist -> must prefetch and emit full inlineManifest
  const nativeFetched = [];
  const { sandbox: s1, emitted: e1 } = loadDetectorHarness({
    href: "https://player.example/movie/999",
    fetchImpl: async (url) => {
      nativeFetched.push(url);
      return {
        ok: true,
        status: 200,
        url,
        headers: { get: (k) => (k.toLowerCase() === "content-type" ? "application/vnd.apple.mpegurl" : String(largeVodManifest.length)) },
        text: async () => largeVodManifest,
      };
    },
  });
  const tokenizedUrl = "https://manifest.example/vd/tokenpath1234567890abcdef123456/index-1080p.m3u8?s=s1.1798855109.4.hFbUl2V9ymdKQ05RFSnRZz";
  const v = new s1.HTMLVideoElement();
  v.src = tokenizedUrl;
  await new Promise((r) => setTimeout(r, 25));

  assert.equal(nativeFetched.length, 1);
  const inlineEvt = e1.find((x) => x.kind === "video" && x.inlineManifest && x.inlineManifest.length === largeVodManifest.length);
  assert.ok(inlineEvt, "240KB feature-length VOD .m3u8 must be inlined (not dropped by old 160KB cap)");
  assert.equal(inlineEvt.duration, 9000);

  // 2. When page JS starts fetching a manifest via window.fetch(), an in-flight 'perf' entry must NOT double-fetch,
  // while a HEAD probe must NOT block prefetchNativeVideoManifest!
  let rawGetCalls = 0;
  let resolveInFlightFetch = null;
  const { sandbox: s2, emitted: e2 } = loadDetectorHarness({
    href: "https://player.example/movie/999",
    fetchImpl: async (url, init) => {
      const m = String((init && init.method) || "GET").toUpperCase();
      if (m === "HEAD") {
        return { ok: true, status: 200, url, headers: { get: () => "application/vnd.apple.mpegurl" }, text: async () => "" };
      }
      rawGetCalls += 1;
      if (rawGetCalls === 1) {
        await new Promise((r) => { resolveInFlightFetch = r; });
      }
      const bodyBuf = new TextEncoder().encode(largeVodManifest).buffer;
      return {
        ok: true,
        status: 200,
        url,
        headers: { get: (k) => (k.toLowerCase() === "content-type" ? "application/vnd.apple.mpegurl" : null) },
        clone() {
          return {
            arrayBuffer: async () => bodyBuf.slice(0),
            text: async () => largeVodManifest,
          };
        },
        text: async () => largeVodManifest,
      };
    },
  });
  const fetchPromise = s2.window.fetch(tokenizedUrl);
  // While fetch is still in-flight (plaintextManifestUrls not yet populated), video.src must be skipped via seenNetworkPlaylistUrls
  const v2 = new s2.HTMLVideoElement();
  v2.src = tokenizedUrl;
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(rawGetCalls, 1, "In-flight window.fetch() must prevent duplicate prefetch via seenNetworkPlaylistUrls");
  resolveInFlightFetch();
  await fetchPromise;
  await new Promise((r) => setTimeout(r, 20));
  assert.ok(e2.some((x) => x.kind === "video" && x.source === "fetch" && x.inlineManifest === largeVodManifest));

  // A HEAD probe on a distinct URL must NOT block subsequent native <video src> prefetch
  const headUrl = "https://manifest.example/vd/tokenpath1234567890abcdef123456/other-1080p.m3u8?s=s1.1798855109.4.OtherToken12345678";
  await s2.window.fetch(headUrl, { method: "HEAD" });
  const vHead = new s2.HTMLVideoElement();
  vHead.src = headUrl;
  await new Promise((r) => setTimeout(r, 25));
  assert.equal(rawGetCalls, 2, "HEAD probe must NOT block native <video src> GET prefetch");
});

test("detector_main.js + background.js: native master.m3u8 prefetches best child, preserves isMedia/source across dom_video, and absolutizes subdirectory child URIs", async () => {
  const masterUrl = "https://cdn.example/vod/master.m3u8?token=abc1234567890def";
  const child480Url = "https://cdn.example/vod/480p/index.m3u8?token=abc1234567890def";
  const child1080Url = "https://cdn.example/vod/1080p/index.m3u8?token=abc1234567890def";
  const masterBody = [
    "#EXTM3U",
    "#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=854x480",
    "480p/index.m3u8?token=abc1234567890def",
    "#EXT-X-STREAM-INF:BANDWIDTH=5500000,RESOLUTION=1920x1080",
    "1080p/index.m3u8?token=abc1234567890def",
  ].join("\n");
  const child1080Body = [
    "#EXTM3U",
    "#EXT-X-VERSION:6",
    "#EXT-X-TARGETDURATION:6",
    '#EXT-X-MAP:URI="init.mp4"',
    "#EXTINF:6.0,",
    "seg-1.m4s",
    "#EXT-X-ENDLIST",
  ].join("\n");
  const child480Body = [
    "#EXTM3U",
    "#EXT-X-VERSION:6",
    "#EXT-X-TARGETDURATION:6",
    '#EXT-X-MAP:URI="init480.mp4"',
    "#EXTINF:6.0,",
    "seg480-1.m4s",
    "#EXT-X-ENDLIST",
  ].join("\n");

  const fetched = [];
  const { sandbox, emitted } = loadDetectorHarness({
    href: "https://player.example/watch/1",
    fetchImpl: async (url) => {
      fetched.push(url);
      const body = url === masterUrl ? masterBody : child1080Body;
      return {
        ok: true,
        status: 200,
        url,
        headers: { get: () => "application/vnd.apple.mpegurl" },
        text: async () => body,
      };
    },
  });
  const v = new sandbox.HTMLVideoElement();
  v.src = masterUrl;
  await new Promise((r) => setTimeout(r, 30));

  assert.equal(fetched[0], masterUrl);
  assert.equal(fetched[1], child1080Url, "Native master.m3u8 must prefetch highest-resolution child variant (1080p) first");
  assert.equal(new Set(fetched).size, fetched.length, "Must never double-fetch any variant URL");
  const childEvt = emitted.find((e) => e.kind === "video" && e.url === child1080Url && e.inlineManifest);
  assert.ok(childEvt, "1080p child variant must emit inlineManifest");
  assert.equal(childEvt.height, 1080);

  // Feed master + 1080p child + subsequent passive dom_video + lower-res 480p child into real background.js
  const { send } = loadBackgroundHarness();
  const sender = { tab: { id: 88 }, frameId: 0 };
  const masterEvt = emitted.find((e) => e.kind === "video" && e.url === masterUrl && e.isMaster);
  await send({ type: "VIDEO_CANDIDATE", candidate: { ...masterEvt, frameUrl: "https://player.example/watch/1", referer: "https://player.example/watch/1" } }, sender);
  await send({ type: "VIDEO_CANDIDATE", candidate: { ...childEvt, frameUrl: "https://player.example/watch/1", referer: "https://player.example/watch/1" } }, sender);
  // Simulate loadedmetadata / 6s scanDOMVideos emitting passive dom_video with isMedia: false & inlineManifest: ""
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: { url: child1080Url, source: "dom_video", isMedia: false, isMaster: false, inlineManifest: "", frameUrl: "https://player.example/watch/1", referer: "https://player.example/watch/1" },
  }, sender);
  // Also simulate a 480p child arriving later — must NOT overwrite 1080p inlineManifest on master!
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: { url: child480Url, source: "fetch", isMedia: true, isMaster: false, height: 480, inlineManifest: child480Body, frameUrl: "https://player.example/watch/1", referer: "https://player.example/watch/1" },
  }, sender);

  const res = await send({ type: "GET_TAB_STREAMS", tabId: 88 }, sender);
  const topMaster = res.streams.find((s) => s.url === masterUrl);
  assert.ok(topMaster, "Expected master stream in ranked list");
  assert.ok(topMaster.inlineManifest.includes('URI="https://cdn.example/vod/1080p/init.mp4"'), "Propagated inlineManifest must absolutize #EXT-X-MAP relative URI against child URL");
  assert.ok(topMaster.inlineManifest.includes("https://cdn.example/vod/1080p/seg-1.m4s"), "Propagated inlineManifest must absolutize segment URI against child URL");
  assert.ok(!topMaster.inlineManifest.includes("seg480-1.m4s"), "Lower-res 480p child must NOT overwrite 1080p inlineManifest on master");
});

test("popup.js: large 240KB inlineManifest compresses to tiny z= deep link and strips cleanly if CompressionStream is unavailable", async () => {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "popup.js"), "utf8");
  const longToken = "ck1SRnVJWTR0RkVUTUFUal96YjdUQTpGQU1BTnVoTlpVM2ZJTWFqeXhZMVRHNFRUbjdZcFJSOG8wY0FNLXM5emMw";
  const lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:6", "#EXT-X-PLAYLIST-TYPE:VOD"];
  for (let i = 1; i <= 1500; i++) {
    lines.push("#EXTINF:6.000,");
    lines.push(`https://segments.example/vd/${longToken}/seg-${i}-s1080p-v1-a1.m4s`);
  }
  lines.push("#EXT-X-ENDLIST");
  const bigManifest = lines.join("\n");
  assert.ok(bigManifest.length > 220000, `Expected >220KB manifest, got ${bigManifest.length}`);

  async function runEncode(withCompression) {
    const sentTabMessages = [];
    const elements = new Map();
    const getOrCreate = (id) => {
      if (!elements.has(id)) elements.set(id, new FakeElement("div", id));
      return elements.get(id);
    };
    const sandbox = {
      browser: {
        tabs: {
          query: async () => [{ id: 5, url: "https://site.example/watch" }],
          sendMessage: async (_tid, msg) => { sentTabMessages.push(msg); return { opened: true }; },
        },
        runtime: {
          sendMessage: async (msg) => {
            if (msg.type === "DISCOVER_DEVICES") {
              return { devices: [{ id: "tv-1", name: "TV", model: "Chromecast" }], lastDevice: { id: "tv-1", name: "TV" } };
            }
            if (msg.type === "GET_TAB_STREAMS") {
              return {
                shieldEnabled: true, shieldBlocked: 0, hiddenAdCount: 0,
                subtitles: [], embeddedSegments: [], chapterTrackUrl: "",
                streams: [{
                  url: "https://manifest.example/index.m3u8?s=s1.1798855109.4.hFbUl2V9ymdKQ05RFSnRZz",
                  title: "Feature Film",
                  format: "HLS",
                  resolution: "1080p",
                  duration: 9000,
                  host: "manifest.example",
                  contentType: "application/x-mpegurl",
                  inlineManifest: bigManifest,
                }],
              };
            }
            return { ok: true };
          },
        },
      },
      document: {
        getElementById: (id) => getOrCreate(id),
        createElement: (tag) => new FakeElement(tag),
      },
      window: { close: () => {} },
      navigator: { clipboard: { writeText: async () => {} } },
      URL,
      TextEncoder,
      btoa: (s) => Buffer.from(s, "binary").toString("base64"),
      setTimeout,
      clearTimeout,
      console,
      ...(withCompression ? { CompressionStream } : {}),
    };
    vm.runInNewContext(src, sandbox, { filename: "popup.js" });
    await new Promise((r) => setTimeout(r, 40));
    elements.get("heroCastBtn").click();
    await new Promise((r) => setTimeout(r, 30));
    const openMsg = sentTabMessages.find((m) => m.type === "OPEN_SAFARICAST");
    assert.ok(openMsg, "Expected OPEN_SAFARICAST message");
    return openMsg.url;
  }

  // With CompressionStream: z= deep link must stay tiny (< 12 KB) and preserve full 240 KB inlineManifest
  const compressedUrl = await runEncode(true);
  assert.ok(compressedUrl.includes("?z="), "Expected deflate-raw z= deep link");
  assert.ok(compressedUrl.length < 12000, `Compressed deep link must be compact, got ${compressedUrl.length} chars`);
  const zParam = new URL(compressedUrl).searchParams.get("z");
  assert.ok(zParam, "Expected z query param");
  const zBuf = Buffer.from(zParam.replace(/-/g, "+").replace(/_/g, "/"), "base64");
  const decodedCompressed = JSON.parse(zlib.inflateRawSync(zBuf).toString("utf8"));
  assert.equal(decodedCompressed.inlineManifest.length, bigManifest.length);

  // Without CompressionStream: uncompressed p= fallback must strip >60KB inlineManifest to avoid broken oversized URL
  const fallbackUrl = await runEncode(false);
  assert.ok(fallbackUrl.includes("?p="), "Expected uncompressed p= fallback when CompressionStream is absent");
  assert.ok(fallbackUrl.length < 4000, `Fallback URL must stay small, got ${fallbackUrl.length} chars`);
  const decodedFallback = decodeDeepLinkPayload(fallbackUrl);
  assert.equal(decodedFallback.inlineManifest, null);
});

test("detector_main.js + background.js: cinemascope 1920x804 is 1080p (never 480p/720p), CSS rect never fakes resolution, and 4K switch beats 1080p", async () => {
  // 1. Verify detector_main.js never falls back to CSS rect.height (e.g. 500px mobile viewport) when videoHeight is 0
  const url1080 = "https://cdn.example/vd/tok1234567890abcdef123456/index-s1080p-v1-a1.m3u8?s=s1.1798856487.4.uLJS6A9MA5oYBTUXQlksTs";
  const url2160 = "https://cdn.example/vd/tok1234567890abcdef123456/index-s2160p-v1-a1.m3u8?s=s1.1798856487.4.uLJS6A9MA5oYBTUXQlksTs";
  const vodBody = "#EXTM3U\n#EXT-X-VERSION:6\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nhttps://seg.example/seg-1.m4s\n#EXT-X-ENDLIST";

  const { sandbox, emitted } = loadDetectorHarness({
    href: "https://player.example/movie/100",
    fetchImpl: async (url) => ({
      ok: true,
      status: 200,
      url,
      headers: { get: () => "application/vnd.apple.mpegurl" },
      text: async () => vodBody,
    }),
  });
  const video = new sandbox.HTMLVideoElement();
  video.src = url1080;
  video.currentSrc = url1080;
  video.videoWidth = 0;
  video.videoHeight = 0;
  video.getBoundingClientRect = () => ({ width: 390, height: 520, top: 0, left: 0, right: 390, bottom: 520 });
  sandbox.document.querySelectorAll = (sel) => (sel === "video" ? [video] : []);
  // Fire loadedmetadata before videoHeight is populated (CSS rect is 390x520)
  sandbox.window.dispatchEvent(new sandbox.CustomEvent("safaricast:cmd:v1", { detail: { type: "RESCAN" } }));
  await new Promise((r) => setTimeout(r, 25));

  const domEvt = emitted.find((e) => e.kind === "video" && e.source === "dom_video" && e.url === url1080);
  assert.ok(domEvt, "Expected dom_video event");
  assert.equal(domEvt.height, 0, "CSS rect.height (520) must NEVER be reported as video height");
  assert.equal(domEvt.width, 0, "CSS rect.width (390) must NEVER be reported as video width");

  // 2. Feed into background.js and verify URL fallback -> 1080p (never 480p!), then cinemascope 1920x804 -> 1080p, then 2160p switch -> 4K
  const { send } = loadBackgroundHarness();
  const sender = { tab: { id: 91 }, frameId: 0 };
  const fetchEvt = emitted.find((e) => e.kind === "video" && e.source === "fetch" && e.url === url1080);
  await send({ type: "VIDEO_CANDIDATE", candidate: { ...fetchEvt, frameUrl: "https://player.example/movie/100", referer: "https://player.example/movie/100" } }, sender);
  await send({ type: "VIDEO_CANDIDATE", candidate: { ...domEvt, frameUrl: "https://player.example/movie/100", referer: "https://player.example/movie/100" } }, sender);

  let res = await send({ type: "GET_TAB_STREAMS", tabId: 91 }, sender);
  assert.equal(res.streams[0].resolution, "1080p", "1080p URL with 0 decoded dims must label as 1080p, not 480p");

  // Now loadedmetadata reports actual cinemascope 1920x804 dimensions
  await send({
    type: "FRAME_PLAYBACK",
    playback: { frameUrl: "https://player.example/movie/100", isPlaying: true, width: 1920, height: 804, visibleArea: 202800, duration: 8977 },
  }, sender);
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: { url: url1080, source: "dom_video", width: 1920, height: 804, isPlaying: true, frameUrl: "https://player.example/movie/100", referer: "https://player.example/movie/100" },
  }, sender);
  res = await send({ type: "GET_TAB_STREAMS", tabId: 91 }, sender);
  assert.equal(res.streams[0].resolution, "1080p", "Cinemascope 1920x804 must classify as 1080p (not 720p)");

  // User switches quality in player to 2160p (before loadedmetadata updates framePlayback)
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: { url: url2160, source: "fetch", isMedia: true, inlineManifest: vodBody, width: 0, height: 0, frameUrl: "https://player.example/movie/100", referer: "https://player.example/movie/100" },
  }, sender);
  res = await send({ type: "GET_TAB_STREAMS", tabId: 91 }, sender);
  assert.equal(res.streams[0].url, url2160, "Switching to 2160p must immediately promote 4K stream to #1");
  assert.equal(res.streams[0].resolution, "4K", "2160p stream must not inherit stale 1920x804 framePlayback dims");

  // Also verify cinemascope 3840x1608 -> 4K, 1280x536 -> 720p, portrait 1080x1920 -> 1080p (not 1440p!),
  // portrait 720x1280 -> 720p (not 1080p!), and URL ancestor slug protection (/movies/2k-2026/, /4k-club/stream-720p.m3u8)
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: { url: "https://cdn.example/cine4k.m3u8", source: "fetch", isMedia: true, width: 3840, height: 1608, frameUrl: "https://other.example/1" },
  }, sender);
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: { url: "https://cdn.example/cine720.m3u8", source: "fetch", isMedia: true, width: 1280, height: 536, frameUrl: "https://other.example/2" },
  }, sender);
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: { url: "https://cdn.example/portrait1080.m3u8", source: "fetch", isMedia: true, width: 1080, height: 1920, frameUrl: "https://other.example/3" },
  }, sender);
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: { url: "https://cdn.example/portrait720.m3u8", source: "fetch", isMedia: true, width: 720, height: 1280, frameUrl: "https://other.example/4" },
  }, sender);
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: { url: "https://cdn.example/movies/2k-2026/playlist.m3u8", source: "fetch", isMedia: true, width: 0, height: 0, frameUrl: "https://other.example/5" },
  }, sender);
  await send({
    type: "VIDEO_CANDIDATE",
    candidate: { url: "https://cdn.example/4k-club/stream-720p.m3u8", source: "fetch", isMedia: true, width: 0, height: 0, frameUrl: "https://other.example/6" },
  }, sender);
  res = await send({ type: "GET_TAB_STREAMS", tabId: 91 }, sender);
  assert.equal(res.streams.find((s) => s.url.includes("cine4k")).resolution, "4K");
  assert.equal(res.streams.find((s) => s.url.includes("cine720")).resolution, "720p");
  assert.equal(res.streams.find((s) => s.url.includes("portrait1080")).resolution, "1080p", "Portrait 1080x1920 must be 1080p, not 1440p");
  assert.equal(res.streams.find((s) => s.url.includes("portrait720")).resolution, "720p", "Portrait 720x1280 must be 720p, not 1080p");
  assert.equal(res.streams.find((s) => s.url.includes("2k-2026")).resolution, "", "Ancestor movie slug /2k-2026/ must NOT false-match 1440p");
  assert.equal(res.streams.find((s) => s.url.includes("4k-club")).resolution, "720p", "Filename -720p must override ancestor /4k-club/");

  // Verify freshness bonus (+25) beats max resolution bonus (+24) on downward switch (4K -> 360p after >3s)
  const { send: sendFresh } = loadBackgroundHarness();
  const sFresh = { tab: { id: 92 }, frameId: 0 };
  await sendFresh({
    type: "VIDEO_CANDIDATE",
    candidate: { url: "https://cdn.example/ep1-4k.m3u8", source: "fetch", isMedia: true, width: 3840, height: 2160, observedAt: 1000, frameUrl: "https://player.example/ep" },
  }, sFresh);
  await sendFresh({
    type: "VIDEO_CANDIDATE",
    candidate: { url: "https://cdn.example/ep2-360p.m3u8", source: "fetch", isMedia: true, width: 640, height: 360, observedAt: 6000, frameUrl: "https://player.example/ep" },
  }, sFresh);
  const freshRes = await sendFresh({ type: "GET_TAB_STREAMS", tabId: 92 }, sFresh);
  assert.equal(freshRes.streams[0].url, "https://cdn.example/ep2-360p.m3u8", "Newer episode/downward switch after >3s must beat older 4K stream");

  // 3. Master playlist with cinemascope 3840x1608 vs portrait 1080x1920 vs 1920x1080 must choose 3840x1608 as bestChildUrl
  const masterFetched = [];
  const { sandbox: ms } = loadDetectorHarness({
    href: "https://player.example/cine",
    fetchImpl: async (url) => {
      masterFetched.push(url);
      if (url.includes("master.m3u8")) {
        return {
          ok: true, status: 200, url,
          headers: { get: () => "application/vnd.apple.mpegurl" },
          text: async () => [
            "#EXTM3U",
            "#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080",
            "1080/index.m3u8?token=abcdefgh12345678",
            "#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1080x1920",
            "portrait/index.m3u8?token=abcdefgh12345678",
            "#EXT-X-STREAM-INF:BANDWIDTH=14000000,RESOLUTION=3840x1608",
            "4k/index.m3u8?token=abcdefgh12345678",
          ].join("\n"),
        };
      }
      return { ok: true, status: 200, url, headers: { get: () => "application/vnd.apple.mpegurl" }, text: async () => vodBody };
    },
  });
  const mv = new ms.HTMLVideoElement();
  mv.src = "https://cdn.example/cine/master.m3u8?token=abcdefgh12345678";
  await new Promise((r) => setTimeout(r, 25));
  assert.ok(masterFetched.some((u) => u.includes("/4k/index.m3u8")), "Master playlist must prefer 3840x1608 (4K cinemascope) over 1920x1080 and portrait 1080x1920");
});

test("detector_main.js + background.js: JSON multi-quality sources auto-promote to highest quality (4K), reject movie catalogs, and populate qualityTracks", async () => {
  const baseTok = "ck1SRnVJWTR0RkVUTUFUal96YjdUQTpGQU1BTnVoTlpVM2ZJTWFqeXhZMVRHNFRUbjdZcFJSOG8wY0FNLXM5emMw";
  const u480 = `https://cdn.example/vd/${baseTok}/index-s480p-v1-a1.m3u8?s=s1.1798856487.4.sig480abcdefghijkl`;
  const u720 = `https://cdn.example/vd/${baseTok}/index-s720p-v1-a1.m3u8?s=s1.1798856487.4.sig720abcdefghijkl`;
  const u1080 = `https://cdn.example/vd/${baseTok}/index-s1080p-v1-a1.m3u8?s=s1.1798856487.4.sig1080abcdefghijk`;
  const u2160 = `https://cdn.example/vd/${baseTok}/index-s2160p-v1-a1.m3u8?s=s1.1798856487.4.sig2160abcdefghijk`;
  const makeVod = (tag) => `#EXTM3U\n#EXT-X-VERSION:6\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nhttps://seg.example/${tag}-seg1.m4s\n#EXT-X-ENDLIST`;

  const prefetched = [];
  const { sandbox, emitted } = loadDetectorHarness({
    href: "https://player.example/movie/999",
    fetchImpl: async (url) => {
      prefetched.push(url);
      const tag = url.includes("2160p") ? "4k" : url.includes("1080p") ? "1080" : url.includes("720p") ? "720" : "480";
      return {
        ok: true, status: 200, url,
        headers: { get: () => "application/vnd.apple.mpegurl" },
        text: async () => makeVod(tag),
      };
    },
  });

  // 1. Movie catalog JSON with distinct tmdbIds MUST NOT register as quality variants
  sandbox.JSON.parse(JSON.stringify({
    sources: [
      { tmdbId: 101, quality: "1080p", url: "https://catalog.example/movie-a-1080p.m3u8" },
      { tmdbId: 202, quality: "2160p", url: "https://catalog.example/movie-b-2160p.m3u8" },
    ],
  }));

  // 2. Real player config decoded via JSON.parse: must NOT prefetch until player actually loads one of its URLs!
  sandbox.JSON.parse(JSON.stringify({
    sources: [
      { quality: "1080p", url: u1080 },
      { quality: "720p", url: u720 },
      { quality: "480p", url: u480 },
      { quality: "2160p", url: u2160 },
    ],
  }));
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(prefetched.length, 0, "Must not eagerly prefetch quality variants before player loads a matching stream");

  // 3. Player starts playing default 1080p -> activates quality group and prefetches 4K (2160p) + lower tiers!
  const v = new sandbox.HTMLVideoElement();
  v.src = u1080;
  await new Promise((r) => setTimeout(r, 35));

  const qvEvt = emitted.find((e) => e.kind === "quality_variants");
  assert.ok(qvEvt, "Loading 1080p from the JSON group must emit quality_variants");
  assert.deepEqual(Array.from(qvEvt.variants, (x) => x.label), ["4K", "1080p", "720p", "480p"]);
  assert.ok(prefetched.includes(u2160), "Must prefetch 2160p (4K) manifest");

  // 4. Feed all emitted events into real background.js -> must auto-promote active stream to 4K with all 4 qualityTracks!
  const { send } = loadBackgroundHarness();
  const sender = { tab: { id: 95 }, frameId: 0 };
  for (const ev of emitted) {
    if (ev.kind === "video") {
      await send({ type: "VIDEO_CANDIDATE", candidate: { ...ev, frameUrl: "https://player.example/movie/999", referer: "https://player.example/movie/999" } }, sender);
    } else if (ev.kind === "quality_variants") {
      await send({ type: "QUALITY_VARIANTS", group: { ...ev, frameUrl: "https://player.example/movie/999" } }, sender);
    } else if (ev.kind === "quality_manifest") {
      await send({ type: "QUALITY_MANIFEST", manifest: { ...ev, frameUrl: "https://player.example/movie/999" } }, sender);
    }
  }

  const res = await send({ type: "GET_TAB_STREAMS", tabId: 95 }, sender);
  assert.equal(res.streams.length, 1);
  const top = res.streams[0];
  assert.equal(top.url, u2160, "Must automatically promote default 1080p stream to highest quality (4K / 2160p)");
  assert.equal(top.resolution, "4K");
  assert.ok(top.inlineManifest.includes("4k-seg1.m4s"), "Top-level inlineManifest must be the 4K manifest");
  assert.deepEqual(Array.from(top.qualityTracks, (q) => q.label), ["4K", "1080p", "720p", "480p"]);
  assert.equal(top.qualityTracks[0].inlineManifest, null, "Active 4K track must not duplicate top-level inlineManifest");
  assert.ok(top.qualityTracks[1].inlineManifest.includes("1080-seg1.m4s"), "Inactive 1080p track must keep its cached inlineManifest for instant step-down");
  assert.ok(top.qualityTracks[2].inlineManifest.includes("720-seg1.m4s"), "Inactive 720p track must keep its cached inlineManifest");
  assert.ok(top.qualityTracks[3].inlineManifest.includes("480-seg1.m4s"), "Inactive 480p track must keep its cached inlineManifest");

  // 5. Loading a second variant (720p) in bucket.videos must deduplicate promoted 4K stream (still 1 stream, not 2!)
  await send({ type: "VIDEO_CANDIDATE", candidate: { url: u720, source: "video_src", frameUrl: "https://player.example/movie/999", referer: "https://player.example/movie/999" } }, sender);
  const dedupRes = await send({ type: "GET_TAB_STREAMS", tabId: 95 }, sender);
  assert.equal(dedupRes.streams.length, 1, "Multiple loaded variants from the same quality group must deduplicate into 1 promoted stream");

  // 6. Redirected quality manifest with relative segment URIs must be absolutized against finalUrl
  await send({
    type: "QUALITY_MANIFEST",
    manifest: {
      url: u720,
      finalUrl: "https://edge42.cdn.example/hls/720p/index.m3u8",
      inlineManifest: '#EXTM3U\n#EXT-X-MAP:URI="init.mp4"\n#EXTINF:6.0,\nseg-1.m4s\n#EXT-X-ENDLIST',
      frameUrl: "https://player.example/movie/999",
    },
  }, sender);
  const redirRes = await send({ type: "GET_TAB_STREAMS", tabId: 95 }, sender);
  const track720 = redirRes.streams[0].qualityTracks.find((q) => q.label === "720p");
  assert.ok(track720.inlineManifest.includes('URI="https://edge42.cdn.example/hls/720p/init.mp4"'), "Relative #EXT-X-MAP must resolve against redirected finalUrl");
  assert.ok(track720.inlineManifest.includes("https://edge42.cdn.example/hls/720p/seg-1.m4s"), "Relative segment URI must resolve against redirected finalUrl");
});
