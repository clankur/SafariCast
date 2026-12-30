# AGENTS.md

Guidelines for AI agents working on **SafariCast** (`SafariCast`, `SafariCastExtension`, `SafariCastMediaDevice`, and `SafariCastTests`). Follow these principles to iterate quickly, verify autonomously, and prevent regressions before anything ships.

---

## 1. Core Principles

1. **Test autonomously — do not use the user as a manual QA loop.**
   - Before asking the user to test on a device, verify the change yourself using unit tests, Simulator, CLI device launches (`devicectl`), device trace/crash logs, or a disposable standalone test app.
   - Only ask the user for manual interaction when an OS security boundary genuinely blocks automation (e.g., unlocking a passcode-locked device or tapping a system Control Center sheet that cannot be driven programmatically).

2. **Every reported bug gets a regression test before shipping.**
   - When a user reports a bug or a PR introduces a regression, reproduce the exact failure mode in an automated test (`SafariCastTests` for Swift/iOS/entitlements/plists, `SafariCastExtension/Tests/extension.test.mjs` for JS/HLS/subtitles/dubs) so it fails without the fix and passes with it.
   - Prefer testing real protocol/state-machine seams (e.g., `CastClient.testSendInterceptor` + `injectIncomingMessageForTesting`, `BackgroundKeepAlive` mock/real backends, Node `vm` execution of `detector_main.js`/`background.js`) over superficial mocks.

3. **Never silently remove features while fixing bugs.**
   - If a fix touches entitlements, `Info.plist`, embedded extensions (`SafariCastExtension`, `SafariCastMediaDevice`), `CastClient`, `LocalMediaProxy`, or `BackgroundKeepAlive`, explicitly verify **both** the target fix and adjacent flows (e.g., TV video casting + lock-screen keep-alive **and** Control Center Cast speaker casting).

4. **Always run a skeptical verifier subagent before declaring non-trivial work done.**
   - After implementing and running tests, invoke a separate read-only verifier subagent tasked with **trying to break your change** (see Section 5).
   - Address every valid finding and re-run the test suite before reporting completion or pushing to a PR.

---

## 2. Fast Iteration & Verification Commands

Run the fastest feedback loop first, then escalate to device/CI verification:

```bash
# 1. Regenerate Xcode project whenever project.yml changes
xcodegen generate

# 2. Safari Web Extension syntax + unit tests + manifest JSON validation (~150ms)
for f in SafariCastExtension/Resources/*.js; do node --check "$f"; done
node --test SafariCastExtension/Tests/*.test.mjs
jq empty SafariCastExtension/Resources/manifest.json SafariCastExtension/Resources/rules/ubo_ads.json

# 3. iOS Simulator unit tests (SafariCastTests)
SIM_ID=$(xcrun simctl list devices available -j | jq -r '[.devices[] | .[] | select(.isAvailable == true and (.name | startswith("iPhone")))] | first | .udid')
xcodebuild \
  -project SafariCast.xcodeproj \
  -scheme SafariCast \
  -destination "platform=iOS Simulator,id=${SIM_ID}" \
  -derivedDataPath /tmp/SafariCastSimTest \
  CODE_SIGNING_ALLOWED=NO \
  test

# 4. Signed Release device build + entitlement sanity check
xcodebuild \
  -project SafariCast.xcodeproj \
  -scheme SafariCast \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath /tmp/SafariCastDeploy \
  DEVELOPMENT_TEAM=<TEAM_ID> \
  -allowProvisioningUpdates \
  build

codesign -d --entitlements :- /tmp/SafariCastDeploy/Build/Products/Release-iphoneos/SafariCast.app
codesign -d --entitlements :- /tmp/SafariCastDeploy/Build/Products/Release-iphoneos/SafariCast.app/Extensions/SafariCastMediaDevice.appex

# 5. Deploy to connected physical devices
xcrun devicectl list devices
xcrun devicectl device install app --device <UDID> /tmp/SafariCastDeploy/Build/Products/Release-iphoneos/SafariCast.app
```

### Live Diagnostics on Physical Devices
- **Pull `SafariCastMediaDevice` trace log** (rolling 32 KB log of discovery, `activateDevice`, `CastClient`, `WebRTC ANSWER`, and CoreAudio IO):
  ```bash
  xcrun devicectl device copy from --device <UDID> \
    --domain-type appDataContainer \
    --domain-identifier com.ankur.safaricast.mediadevice \
    --source Library/Caches/mediadevice_trace.log \
    --destination /tmp/mde_trace.log && cat /tmp/mde_trace.log
  ```
- **Check crash logs** for `SafariCast` / `SafariCastMediaDevice`:
  ```bash
  xcrun devicectl device info files --device <UDID> --domain-type systemCrashLogs | grep -iE 'SafariCast|mediadevice'
  ```
- **Capture OS logs** from `audiomxd` / `mediaremoted` when diagnosing routing/audio issues:
  ```bash
  xcrun xctrace record --template Logging --device <UDID> --attach <pid> --time-limit 15s --output /tmp/probe.trace
  ```

---

## 3. Standalone Test Apps & Automated Feature Probes

When unit tests or Simulator cannot exercise a real iOS framework or hardware behavior (`AVAudioSession`, `AVSystemRouting`, `MediaDeviceExtension`, CoreAudio `AudioServerPlugIn`, Bonjour/CastV2 TLS, or AirPlay routing):

