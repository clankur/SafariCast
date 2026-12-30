import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { webcrypto } from "node:crypto";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const RESOURCES_DIR = path.resolve(__dirname, "../Resources");

function loadBackgroundHarness() {
  const src = fs.readFileSync(path.join(RESOURCES_DIR, "background.js"), "utf8");
  const listeners = {
    onMessage: [],
    onRemoved: [],
    onUpdated: [],
  };
  const storageData = {};
  const sentTabMessages = [];

  const browser = {
    storage: {
      local: {
        async get(key) {
          return { [key]: storageData[key] };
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

  return { send, sentTabMessages, triggerTabUpdated };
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
