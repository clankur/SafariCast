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
  const windowObj = {
    location: locationObj,
    top: null,
    addEventListener() {},
    dispatchEvent(ev) {
      if (ev && ev.type === "safaricast:candidate:v1") {
        emitted.push(ev.detail);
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

test("background.js: DISCOVER_DEVICES caches devices and SAVE_LAST_DEVICE ignores __pick_in_app__", async () => {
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
  await send({ type: "SAVE_LAST_DEVICE", device: { id: "__pick_in_app__", name: "Choose TV in SafariCast" } }, {});

  const cached = await send({ type: "GET_CAST_DEVICES" }, {});
  assert.equal(cached.devices.length, 2);
  assert.equal(cached.lastDevice.id, "tv-bedroom");
  assert.equal(cached.lastDevice.name, "Bedroom TV");
});

test("popup.js: Cast opens device confirmation view without pre-selecting last TV, and sends chosen device only after Confirm", async () => {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "popup.js"), "utf8");
  const ids = [
    "shieldBtn", "shieldText", "content", "emptyState", "emptyRescanBtn",
    "heroSection", "heroStatus", "heroTitle", "heroMeta", "heroDomain",
    "heroCastBtn", "heroCopyBtn", "otherSection", "drawerToggle", "drawerLabel",
    "drawerArrow", "otherList", "confirmView", "confirmBackBtn", "confirmScanBtn",
    "confirmStreamTitle", "confirmStreamMeta", "confirmDot", "confirmStatusText",
    "confirmDeviceList", "confirmCancelBtn", "confirmCastBtn", "toast",
  ];
  const elements = new Map(ids.map((id) => [id, new FakeElement("div", id)]));
  elements.get("confirmView").classList.add("hidden");
  elements.get("confirmCastBtn").disabled = true;

  const sentTabMessages = [];
  const savedDevices = [];
  let popupClosed = false;
  let mockDevices = [
    { id: "tv-living", name: "Living Room TV", model: "Google TV" },
    { id: "tv-bedroom", name: "Bedroom TV", model: "Chromecast" },
  ];
  const mockLastDevice = { id: "tv-bedroom", name: "Bedroom TV" };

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
          return { devices: mockDevices, lastDevice: mockLastDevice, error: "" };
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
  const confirmView = elements.get("confirmView");
  const confirmCastBtn = elements.get("confirmCastBtn");
  const confirmDeviceList = elements.get("confirmDeviceList");

  assert.equal(heroCastBtn.textContent, "Cast", "Hero CTA should say 'Cast' rather than silently binding to last TV");

  // Step 1: Click Cast -> must open confirmation view and NOT send OPEN_SAFARICAST
  heroCastBtn.click();
  await flushMicrotasks(10);

  assert.equal(confirmView.classList.contains("hidden"), false, "Confirm view must become visible after tapping Cast");
  assert.equal(confirmCastBtn.disabled, true, "Confirm button must start disabled with no pre-selected device");
  assert.equal(confirmCastBtn.textContent, "Select a Device");
  assert.equal(
    sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST").length,
    0,
    "Tapping Cast must NOT immediately open SafariCast"
  );

  // Clicking disabled Confirm must do nothing
  confirmCastBtn.click();
  assert.equal(sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST").length, 0);

  // Step 2: Select "Living Room TV" (not the old "Bedroom TV") -> enables Confirm button but still does not cast yet
  const livingBtn = confirmDeviceList.children.find((el) => el.textContent.includes("Living Room TV"));
  assert.ok(livingBtn, "Expected Living Room TV option in confirmation list");
  livingBtn.click();
  await flushMicrotasks(10);

  assert.equal(confirmCastBtn.disabled, false);
  assert.equal(confirmCastBtn.textContent, "Cast to Living Room TV");
  assert.equal(sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST").length, 0);

  // Step 3: Cancel closes confirm view without casting
  elements.get("confirmCancelBtn").click();
  assert.equal(confirmView.classList.contains("hidden"), true);
  assert.equal(sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST").length, 0);

  // Step 4: Open confirm view again, select Living Room TV, and tap Confirm -> casts to Living Room TV!
  heroCastBtn.click();
  await flushMicrotasks(10);
  const livingBtn2 = confirmDeviceList.children.find((el) => el.textContent.includes("Living Room TV"));
  livingBtn2.click();
  await flushMicrotasks(10);
  confirmCastBtn.click();
  await flushMicrotasks(10);

  const openCalls = sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST");
  assert.equal(openCalls.length, 1, "Confirming must send OPEN_SAFARICAST exactly once");
  const decoded = decodeDeepLinkPayload(openCalls[0].msg.url);
  assert.equal(decoded.deviceId, "tv-living");
  assert.equal(decoded.deviceName, "Living Room TV");
  assert.equal(savedDevices.length, 1);
  assert.equal(savedDevices[0].id, "tv-living");
  assert.equal(popupClosed, true);

  // Step 5: When 0 TVs are found, "Choose TV in SafariCast" fallback appears and sends deviceId: null
  mockDevices = [];
  heroCastBtn.click();
  await flushMicrotasks(10);
  const pickInAppBtn = confirmDeviceList.children.find((el) => el.textContent.includes("Choose TV in SafariCast"));
  assert.ok(pickInAppBtn, "Expected fallback 'Choose TV in SafariCast' when 0 TVs are discovered");
  pickInAppBtn.click();
  await flushMicrotasks(10);
  assert.equal(confirmCastBtn.textContent, "Open SafariCast");
  confirmCastBtn.click();
  await flushMicrotasks(10);
  const openCalls2 = sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST");
  assert.equal(openCalls2.length, 2);
  const decodedFallback = decodeDeepLinkPayload(openCalls2[1].msg.url);
  assert.equal(decodedFallback.deviceId, null);
  assert.equal(decodedFallback.deviceName, null);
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

  // Step 1: Tap floating Cast button -> opens modal, triggers ZERO deep links
  castBtn.click();
  await flushMicrotasks(15);

  assert.equal(backdrop.classList.contains("open"), true, "Confirmation modal must open on floating Cast tap");
  assert.equal(triggeredDeepLinks.length, 0, "Tapping floating Cast button must NOT trigger safaricast:// directly");
  assert.equal(confirmBtn.disabled, true, "Modal Confirm button must start disabled until user picks a device");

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
  assert.ok(devList.children.some((el) => el.textContent.includes("Choose TV in SafariCast")), "Choose TV in SafariCast must always be accessible");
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

test("popup.js: mini-cast in Other streams opens confirmation view, and 1.5s re-check updates open confirmation stream", async () => {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "popup.js"), "utf8");
  const ids = [
    "shieldBtn", "shieldText", "content", "emptyState", "emptyRescanBtn",
    "heroSection", "heroStatus", "heroTitle", "heroMeta", "heroDomain",
    "heroCastBtn", "heroCopyBtn", "otherSection", "drawerToggle", "drawerLabel",
    "drawerArrow", "otherList", "confirmView", "confirmBackBtn", "confirmScanBtn",
    "confirmStreamTitle", "confirmStreamMeta", "confirmDot", "confirmStatusText",
    "confirmDeviceList", "confirmCancelBtn", "confirmCastBtn", "toast",
  ];
  const elements = new Map(ids.map((id) => [id, new FakeElement("div", id)]));
  elements.get("confirmView").classList.add("hidden");
  elements.get("confirmCastBtn").disabled = true;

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

  // Verify mini-cast in Other streams opens confirmView instead of auto-casting
  const miniCast = elements.get("otherList").querySelector(".mini-cast");
  assert.ok(miniCast, "Expected mini-cast button in other streams list");
  miniCast.click();
  await flushMicrotasks(10);
  assert.equal(elements.get("confirmView").classList.contains("hidden"), false);
  assert.equal(sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST").length, 0);
  assert.ok(
    elements.get("confirmStatusText").textContent.includes("Local Network unavailable"),
    "Discovery error must still surface even when cached TVs are displayed"
  );
  assert.ok(
    elements.get("confirmDeviceList").children.some((el) => el.textContent.includes("Choose TV in SafariCast")),
    "Choose TV in SafariCast must remain available even when cached TVs exist"
  );

  // Now open confirmView on hero stream, select Cached TV, then fire the 1.5s re-check timer
  elements.get("confirmBackBtn").click();
  elements.get("heroCastBtn").click();
  await flushMicrotasks(10);
  elements.get("confirmDeviceList").children.find((el) => el.textContent.includes("Cached TV")).click();
  await flushMicrotasks(10);

  const recheck = scheduledTimers.find((t) => t.ms === 1500);
  assert.ok(recheck, "Expected 1.5s recheck timer when needsAudioPlayHint was true");
  recheck.fn();
  await flushMicrotasks(15);

  elements.get("confirmCastBtn").click();
  await flushMicrotasks(10);

  const opens = sentTabMessages.filter((m) => m.msg.type === "OPEN_SAFARICAST");
  assert.equal(opens.length, 1);
  const decoded = decodeDeepLinkPayload(opens[0].msg.url);
  assert.equal(decoded.subtitles.length, 1, "1.5s recheck must update open confirmation view's subtitles");
  assert.ok(decoded.inlineAudioManifest.includes("decrypted.ts"), "1.5s recheck must update open confirmation view's audio manifest");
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
    "shieldBtn", "shieldText", "content", "emptyState", "emptyRescanBtn",
    "heroSection", "heroStatus", "heroTitle", "heroMeta", "heroDomain",
    "heroCastBtn", "heroCopyBtn", "otherSection", "drawerToggle", "drawerLabel",
    "drawerArrow", "otherList", "confirmView", "confirmBackBtn", "confirmScanBtn",
    "confirmStreamTitle", "confirmStreamMeta", "confirmDot", "confirmStatusText",
    "confirmDeviceList", "confirmCancelBtn", "confirmCastBtn", "toast",
  ];
  const elements = new Map(ids.map((id) => [id, new FakeElement("div", id)]));
  elements.get("confirmView").classList.add("hidden");
  elements.get("confirmCastBtn").disabled = true;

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

  // User taps Cast in popup -> must NOT launch Bedroom TV; opens confirmation view
  elements.get("heroCastBtn").click();
  await flushMicrotasks(20);
  assert.equal(openedDeepLinks.length, 0);
  assert.equal(elements.get("confirmCastBtn").disabled, true);

  // User picks Living Room TV (overriding stale Bedroom TV) and confirms
  const livingOpt = elements.get("confirmDeviceList").children.find((el) => el.textContent.includes("Living Room TV"));
  assert.ok(livingOpt, "Expected Living Room TV discovered via real background.js");
  livingOpt.click();
  await flushMicrotasks(25);
  elements.get("confirmCastBtn").click();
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