1. **Build a minimal disposable probe app under `/tmp/<ProbeApp>`** (using `xcodegen` + `xcodebuild` + `devicectl`) rather than polluting the production app or relying on manual user clicks.
2. **Design probes to be self-terminating and machine-readable:**
   - Print structured single-line verdicts (`[SELFTEST] ...` / `[PROBE] ...`) with `fflush(stdout)` and exit (`exit(0)` / `exit(1)`).
   - Launch with `xcrun devicectl device process launch --terminate-existing --console --device <UDID> <bundle-id>`.
   - Note: `xcodebuild test` on physical devices may trigger a macOS keychain/DevToolsSecurity prompt; launching a probe app via `devicectl device process launch --console` runs non-interactively in seconds.
   - If a device screen is locked, `--no-activate` with `UIApplication.shared.beginBackgroundTask` can still run non-UI probes (note that starting a brand-new `AVAudioSession` from background is blocked by iOS; foreground audio probes require an unlocked device).
3. **Clean up completely before committing:**
   - Uninstall any temporary probe apps from physical devices (`xcrun devicectl device uninstall app --device <UDID> <probe-bundle-id>`).
   - Remove any temporary diagnostic launch hooks from production code and delete `/tmp/*` probe artifacts.

---

## 4. High-Risk Invariants (Do Not Regress)

| Area | Invariant | Guarded By |
| --- | --- | --- |
| **MDE Entitlement Isolation (`AVAudioSession 561015905`)** | `com.apple.developer.media-device-extension` MUST be **only** on `SafariCastMediaDevice/SafariCastMediaDevice.entitlements`, **never** on host `SafariCast/SafariCast.entitlements`. Putting it on the host app causes iOS 27 `audiomxd` to reject `AVAudioSession.setActive(true)` with error `561015905`. Keep `MDESupportedProtocols` in `SafariCast/Info.plist`. | `CastLifecycleRegressionTests.testMediaDeviceExtensionEntitlementIsolationAndProtocolMatch` |
| **Xcode 16 CI vs Xcode 27 SDK** | GitHub Actions runs on `macos-15-intel` (Xcode 16 / iOS 18 SDK). Guard all iOS 27-only APIs/headers with `#if canImport(MediaDevice)` and `#if __has_include(<CoreAudio/AudioServerPlugIn.h>)`. | `.github/workflows/ci.yml` (`build-ios`) |
| **Lock-Screen & Background Keep-Alive** | Keep `UIBackgroundModes = [audio]`, `CastClient` baseline timers (`10s` TCP keepalive idle, `5s` PING heartbeat, `2s` media status poll), `LocalMediaProxy` 5-segment lookahead, and `CastDiscovery` peer-to-peer Bonjour. Never re-introduce background throttling or aggressive socket teardowns. | `BackgroundKeepAliveTests`, `CastLifecycleRegressionTests` |
| **Dual Cast Receivers (`CC1AD845` vs `85CDB22F`)** | Track `connectedAppId` separately from `targetAppId`. `launchCastStreamingAudio()` must never reuse a stale `CC1AD845` transport ID, and `loadMedia()` must never reuse a stale `85CDB22F` transport ID. `RECEIVER_STATUS` must emit volume/mute updates when `85CDB22F` is active while still suppressing bogus `IDLE` during `CC1AD845` reconnects. | `CastLifecycleRegressionTests` (`testCastStreamingAudioReceiverStatusEmitsVolumeAndMuteSync`, `testLaunchCastStreamingAudioDoesNotReuseDefaultMediaReceiverTransport`, `testLoadMediaDoesNotReuseCastStreamingAudioTransport`, `testDefaultMediaReceiverReconnectStillSuppressesBogusIdleBeforeMediaStatus`) |
| **CoreAudio `AudioServerPlugIn` Teardown** | Never call `AudioServerPlugInRegisterMediaDeviceExtension(NULL, NULL)` in `CastAudioDriverUnregister()` (causes `SIGSEGV` in `-[Core_Audio_Driver has_property:reply:]`). Toggle `gDevicePresent` and invoke `gHost->PropertiesChanged(...)` instead. | `SafariCastMediaDevice/CastAudioDriver.c` |
| **Captions & Multi-Language Dubs** | English subtitles always outrank Chinese/bilingual variants (`und` stays unknown). iPhone encrypted HLS audio dub capture uses the 4-layer generic pipeline in `detector_main.js` without site-specific hardcoding. | `SubtitleAndAudioProxyTests`, `SafariCastExtension/Tests/extension.test.mjs` |
| **Xcode Project Sync** | Always edit `project.yml` and run `xcodegen generate` rather than hand-editing `SafariCast.xcodeproj/project.pbxproj`. | `project.yml` |

---

## 5. Skeptical Verifier Subagent Protocol

Before completing any bug fix, feature, or PR, invoke a dedicated **skeptical verifier** subagent (read-only `research` subagent or independent review delegate) and ask it to actively try to falsify the claim that the work is complete.

### Verifier Checklist
Provide the verifier with the user's original request, the `git diff`, and the test outputs, and instruct it to audit:

1. **Requirement completeness:** Does the diff actually solve every part of the user's request, not just the easy half?
2. **Feature preservation:** Were any existing capabilities (TV casting, lock-screen playback, Control Center speaker casting, SharePlay, Safari extension detection/dubs/captions, skip lookup) weakened, hidden, or accidentally removed?
3. **Regression test quality:** Does every reported bug have a deterministic test that would genuinely fail if the bug were re-introduced? Are any tests tautological or skipped silently?
4. **Entitlements, plists & CI parity:** Do signed entitlements match Section 4? Will the diff compile cleanly on **both** local Xcode 27 SDK **and** GitHub Actions Xcode 16 (`macos-15-intel`)?
5. **Runtime & lifecycle edge cases:** Check thread safety (`queue` vs `@MainActor`), reconnect/teardown races, stale state on app switch / lock screen, and clean cleanup of any temporary probe code or files.

Treat any concrete defect raised by the verifier as blocking: fix it, add/update tests, re-run all suites, and verify again before reporting done.
