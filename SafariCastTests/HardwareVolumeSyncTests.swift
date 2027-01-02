import AVFoundation
import Network
import XCTest
@testable import SafariCast

@MainActor
private final class MockSystemVolumeBackend: SystemVolumeBackend {
    var currentVolume: Float
    var isApplicationActive: Bool = true
    var isOtherAudioPlaying: Bool = false
    var onVolumeDidChange: ((Float) -> Void)?
    var onAudioRouteDidChange: ((AVAudioSession.RouteChangeReason) -> Void)?

    /// When true, `setSystemVolume` simulates iOS delivering KVO immediately.
    /// Set to false to manually deliver delayed/coalesced async KVO echoes via `deliverPendingAsyncEcho(...)`.
    var emitEchoOnSetSystemVolume: Bool = true
    /// When true alongside `emitEchoOnSetSystemVolume == false`, `setSystemVolume` does NOT mutate
    /// `currentVolume` until `deliverAsyncKVO(volume:)` is called (simulating real iOS 30–50ms deferred MPVolumeView writes).
    var deferCurrentVolumeMutation: Bool = false
    /// Optional quantizer simulating a route (e.g. Bluetooth AVRCP) that rounds programmatic writes.
    var programmaticWriteQuantizer: ((Float) -> Float)?
    /// When false, simulates background iOS ignoring MPVolumeView slider writes.
    var acceptProgrammaticWrites: Bool = true

    private(set) var isObserving: Bool = false
    private(set) var startObservingCalls: Int = 0
    private(set) var stopObservingCalls: Int = 0
    private(set) var lastRestoredVolume: Float?
    private(set) var setSystemVolumeHistory: [Float] = []

    init(initialVolume: Float = 0.5) {
        self.currentVolume = initialVolume
    }

    func startObserving() {
        startObservingCalls += 1
        isObserving = true
    }

    func stopObserving(restoreVolume: Float?) {
        stopObservingCalls += 1
        isObserving = false
        lastRestoredVolume = restoreVolume
        if let restoreVolume, isApplicationActive, !deferCurrentVolumeMutation {
            currentVolume = restoreVolume
        }
    }

    func setSystemVolume(_ volume: Float) {
        setSystemVolumeHistory.append(volume)
        guard acceptProgrammaticWrites else { return }
        let applied = programmaticWriteQuantizer?(volume) ?? volume
        if !deferCurrentVolumeMutation {
            currentVolume = applied
        }
        if emitEchoOnSetSystemVolume && isObserving {
            onVolumeDidChange?(applied)
        }
    }

    func ensureAttachedForForeground() {}

    /// Simulates a delayed asynchronous KVO callback from iOS (either an echo or a coalesced value).
    func deliverAsyncKVO(volume: Float) {
        currentVolume = volume
        if isObserving {
            onVolumeDidChange?(volume)
        }
    }

    /// Simulates a user pressing a physical volume button or dragging the Control Center slider.
    func simulateUserHardwareVolumeChange(to volume: Float) {
        currentVolume = volume
        if isObserving {
            onVolumeDidChange?(volume)
        }
    }

    /// Simulates an audio route change (e.g. AirPods connecting) followed by iOS jumping outputVolume.
    func simulateRouteChange(reason: AVAudioSession.RouteChangeReason, newRouteVolume: Float) {
        if isObserving {
            onAudioRouteDidChange?(reason)
        }
        currentVolume = newRouteVolume
        if isObserving {
            onVolumeDidChange?(newRouteVolume)
        }
    }
}

final class HardwareVolumeSyncTests: XCTestCase {

    private var fastTiming: HardwareVolumeSyncController.TimingConfiguration {
        HardwareVolumeSyncController.TimingConfiguration(
            coalesceInterval: 0.04,
            settleVerifyDelay: 0.06,
            retryVerifyDelay: 0.06,
            commandHoldDuration: 0.60,
            hardwareInteractionCooldown: 0.08,
            programmaticEchoWindow: 0.40,
            routeChangeSuppressionWindow: 0.25,
            maxVerificationRetries: 1
        )
    }

    private func makePayload(deviceId: String? = "tv-bravia", deviceName: String? = "Family Room TV") -> CastPayload {
        CastPayload(
            url: "https://cdn.example/movie.mp4",
            title: "Test Movie",
            artworkURL: nil,
            contentType: "video/mp4",
            referer: nil,
            userAgent: nil,
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: 3600,
            resolution: "1080p",
            deviceId: deviceId,
            deviceName: deviceName,
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil
        )
    }

    // MARK: - CastDevice Classification, CastVolumeStatus Normalization & Quantization

    func testCastDeviceVolumeProfileClassificationForGoogleTVsChromecastsAndSpeakers() {
        let ep = NWEndpoint.hostPort(host: "192.168.1.50", port: 8009)

        // Google TV / Android TV sets & boxes -> .googleTV
        XCTAssertEqual(CastDevice(id: "1", name: "Family Room TV", model: "BRAVIA 4K VH2", endpoint: ep, supportsVideo: true).volumeProfile, .googleTV)
        XCTAssertEqual(CastDevice(id: "2", name: "Living Room", model: "Chromecast with Google TV", endpoint: ep, supportsVideo: true).volumeProfile, .googleTV)
        XCTAssertEqual(CastDevice(id: "3", name: "Theater", model: "Google TV Streamer", endpoint: ep, supportsVideo: true).volumeProfile, .googleTV)
        XCTAssertEqual(CastDevice(id: "4", name: "Office", model: "Chromecast HD", endpoint: ep, supportsVideo: true).volumeProfile, .googleTV)
        XCTAssertEqual(CastDevice(id: "5", name: "Shield", model: "SHIELD Android TV", endpoint: ep, supportsVideo: true).volumeProfile, .googleTV)
        XCTAssertEqual(CastDevice(id: "6", name: "Bedroom", model: "Hisense U8K", endpoint: ep, supportsVideo: true).volumeProfile, .googleTV)
        XCTAssertEqual(CastDevice(id: "7", name: "Guest", model: "TCL Google TV", endpoint: ep, supportsVideo: true).volumeProfile, .googleTV)

        // Classic Chromecasts, smart displays, and Cast speakers -> .chromecast
        XCTAssertEqual(CastDevice(id: "8", name: "Den TV", model: "Chromecast Ultra", endpoint: ep, supportsVideo: true).volumeProfile, .chromecast)
        XCTAssertEqual(CastDevice(id: "9", name: "Master Bedroom TV", model: "Chromecast", endpoint: ep, supportsVideo: true).volumeProfile, .chromecast)
        XCTAssertEqual(CastDevice(id: "10", name: "Kitchen", model: "Google Nest Hub", endpoint: ep, supportsVideo: true).volumeProfile, .chromecast)
        XCTAssertEqual(CastDevice(id: "11", name: "Desk", model: "Google Nest Hub Max", endpoint: ep, supportsVideo: true).volumeProfile, .chromecast)
        XCTAssertEqual(CastDevice(id: "12", name: "Office Speaker", model: "Nest Audio", endpoint: ep, supportsVideo: false).volumeProfile, .chromecast)
        XCTAssertEqual(CastDevice(id: "13", name: "Mini", model: "Google Nest Mini", endpoint: ep, supportsVideo: false).volumeProfile, .chromecast)
    }

    func testCastVolumeStatusNormalizationAndQuantizationForRealCastDevices() {
        // Sony BRAVIA 4K VH2 (Google TV): 100 steps (0.01) -> 1% button step on Google TV profile
        let braviaStep = CastVolumeStatus.normalizedStepInterval(0.009999999776482582)
        XCTAssertEqual(braviaStep, 0.01, accuracy: 0.00001)
        XCTAssertEqual(CastVolumeStatus.uiButtonStep(for: braviaStep, profile: .googleTV), 0.01, accuracy: 0.00001)
        XCTAssertEqual(CastVolumeStatus.uiButtonStep(for: braviaStep, profile: .chromecast), 0.05, accuracy: 0.00001)
        XCTAssertEqual(CastVolumeStatus.quantize(0.2625, stepInterval: braviaStep), 0.26, accuracy: 0.0001)

        // 200-step Google TV (0.005) still steps by 1% (0.01)
        XCTAssertEqual(CastVolumeStatus.uiButtonStep(for: 0.005, profile: .googleTV), 0.01, accuracy: 0.00001)

        // Chromecast with Google TV: 25 steps (0.04) -> 1 native step (0.04)
        let ccwgtvStep = CastVolumeStatus.normalizedStepInterval(0.03999999910593033)
        XCTAssertEqual(ccwgtvStep, 0.04, accuracy: 0.00001)
        XCTAssertEqual(CastVolumeStatus.uiButtonStep(for: ccwgtvStep, profile: .googleTV), 0.04, accuracy: 0.00001)
        XCTAssertEqual(CastVolumeStatus.uiButtonStep(for: ccwgtvStep, profile: .chromecast), 0.04, accuracy: 0.00001)
        XCTAssertEqual(CastVolumeStatus.quantize(0.2625, stepInterval: ccwgtvStep), 0.28, accuracy: 0.0001)

        // Chromecast Ultra: 20 steps (0.05), Float32 noise on 0.60 -> 5% rule on Chromecast profile
        let ultraStep = CastVolumeStatus.normalizedStepInterval(0.05000000074505806)
        XCTAssertEqual(ultraStep, 0.05, accuracy: 0.00001)
        XCTAssertEqual(CastVolumeStatus.cleanFloat32Noise(0.6000000238418579), 0.60, accuracy: 0.00001)
        XCTAssertEqual(CastVolumeStatus.uiButtonStep(for: ultraStep, profile: .chromecast), 0.05, accuracy: 0.00001)

        // Nest Audio: 50 steps (0.02), preserves exact 9/16 (0.5625)
        let nestStep = CastVolumeStatus.normalizedStepInterval(0.019999999552965164)
        XCTAssertEqual(nestStep, 0.02, accuracy: 0.00001)
        XCTAssertEqual(CastVolumeStatus.cleanFloat32Noise(0.5625), 0.5625, accuracy: 0.00001)

        // 15-step Android TV
        let android15Step = CastVolumeStatus.normalizedStepInterval(0.06666667014360428)
        XCTAssertEqual(android15Step, 1.0 / 15.0, accuracy: 0.0001)
        XCTAssertEqual(CastVolumeStatus.uiButtonStep(for: android15Step, profile: .googleTV), 1.0 / 15.0, accuracy: 0.0001)
        XCTAssertEqual(CastVolumeStatus.uiButtonStep(for: android15Step, profile: .chromecast), 1.0 / 15.0, accuracy: 0.0001)

        // Control types
        XCTAssertTrue(CastVolumeControlType.master.isAdjustable)
        XCTAssertTrue(CastVolumeControlType.attenuation.isAdjustable)
        XCTAssertTrue(CastVolumeControlType.unknown.isAdjustable)
        XCTAssertFalse(CastVolumeControlType.fixed.isAdjustable)
    }

    // MARK: - CastClient Receiver Volume Callbacks & Stale Timestamp Guard

    func testCastClientEmitsOnReceiverVolumeImmediatelyBeforeMediaStatusWhileSuppressingBogusIdle() {
        let client = CastClient()
        var sentPayloads: [(ns: String, dst: String, payload: [String: Any])] = []
        client.testSendInterceptor = { ns, dst, payload in
            sentPayloads.append((ns, dst, payload))
        }

        var mediaStatuses: [CastMediaStatus] = []
        client.onMediaStatus = { mediaStatuses.append($0) }

        let volExp = expectation(description: "onReceiverVolume fires immediately on RECEIVER_STATUS")
        var receivedVol: CastVolumeStatus?
        client.onReceiverVolume = { vol in
            receivedVol = vol
            volExp.fulfill()
        }

        // RECEIVER_STATUS with CC1AD845 running before MEDIA_STATUS arrives (mediaSessionId == 0)
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "requestId": 7,
                "status": [
                    "volume": [
                        "level": 0.23999999463558197,
                        "muted": false,
                        "stepInterval": 0.009999999776482582,
                        "controlType": "master"
                    ],
                    "applications": [[
                        "appId": CastClient.defaultMediaReceiverAppId,
                        "transportId": "tid-bravia",
                        "sessionId": "sess-bravia"
                    ]]
                ]
            ]
        )

        wait(for: [volExp], timeout: 2.0)

        XCTAssertTrue(mediaStatuses.isEmpty, "CC1AD845 reconnect must still suppress bogus IDLE before MEDIA_STATUS")
        XCTAssertEqual(receivedVol?.level ?? -1, 0.24, accuracy: 0.0001)
        XCTAssertEqual(receivedVol?.isMuted, false)
        XCTAssertEqual(receivedVol?.stepInterval ?? -1, 0.01, accuracy: 0.0001)
        XCTAssertEqual(receivedVol?.controlType, .master)
        XCTAssertEqual(receivedVol?.requestId, 7)

        // Atomic setVolume(level, muted:), setMuted(_:), and refreshReceiverStatus()
        sentPayloads.removeAll()
        let reqId1 = client.setVolume(0.32, muted: false)
        let reqId2 = client.setMuted(true)
        let reqId3 = client.refreshReceiverStatus()
        client.flushQueueForTesting()

        XCTAssertGreaterThan(reqId2, reqId1)
        XCTAssertGreaterThan(reqId3, reqId2)

        let setVolFrame = sentPayloads.first {
            ($0.payload["type"] as? String) == "SET_VOLUME"
                && (($0.payload["requestId"] as? NSNumber)?.intValue == reqId1)
        }
        let volDict = setVolFrame?.payload["volume"] as? [String: Any]
        XCTAssertEqual((volDict?["level"] as? NSNumber)?.doubleValue ?? -1, 0.32, accuracy: 0.0001)
        XCTAssertEqual(volDict?["muted"] as? Bool, false)

        let muteFrame = sentPayloads.first {
            ($0.payload["type"] as? String) == "SET_VOLUME"
                && (($0.payload["requestId"] as? NSNumber)?.intValue == reqId2)
        }
        let muteDict = muteFrame?.payload["volume"] as? [String: Any]
        XCTAssertNil(muteDict?["level"])
        XCTAssertEqual(muteDict?["muted"] as? Bool, true)

        let getStatusFrame = sentPayloads.first { ($0.payload["type"] as? String) == "GET_STATUS" && $0.dst == "receiver-0" }
        XCTAssertEqual((getStatusFrame?.payload["requestId"] as? NSNumber)?.intValue, reqId3)
    }

    func testCastClientReceiverStatusDuringActivePlaybackDoesNotReEmitStaleMediaStatus() {
        let client = CastClient()
        client.testSendInterceptor = { _, _, _ in }

        var mediaStatuses: [CastMediaStatus] = []
        var receiverVolumes: [CastVolumeStatus] = []
        client.onMediaStatus = { mediaStatuses.append($0) }
        client.onReceiverVolume = { receiverVolumes.append($0) }

        // Establish active CC1AD845 playback session
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "requestId": 1,
                "status": [
                    "volume": ["level": 0.30, "muted": false, "stepInterval": 0.01, "controlType": "master"],
                    "applications": [[
                        "appId": CastClient.defaultMediaReceiverAppId,
                        "transportId": "tid-1",
                        "sessionId": "sess-1"
                    ]]
                ]
            ]
        )
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-1",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 5,
                    "playerState": "PLAYING",
                    "currentTime": 120.0,
                    "media": ["duration": 1800.0]
                ]]
            ]
        )
        let drainSetup = expectation(description: "Drain setup")
        DispatchQueue.main.async { drainSetup.fulfill() }
        wait(for: [drainSetup], timeout: 2.0)

        XCTAssertEqual(mediaStatuses.count, 1)
        mediaStatuses.removeAll()
        receiverVolumes.removeAll()

        // Periodic receiver-0 GET_STATUS returns RECEIVER_STATUS while CC1AD845 is actively playing
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "requestId": 2,
                "status": [
                    "volume": ["level": 0.35, "muted": false, "stepInterval": 0.01, "controlType": "master"],
                    "applications": [[
                        "appId": CastClient.defaultMediaReceiverAppId,
                        "transportId": "tid-1",
                        "sessionId": "sess-1"
                    ]]
                ]
            ]
        )
        let drainPoll = expectation(description: "Drain poll")
        DispatchQueue.main.async { drainPoll.fulfill() }
        wait(for: [drainPoll], timeout: 2.0)

        XCTAssertEqual(receiverVolumes.count, 1)
        XCTAssertEqual(receiverVolumes.first?.level ?? -1, 0.35, accuracy: 0.0001)
        XCTAssertTrue(
            mediaStatuses.isEmpty,
            "Periodic RECEIVER_STATUS must NOT re-emit stale MEDIA_STATUS timestamps during active CC1AD845 playback"
        )
    }

    // MARK: - Chromecast Bidirectional Sync & Convergence

    @MainActor
    func testInitialReceiverVolumeSyncsDeviceToChromecastWithoutEchoingSetVolumeBack() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.85)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentSetVolumes: [(Double, Bool?)] = []
        sync.onSendSetVolume = { level, muted in
            sentSetVolumes.append((level, muted))
            return sentSetVolumes.count
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        XCTAssertTrue(backend.isObserving)
        XCTAssertEqual(sync.savedPreCastDeviceVolume ?? -1, 0.85, accuracy: 0.001)

        // Chromecast Ultra reports 25% -> device must sync to 25%, and KVO echo must NOT trigger SET_VOLUME back
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.25, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))

        XCTAssertEqual(backend.currentVolume, 0.25, accuracy: 0.001, "Device volume must sync to Chromecast volume on connect")
        XCTAssertEqual(backend.setSystemVolumeHistory.count, 1)
        XCTAssertTrue(sentSetVolumes.isEmpty, "Programmatic sync KVO echo must NEVER send SET_VOLUME back to Chromecast")
    }

    @MainActor
    func testHardwareVolumeButtonsAdjustChromecastUnmuteOnUpAndConvergeDeviceToExactStep() async {
        let backend = MockSystemVolumeBackend(initialVolume: 0.50)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var nextReqId = 10
        var sentCommands: [(reqId: Int, level: Double, muted: Bool?)] = []
        var verifyReqIds: [Int] = []
        var hudUpdates: [(level: Double, muted: Bool)] = []

        sync.onSendSetVolume = { level, muted in
            nextReqId += 1
            sentCommands.append((nextReqId, level, muted))
            return nextReqId
        }
        sync.onRequestReceiverStatus = {
            nextReqId += 1
            verifyReqIds.append(nextReqId)
            return nextReqId
        }
        sync.onVolumeStateUpdated = { level, muted, _, _, _, showHUD in
            if showHUD {
                hudUpdates.append((level, muted))
            }
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        verifyReqIds.removeAll()
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.25, isMuted: true, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))
        XCTAssertEqual(backend.currentVolume, 0.25, accuracy: 0.001)

        // User presses physical Volume Up (+1/16 = +0.0625 -> 0.3125 -> quantized 0.30 on 0.05-step Chromecast Ultra)
        backend.simulateUserHardwareVolumeChange(to: 0.3125)

        XCTAssertEqual(sentCommands.count, 1)
        XCTAssertEqual(sentCommands[0].level, 0.30, accuracy: 0.0001, "Chromecast Ultra 0.05 step must quantize 0.3125 -> 0.30")
        XCTAssertEqual(sentCommands[0].muted, false, "Pressing Volume Up while muted must atomically unmute")
        XCTAssertEqual(hudUpdates.last?.level ?? -1, 0.30, accuracy: 0.0001)
        XCTAssertEqual(hudUpdates.last?.muted, false)

        // Wait for post-settle verification GET_STATUS
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(verifyReqIds.count, 1)

        // Chromecast confirms 0.30 unmuted
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.30, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: verifyReqIds[0]))

        // Wait for hardware interaction cooldown so iOS slider converges silently from 0.3125 -> 0.30
        try? await Task.sleep(nanoseconds: 180_000_000)

        XCTAssertEqual(sync.effectiveVolumeLevel, 0.30, accuracy: 0.0001)
        XCTAssertFalse(sync.effectiveIsMuted)
        XCTAssertEqual(backend.currentVolume, 0.30, accuracy: 0.0005, "Device volume must converge to Chromecast's exact quantized 0.30")
        XCTAssertEqual(sentCommands.count, 1, "Device convergence echo must not re-send SET_VOLUME")
    }

    @MainActor
    func testGoogleTVOnePercentHardwareAndInAppVolumeStepsWithNeutralAnchorAndDroppedCommandRetry() async {
        let backend = MockSystemVolumeBackend(initialVolume: 0.80)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var nextReqId = 100
        var sentCommands: [(reqId: Int, level: Double, muted: Bool?)] = []
        var verifyReqIds: [Int] = []
        var hudUpdates: [(level: Double, muted: Bool)] = []

        sync.onSendSetVolume = { level, muted in
            nextReqId += 1
            sentCommands.append((nextReqId, level, muted))
            return nextReqId
        }
        sync.onRequestReceiverStatus = {
            nextReqId += 1
            verifyReqIds.append(nextReqId)
            return nextReqId
        }
        sync.onVolumeStateUpdated = { level, muted, _, _, _, showHUD in
            if showHUD {
                hudUpdates.append((level, muted))
            }
        }

        // Connect to Sony BRAVIA 4K VH2 (Google TV) at 46% muted, stepInterval 0.01
        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        verifyReqIds.removeAll()
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.46, isMuted: true, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 1))

        // Google TV anchors iPhone to neutral 0.50 (NOT 0.46) and preserves pre-cast 0.80
        XCTAssertEqual(sync.effectiveVolumeProfile, .googleTV)
        XCTAssertEqual(sync.uiStepIncrement, 0.01, accuracy: 0.0001, "Google TV remote step must be 1% (0.01), not 5%")
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001, "Google TV mode must anchor iPhone at neutral 0.50")
        XCTAssertEqual(sync.savedPreCastDeviceVolume ?? -1, 0.80, accuracy: 0.001)
        XCTAssertTrue(sentCommands.isEmpty)

        // 1. Hardware Volume Up (+0.0625 on iPhone) must step Google TV by EXACTLY +1% (0.46 -> 0.47) and unmute!
        backend.simulateUserHardwareVolumeChange(to: 0.5625)
        XCTAssertEqual(sentCommands.count, 1)
        XCTAssertEqual(sentCommands[0].level, 0.47, accuracy: 0.0001, "Hardware Volume Up on Google TV must go +1% (46% -> 47%), NOT +6%")
        XCTAssertEqual(sentCommands[0].muted, false, "Volume Up while muted must atomically unmute")
        XCTAssertEqual(hudUpdates.last?.level ?? -1, 0.47, accuracy: 0.0001)

        // Premature stale reply still at 0.46 must be fenced (tolerance < 0.01!) and NOT snap UI back to 46%
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.46, isMuted: true, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 0))
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.46, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: sentCommands[0].reqId))
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.47, accuracy: 0.0001, "Stale 46% echo must NOT pass 1% tolerance or snap UI backwards")

        // Post-settle GET_STATUS reports 0.46 (Google TV dropped the 1% step!) -> MUST retry once!
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(verifyReqIds.count, 1)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.46, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: verifyReqIds[0]))
        XCTAssertEqual(sentCommands.count, 2, "Dropped 1% Google TV command must trigger one automatic retry")
        XCTAssertEqual(sentCommands[1].level, 0.47, accuracy: 0.0001)

        // Second verification confirms TV settled at 0.47; cooldown re-anchors iPhone back to 0.50
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(verifyReqIds.count, 2)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.47, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: verifyReqIds[1]))

        try? await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.47, accuracy: 0.0001)
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001, "iPhone must silently re-anchor back to 0.50 after Google TV button press")
        XCTAssertEqual(sentCommands.count, 2, "Re-anchoring to 0.50 must NOT echo Volume Down back to Google TV")

        // 2. Hardware Volume Down (-0.0625 on iPhone) must step Google TV by EXACTLY -1% (0.47 -> 0.46)!
        backend.simulateUserHardwareVolumeChange(to: 0.4375)
        XCTAssertEqual(sentCommands.count, 3)
        XCTAssertEqual(sentCommands[2].level, 0.46, accuracy: 0.0001, "Hardware Volume Down on Google TV must go -1% (47% -> 46%)")
        try? await Task.sleep(nanoseconds: 140_000_000)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.46, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: verifyReqIds.last!))
        try? await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001)

        // 3. In-app remote + / - buttons also step by EXACTLY +1% / -1% without disturbing the 0.50 anchor
        let writesBeforeUI = backend.setSystemVolumeHistory.count
        sync.stepVolumeDirectionFromUI(1)
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.47, accuracy: 0.0001, "In-app + on Google TV must step +1%")
        try? await Task.sleep(nanoseconds: 140_000_000)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.47, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: verifyReqIds.last!))

        sync.stepVolumeDirectionFromUI(-1)
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.46, accuracy: 0.0001, "In-app - on Google TV must step -1%")
        XCTAssertEqual(backend.setSystemVolumeHistory.count, writesBeforeUI, "In-app +/- on Google TV must not churn iPhone volume")

        // 4. Ending cast restores user's original pre-cast 80% iPhone volume
        sync.updateSessionState(isCastingActive: false, isConnected: true, restoreDeviceVolumeOnEnd: true)
        XCTAssertEqual(backend.currentVolume, 0.80, accuracy: 0.001)
    }

    @MainActor
    func testGoogleTVContinuousHardwareBurstReanchorsAtRailsAndNeverStallsOrInverts() async {
        let backend = MockSystemVolumeBackend(initialVolume: 0.50)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var nextReqId = 250
        var sentCommands: [(reqId: Int, level: Double)] = []
        var verifyReqIds: [Int] = []

        sync.onSendSetVolume = { level, _ in
            nextReqId += 1
            sentCommands.append((nextReqId, level))
            return nextReqId
        }
        sync.onRequestReceiverStatus = {
            nextReqId += 1
            verifyReqIds.append(nextReqId)
            return nextReqId
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        verifyReqIds.removeAll()
        // Start Google TV at 20%
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 1))
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001)

        // Mash Volume Up 10 times in a row (+0.0625 each press):
        // At press #6 (0.875 >= 0.85), controller immediately re-anchors iPhone to 0.50 so presses #7..#10 never hit 1.0!
        for _ in 0..<10 {
            let nextVol = min(1.0, backend.currentVolume + 0.0625)
            backend.simulateUserHardwareVolumeChange(to: nextVol)
        }

        XCTAssertEqual(sync.effectiveVolumeLevel, 0.30, accuracy: 0.0001, "10 consecutive Volume Up presses on Google TV must move 20% -> 30% (+1% each)")
        XCTAssertLessThan(backend.currentVolume, 0.85, "Immediate rail re-anchor must keep iPhone away from 1.0 ceiling")

        // Trailing coalesced send delivers 0.30
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(sentCommands.last?.level ?? -1, 0.30, accuracy: 0.0001)

        // Verification confirms 0.30, then after cooldown iPhone re-anchors to 0.50
        try? await Task.sleep(nanoseconds: 140_000_000)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.30, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: verifyReqIds.last!))
        try? await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001)

        // Now test async delayed rail re-anchor where another Volume Up arrives BEFORE 0.50 KVO fires,
        // and then the delayed 0.50 KVO echo arrives — must NEVER trigger a bogus Volume Down!
        backend.emitEchoOnSetSystemVolume = false
        backend.deferCurrentVolumeMutation = true
        backend.currentVolume = 0.8125
        backend.deliverAsyncKVO(volume: 0.875) // Triggers immediate re-anchor write (0.50) — TV -> 31%
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.31, accuracy: 0.0001)

        backend.deliverAsyncKVO(volume: 0.9375) // User pressed Up again BEFORE 0.50 committed — TV -> 32%
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.32, accuracy: 0.0001)

        backend.deliverAsyncKVO(volume: 0.50) // Delayed echo of re-anchor write arrives — MUST be consumed!
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.32, accuracy: 0.0001, "Delayed rail re-anchor echo must NEVER invert into Volume Down")

        // Immediate Up then Down back to 0.50 after duplicate rail writes (0.875 -> 0.9375) must NOT be swallowed by a dangling duplicate 0.50 echo!
        backend.deliverAsyncKVO(volume: 0.5625) // Up -> 33%
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.33, accuracy: 0.0001)
        backend.deliverAsyncKVO(volume: 0.50)   // Real Down back to 0.50 -> 32%
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.32, accuracy: 0.0001, "Collapsed duplicate rail re-anchor writes must not swallow a real Volume Down back to 0.50")
    }

    @MainActor
    func testGoogleTVLockScreenPressesExternalRemoteChangeOmittedStepIntervalAnd100StepInference() async {
        let backend = MockSystemVolumeBackend(initialVolume: 0.40)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentLevels: [Double] = []
        sync.onSendSetVolume = { level, _ in
            sentLevels.append(level)
            return sentLevels.count
        }
        sync.isKeepAlivePlaying = { true }

        // Even with unknown model (.chromecast), a video receiver reporting master + 0.01 step infers .googleTV
        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast, deviceSupportsVideo: true, deviceIsSmartDisplay: false)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.04, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 1))
        XCTAssertEqual(sync.effectiveVolumeProfile, .googleTV, "100-step master-volume TV must infer Google TV profile")
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001, "Even when TV is at 4%, iPhone anchors at 0.50 so Volume Down never hits 0.0 rail")

        // External physical TV remote moves TV from 4% -> 18%: UI updates, iPhone stays at 0.50 without chatter
        let writesBeforeRemote = backend.setSystemVolumeHistory.count
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.18, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 0))
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.18, accuracy: 0.0001)
        XCTAssertEqual(backend.setSystemVolumeHistory.count, writesBeforeRemote, "External TV remote changes must not churn iPhone anchor")

        // Lock Screen (backgrounded): iOS stops programmatic writes, user presses Down 3 times -> 18% -> 17% -> 16% -> 15%
        backend.isApplicationActive = false
        backend.acceptProgrammaticWrites = false
        backend.simulateUserHardwareVolumeChange(to: 0.4375)
        backend.simulateUserHardwareVolumeChange(to: 0.3750)
        backend.simulateUserHardwareVolumeChange(to: 0.3125)
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.15, accuracy: 0.0001, "3 Lock Screen Volume Down presses must step Google TV 18% -> 15%")

        // Return to foreground -> re-anchors iPhone from 0.3125 back to 0.50 once interaction cooldown settles
        backend.isApplicationActive = true
        backend.acceptProgrammaticWrites = true
        sync.handleAppDidBecomeActive()
        try? await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001, "Returning to foreground after Lock Screen presses must re-anchor to 0.50")

        // Google TV that omits stepInterval in RECEIVER_STATUS must default to 0.01 (1%), NOT 0.05 (5%)
        let backend2 = MockSystemVolumeBackend(initialVolume: 0.50)
        let sync2 = HardwareVolumeSyncController(backend: backend2, timing: fastTiming)
        sync2.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        sync2.handleReceiverVolume(CastVolumeStatus(level: 0.30, isMuted: false, stepInterval: 0.05, controlType: .master, isKnown: true, requestId: 1, hasReportedStepInterval: false))
        XCTAssertEqual(sync2.stepInterval, 0.01, accuracy: 0.0001)
        XCTAssertEqual(sync2.uiStepIncrement, 0.01, accuracy: 0.0001)
        sync2.stepVolumeDirectionFromUI(1)
        XCTAssertEqual(sync2.effectiveVolumeLevel, 0.31, accuracy: 0.0001)
    }

    @MainActor
    func testGoogleTVLockScreenPeriodicPollDoesNotSwallowReturnToMidpointAndPartialStatusPreservesStepInterval() async {
        // 1. Lock Screen: Volume Down (0.50 -> 0.4375) -> cooldown + periodic 2s poll -> Volume Up back to 0.50
        let backend = MockSystemVolumeBackend(initialVolume: 0.80)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)
        var sentLevels: [Double] = []
        sync.onSendSetVolume = { level, _ in
            sentLevels.append(level)
            return sentLevels.count
        }
        sync.isKeepAlivePlaying = { true }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.25, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 1))
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001)

        backend.isApplicationActive = false
        backend.acceptProgrammaticWrites = false
        let writesBeforeLock = backend.setSystemVolumeHistory.count

        // Press Volume Down on Lock Screen (0.50 -> 0.4375 -> TV 24%)
        backend.simulateUserHardwareVolumeChange(to: 0.4375)
        XCTAssertEqual(sentLevels.last ?? -1, 0.24, accuracy: 0.0001)

        // Let cooldown expire and deliver a periodic RECEIVER_STATUS poll while still backgrounded
        try? await Task.sleep(nanoseconds: 140_000_000)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.24, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 99))
        XCTAssertEqual(backend.setSystemVolumeHistory.count, writesBeforeLock, "Must NOT queue phantom MPVolumeView writes while backgrounded")

        // Immediately press Volume Up on Lock Screen back to 0.50 -> MUST NOT be swallowed!
        backend.simulateUserHardwareVolumeChange(to: 0.50)
        XCTAssertEqual(sentLevels.last ?? -1, 0.25, accuracy: 0.0001, "Lock Screen Volume Up returning to 0.50 after periodic poll must NOT be swallowed")

        // 2. Partial RECEIVER_STATUS omitting stepInterval must preserve previously reported 0.04 on a 25-step Google TV
        let backend2 = MockSystemVolumeBackend(initialVolume: 0.50)
        let sync2 = HardwareVolumeSyncController(backend: backend2, timing: fastTiming)
        sync2.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        sync2.handleReceiverVolume(CastVolumeStatus(level: 0.40, isMuted: false, stepInterval: 0.04, controlType: .master, isKnown: true, requestId: 1, hasReportedStepInterval: true))
        XCTAssertEqual(sync2.stepInterval, 0.04, accuracy: 0.0001)

        // Follow-up partial RECEIVER_STATUS omits stepInterval
        sync2.handleReceiverVolume(CastVolumeStatus(level: 0.40, isMuted: false, stepInterval: 0.05, controlType: .master, isKnown: true, requestId: 2, hasReportedStepInterval: false))
        XCTAssertEqual(sync2.stepInterval, 0.04, accuracy: 0.0001, "Follow-up partial RECEIVER_STATUS must preserve previously reported stepInterval")
        XCTAssertEqual(sync2.uiStepIncrement, 0.04, accuracy: 0.0001)
        sync2.stepVolumeDirectionFromUI(1)
        XCTAssertEqual(sync2.effectiveVolumeLevel, 0.44, accuracy: 0.0001)

        // 3. In-app +/- and mute before hasReceivedTVVolume (e.g. mid-switch while UI shows --%) must be ignored
        let backend3 = MockSystemVolumeBackend(initialVolume: 0.50)
        let sync3 = HardwareVolumeSyncController(backend: backend3, timing: fastTiming)
        var staleCommands = 0
        sync3.onSendSetVolume = { _, _ in staleCommands += 1; return staleCommands }
        sync3.onSendSetMuted = { _ in staleCommands += 1; return staleCommands }

        sync3.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        sync3.handleReceiverVolume(CastVolumeStatus(level: 0.70, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))
        // Switch to Google TV B (hasReceivedTVVolume resets to false while waiting for initial RECEIVER_STATUS)
        sync3.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV, resetTVVolume: true)
        sync3.stepVolumeDirectionFromUI(1)
        sync3.toggleMuteFromUI()
        XCTAssertEqual(staleCommands, 0, "In-app +/- and mute before initial RECEIVER_STATUS must be ignored")

        // TV B's real initial volume (15%) must be adopted immediately, never fenced by a stale command hold
        sync3.handleReceiverVolume(CastVolumeStatus(level: 0.15, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 2))
        XCTAssertEqual(sync3.effectiveVolumeLevel, 0.15, accuracy: 0.0001)
    }

    @MainActor
    func testChromecastStaleBroadcastAndPrematureEchoAreFencedAndDroppedCommandRetriesOnce() async {
        let backend = MockSystemVolumeBackend(initialVolume: 0.20)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var nextReqId = 100
        var sentCommands: [(reqId: Int, level: Double)] = []
        var verifyReqIds: [Int] = []
        var observedUILevels: [Double] = []

        sync.onSendSetVolume = { level, _ in
            nextReqId += 1
            sentCommands.append((nextReqId, level))
            return nextReqId
        }
        sync.onRequestReceiverStatus = {
            nextReqId += 1
            verifyReqIds.append(nextReqId)
            return nextReqId
        }
        sync.onVolumeStateUpdated = { level, _, _, _, _, _ in
            observedUILevels.append(level)
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        verifyReqIds.removeAll()
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))
        observedUILevels.removeAll()

        // User presses Volume Up: 0.20 -> 0.2625 -> quantized target 0.25 on 0.05-step Chromecast Ultra
        backend.simulateUserHardwareVolumeChange(to: 0.2625)
        XCTAssertEqual(sentCommands.count, 1)
        XCTAssertEqual(sentCommands[0].level, 0.25, accuracy: 0.0001)
        XCTAssertEqual(observedUILevels.last ?? -1, 0.25, accuracy: 0.0001)

        // Receiver emits a stale unsolicited broadcast (reqId=0) AND a premature direct reply still at 0.20
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 0))
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: sentCommands[0].reqId))

        XCTAssertEqual(sync.effectiveVolumeLevel, 0.25, accuracy: 0.0001, "Stale/premature receiver echoes must NOT snap UI backwards")
        XCTAssertEqual(observedUILevels, [0.25])

        // Post-settle verification GET_STATUS runs -> receiver STILL reports 0.20 (dropped SET_VOLUME!)
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(verifyReqIds.count, 1)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: verifyReqIds[0]))

        // Must automatically retry SET_VOLUME(0.25) ONCE
        XCTAssertEqual(sentCommands.count, 2, "Dropped SET_VOLUME must trigger one automatic retry")
        XCTAssertEqual(sentCommands[1].level, 0.25, accuracy: 0.0001)

        // Second verification confirms receiver settled at 0.25
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(verifyReqIds.count, 2)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.25, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: verifyReqIds[1]))

        try? await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.25, accuracy: 0.0001)
        XCTAssertEqual(backend.currentVolume, 0.25, accuracy: 0.0005)
    }

    @MainActor
    func testAuthoritativeMismatchAfterRetryConvergesBothDeviceAndUIToReceiverGroundTruth() async {
        let backend = MockSystemVolumeBackend(initialVolume: 0.20)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var nextReqId = 200
        var sentCommands: [(reqId: Int, level: Double)] = []
        var verifyReqIds: [Int] = []

        sync.onSendSetVolume = { level, _ in
            nextReqId += 1
            sentCommands.append((nextReqId, level))
            return nextReqId
        }
        sync.onRequestReceiverStatus = {
            nextReqId += 1
            verifyReqIds.append(nextReqId)
            return nextReqId
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        verifyReqIds.removeAll()
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.04, controlType: .attenuation, isKnown: true, requestId: 1))

        // User presses Volume Up targeting 0.28, but receiver only settles on 0.24
        backend.simulateUserHardwareVolumeChange(to: 0.2625)
        XCTAssertEqual(sentCommands.count, 1)

        // Verification 1 -> receiver reports 0.24 -> retry once
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(verifyReqIds.count, 1)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.24, isMuted: false, stepInterval: 0.04, controlType: .attenuation, isKnown: true, requestId: verifyReqIds[0]))
        XCTAssertEqual(sentCommands.count, 2)

        // Verification 2 -> receiver STILL insists on 0.24 -> must converge UI AND device to 0.24!
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(verifyReqIds.count, 2)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.24, isMuted: false, stepInterval: 0.04, controlType: .attenuation, isKnown: true, requestId: verifyReqIds[1]))

        try? await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.24, accuracy: 0.0001, "UI must converge to receiver's authoritative 0.24")
        XCTAssertEqual(backend.currentVolume, 0.24, accuracy: 0.0005, "Device volume must converge to receiver's authoritative 0.24")
        XCTAssertEqual(sentCommands.count, 2, "Must not loop retries forever after converging")
    }

    @MainActor
    func testRapidHardwareButtonBurstCoalescesAndConvergesWithoutFloodingChromecast() async {
        let backend = MockSystemVolumeBackend(initialVolume: 0.20)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var nextReqId = 300
        var sentCommands: [(reqId: Int, level: Double)] = []
        var verifyReqIds: [Int] = []

        sync.onSendSetVolume = { level, _ in
            nextReqId += 1
            sentCommands.append((nextReqId, level))
            return nextReqId
        }
        sync.onRequestReceiverStatus = {
            nextReqId += 1
            verifyReqIds.append(nextReqId)
            return nextReqId
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        verifyReqIds.removeAll()
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))

        // 4 rapid button presses inside the coalesce window
        backend.simulateUserHardwareVolumeChange(to: 0.2625)
        backend.simulateUserHardwareVolumeChange(to: 0.3250)
        backend.simulateUserHardwareVolumeChange(to: 0.3875)
        backend.simulateUserHardwareVolumeChange(to: 0.4500)

        // Only the leading press should have fired synchronously
        XCTAssertEqual(sentCommands.count, 1)
        XCTAssertEqual(sentCommands[0].level, 0.25, accuracy: 0.0001)

        // Wait for trailing coalesced send
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(sentCommands.count, 2, "Rapid 4-press burst must coalesce into leading + single trailing SET_VOLUME")
        XCTAssertEqual(sentCommands[1].level, 0.45, accuracy: 0.0001)

        // Out-of-order reply for press #1 (0.25) must be ignored
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.25, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: sentCommands[0].reqId))
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.45, accuracy: 0.0001)

        // Verification confirms 0.45
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(verifyReqIds.count, 1)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.45, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: verifyReqIds[0]))

        try? await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.45, accuracy: 0.0001)
        XCTAssertEqual(backend.currentVolume, 0.45, accuracy: 0.0005)
    }

    // MARK: - Async KVO Echo Queue, Bluetooth Quantization & Coalescing

    @MainActor
    func testAsyncDelayedProgrammaticWritesDoNotTriggerFalseButtonPresses() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.24)
        backend.emitEchoOnSetSystemVolume = false
        backend.deferCurrentVolumeMutation = true
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentSetVolumes: [Double] = []
        sync.onSendSetVolume = { level, _ in
            sentSetVolumes.append(level)
            return sentSetVolumes.count
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.25, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))

        // Receiver steps 0.30 then 0.35 before iOS finishes delivering async KVO for 0.30
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.30, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 0))
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.35, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 0))

        // Delayed KVO echoes arrive in order
        backend.deliverAsyncKVO(volume: 0.30)
        backend.deliverAsyncKVO(volume: 0.35)

        XCTAssertTrue(sentSetVolumes.isEmpty, "Delayed async KVO echoes from rapid programmatic writes must never trigger false SET_VOLUME commands")
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.35, accuracy: 0.0001)
    }

    @MainActor
    func testBluetoothQuantizedEchoIsConsumedSoImmediateNextButtonPressWorks() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.20)
        // Simulate 16-step Bluetooth AVRCP rounding (0.28 -> 4/16 = 0.25)
        backend.programmaticWriteQuantizer = { raw in (raw * 16).rounded() / 16 }
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentSetVolumes: [Double] = []
        sync.onSendSetVolume = { level, _ in
            sentSetVolumes.append(level)
            return sentSetVolumes.count
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.28, isMuted: false, stepInterval: 0.04, controlType: .attenuation, isKnown: true, requestId: 1))
        XCTAssertEqual(backend.currentVolume, 0.25, accuracy: 0.0001)
        XCTAssertTrue(sentSetVolumes.isEmpty)

        // Immediately (within programmaticEchoWindow!), user presses Volume Up: 4/16 (0.25) -> 5/16 (0.3125)
        // Note |0.3125 - 0.28| = 0.0325 <= 0.035; because the 0.25 echo was CONSUMED, this real press MUST NOT be swallowed!
        backend.simulateUserHardwareVolumeChange(to: 0.3125)

        XCTAssertEqual(sentSetVolumes.count, 1, "Consumed Bluetooth echo must never swallow an immediate subsequent hardware button press")
        XCTAssertEqual(sentSetVolumes[0], 0.32, accuracy: 0.0001)
    }

    @MainActor
    func testForegroundCoalescedKVODuringPendingProgrammaticWriteDoesNotInvertDirection() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.80)
        backend.emitEchoOnSetSystemVolume = false
        backend.deferCurrentVolumeMutation = true
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentSetVolumes: [Double] = []
        sync.onSendSetVolume = { level, _ in
            sentSetVolumes.append(level)
            return sentSetVolumes.count
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        // Receiver reports 0.20 -> programmatic write 0.20 is in flight (deferred 30-50ms) while backend.currentVolume is still 0.80
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))
        XCTAssertEqual(backend.currentVolume, 0.80, accuracy: 0.001)

        // User immediately presses Volume Up and iOS coalesces KVO directly to 0.2625 (0.20 + 0.0625)
        backend.deliverAsyncKVO(volume: 0.2625)

        XCTAssertEqual(sentSetVolumes.count, 1)
        XCTAssertEqual(sentSetVolumes[0], 0.25, accuracy: 0.0001, "Coalesced foreground KVO must anchor to pending write (0.20) so Volume Up raises Chromecast to 25%, never lowering")
    }

    @MainActor
    func testExternalTVRemoteChangeSyncsDeviceWithoutEchoLoopOrBluetoothPollChatter() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.24)
        backend.programmaticWriteQuantizer = { raw in (raw * 16).rounded() / 16 }
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentSetVolumes: [Double] = []
        sync.onSendSetVolume = { level, _ in
            sentSetVolumes.append(level)
            return sentSetVolumes.count
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.24, isMuted: false, stepInterval: 0.04, controlType: .attenuation, isKnown: true, requestId: 1))
        let initialWrites = backend.setSystemVolumeHistory.count

        // External Cast controller raises volume from 24% -> 44%
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.44, isMuted: false, stepInterval: 0.04, controlType: .attenuation, isKnown: true, requestId: 0))
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.44, accuracy: 0.0001)
        XCTAssertEqual(backend.setSystemVolumeHistory.count, initialWrites + 1)
        XCTAssertTrue(sentSetVolumes.isEmpty, "External remote sync must never echo SET_VOLUME back")

        // 5 subsequent periodic 2s polls reporting unchanged 0.44 must NOT repeatedly hammer setSystemVolume
        for req in 10..<15 {
            sync.handleReceiverVolume(CastVolumeStatus(level: 0.44, isMuted: false, stepInterval: 0.04, controlType: .attenuation, isKnown: true, requestId: req))
        }
        XCTAssertEqual(backend.setSystemVolumeHistory.count, initialWrites + 1, "Unchanged periodic polls must not chatter on quantized routes")
        XCTAssertTrue(sentSetVolumes.isEmpty)
    }

    // MARK: - Background Divergence, Boundaries, Audio Focus & Route Changes

    @MainActor
    func testBackgroundDivergedBoundaryPressAtZeroAndOneAppliesRelativeStepInsteadOfBlastingOrMuting() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.9375)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentLevels: [Double] = []
        sync.onSendSetVolume = { level, _ in
            sentLevels.append(level)
            return sentLevels.count
        }
        sync.isKeepAlivePlaying = { true }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.95, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))

        // Lock device; iOS ignores programmatic MPVolumeView writes in background
        backend.isApplicationActive = false
        backend.acceptProgrammaticWrites = false
        backend.currentVolume = 0.9375

        // Another controller lowers Chromecast from 95% -> 20% while iPhone stayed at 0.9375
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 0))

        // User presses Volume Up ONCE on Lock Screen (0.9375 -> 1.0, +0.0625)
        backend.simulateUserHardwareVolumeChange(to: 1.0)
        XCTAssertEqual(sentLevels.last ?? -1, 0.25, accuracy: 0.0001, "Diverged Volume Up hitting 1.0 must step Chromecast to 25%, NEVER blast to 100%")

        // Now test lower boundary: Chromecast is at 45%, iPhone locked at 0.0625, user presses Volume Down once (0.0625 -> 0.0)
        let backend2 = MockSystemVolumeBackend(initialVolume: 0.0625)
        let sync2 = HardwareVolumeSyncController(backend: backend2, timing: fastTiming)
        var sentLevels2: [Double] = []
        sync2.onSendSetVolume = { level, _ in
            sentLevels2.append(level)
            return sentLevels2.count
        }
        sync2.isKeepAlivePlaying = { true }
        sync2.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        sync2.handleReceiverVolume(CastVolumeStatus(level: 0.05, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))
        backend2.isApplicationActive = false
        backend2.acceptProgrammaticWrites = false
        backend2.currentVolume = 0.0625
        sync2.handleReceiverVolume(CastVolumeStatus(level: 0.45, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 0))

        backend2.simulateUserHardwareVolumeChange(to: 0.0)
        XCTAssertEqual(sentLevels2.last ?? -1, 0.40, accuracy: 0.0001, "Diverged Volume Down hitting 0.0 must step Chromecast to 40%, NEVER slam to 0%")

        // Contrast: when synced near 0.0 (Chromecast 5%, phone 0.05), pressing Volume Down to 0.0 MUST reach 0.0
        let backend3 = MockSystemVolumeBackend(initialVolume: 0.05)
        let sync3 = HardwareVolumeSyncController(backend: backend3, timing: fastTiming)
        var sentLevels3: [Double] = []
        sync3.onSendSetVolume = { level, _ in
            sentLevels3.append(level)
            return sentLevels3.count
        }
        sync3.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        sync3.handleReceiverVolume(CastVolumeStatus(level: 0.05, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))
        backend3.simulateUserHardwareVolumeChange(to: 0.0)
        XCTAssertEqual(sentLevels3.last ?? -1, 0.0, accuracy: 0.0001, "Synced Volume Down to 0.0 must cleanly reach 0%")
    }

    @MainActor
    func testBackgroundDivergedHardwarePressAppliesRelativeDeltaInsteadOfJumpingBackward() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.20)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentLevels: [Double] = []
        sync.onSendSetVolume = { level, _ in
            sentLevels.append(level)
            return sentLevels.count
        }
        sync.isKeepAlivePlaying = { true }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))
        XCTAssertEqual(backend.currentVolume, 0.20, accuracy: 0.001)

        // Device locks/backgrounds; iOS stops accepting programmatic MPVolumeView slider writes
        backend.isApplicationActive = false
        backend.acceptProgrammaticWrites = false

        // Another controller turns Chromecast up to 40%; device stayed at 0.20 in background
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.40, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 0))
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.40, accuracy: 0.0001)
        XCTAssertEqual(backend.currentVolume, 0.20, accuracy: 0.001)

        // User presses Volume Up on Lock Screen (0.20 -> 0.2625, +0.0625)
        backend.simulateUserHardwareVolumeChange(to: 0.2625)

        XCTAssertEqual(sentLevels.count, 1)
        XCTAssertEqual(sentLevels[0], 0.45, accuracy: 0.0001, "Pressing Volume Up when background iOS lagged behind Chromecast must move UP (40% -> 45%), never DOWN to 25%")
    }

    @MainActor
    func testBackgroundOtherAudioPlayingDoesNotHijackTVVolume() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.30)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentLevels: [Double] = []
        sync.onSendSetVolume = { level, _ in
            sentLevels.append(level)
            return sentLevels.count
        }
        sync.isKeepAlivePlaying = { false }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.30, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 1))

        backend.isApplicationActive = false
        backend.isOtherAudioPlaying = true
        backend.simulateUserHardwareVolumeChange(to: 0.80)

        XCTAssertTrue(sentLevels.isEmpty, "Must not hijack another app's volume buttons when SafariCast does not own background audio")
    }

    @MainActor
    func testAudioRouteChangeConnectingAirPodsDoesNotBlastTVVolume() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.50)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentLevels: [Double] = []
        sync.onSendSetVolume = { level, _ in
            sentLevels.append(level)
            return sentLevels.count
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.22, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 1))
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001)

        // User puts in AirPods whose stored volume was 78%
        backend.simulateRouteChange(reason: .newDeviceAvailable, newRouteVolume: 0.78)

        XCTAssertTrue(sentLevels.isEmpty, "Connecting AirPods must NEVER push AirPods volume onto the TV")
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.22, accuracy: 0.0001)
    }

    // MARK: - Fixed Receivers, Reconnects, Stop/Restart, Background Restore & UI Controls

    @MainActor
    func testFixedVolumeReceiverDoesNotHijackButtonsAndSwitchingToGoogleTVReArmsSync() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.45)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentLevels: [Double] = []
        var sentMutes: [Bool] = []
        sync.onSendSetVolume = { level, _ in
            sentLevels.append(level)
            return sentLevels.count
        }
        sync.onSendSetMuted = { muted in
            sentMutes.append(muted)
            return sentMutes.count
        }

        // Connect to Master Bedroom TV (fixed volume at 1.0)
        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        sync.handleReceiverVolume(CastVolumeStatus(level: 1.0, isMuted: false, stepInterval: 0.04, controlType: .fixed, isKnown: true, requestId: 1))

        XCTAssertFalse(backend.isObserving, "Fixed-volume receiver must stop observing hardware volume buttons")
        XCTAssertEqual(backend.currentVolume, 0.45, accuracy: 0.001, "Fixed-volume receiver must NEVER pin iPhone volume to 100%")

        backend.simulateUserHardwareVolumeChange(to: 0.75)
        sync.toggleMuteFromUI()
        XCTAssertTrue(sentLevels.isEmpty)
        XCTAssertTrue(sentMutes.isEmpty, "toggleMuteFromUI must be a no-op on fixed-volume receivers")

        // Switch to Family Room BRAVIA Google TV (master volume at 0.24, 1% steps)
        sync.updateSessionState(isCastingActive: true, isConnected: false, volumeProfile: .googleTV, resetTVVolume: true)
        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.24, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 2))

        XCTAssertTrue(backend.isObserving, "Switching from fixed TV to Google TV must re-arm hardware volume control")
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001, "Google TV must anchor iPhone from 0.75 to 0.50")

        backend.simulateUserHardwareVolumeChange(to: 0.5625)
        XCTAssertEqual(sentLevels, [0.25], "Google TV Volume Up must step +1% (24% -> 25%)")
    }

    @MainActor
    func testStopThenQuickRestartConsumesDelayedRestoreEchoAndRefreshesTVVolume() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.80)
        backend.emitEchoOnSetSystemVolume = false
        backend.deferCurrentVolumeMutation = true
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var sentSetVolumes: [Double] = []
        var receiverStatusRequests = 0
        sync.onSendSetVolume = { level, _ in
            sentSetVolumes.append(level)
            return sentSetVolumes.count
        }
        sync.onRequestReceiverStatus = {
            receiverStatusRequests += 1
            return 100 + receiverStatusRequests
        }

        // Start cast on Google TV: TV at 0.20, iPhone anchored to 0.50
        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 1))
        backend.deliverAsyncKVO(volume: 0.50)

        // Stop cast -> initiates async restore to 0.80; immediately restart before 0.80 KVO arrives
        receiverStatusRequests = 0
        sync.updateSessionState(isCastingActive: false, isConnected: true)
        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)

        XCTAssertEqual(sync.savedPreCastDeviceVolume ?? -1, 0.80, accuracy: 0.001, "Quick restart must preserve user's original pre-cast 80% volume")
        XCTAssertEqual(receiverStatusRequests, 1, "Restarting cast must request fresh RECEIVER_STATUS instead of yanking phone to stale pre-stop volume")

        // TV reports fresh volume 0.35; delayed restore KVO (0.80) from the stopped session arrives right after
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.35, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 101))
        backend.deliverAsyncKVO(volume: 0.80)

        XCTAssertTrue(sentSetVolumes.isEmpty, "Delayed restore KVO echo across stop->restart must NEVER blast TV to pre-cast phone volume")
    }

    @MainActor
    func testBackgroundFinishedDefersPreCastVolumeRestoreUntilForegroundActive() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.75)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 1))
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001)

        // Playback finishes while iPhone screen is locked (backgrounded)
        backend.isApplicationActive = false
        sync.updateSessionState(isCastingActive: false, isConnected: true, restoreDeviceVolumeOnEnd: true)
        XCTAssertNil(backend.lastRestoredVolume, "Should not attempt MPVolumeView restore while backgrounded")
        XCTAssertEqual(sync.pendingRestoreDeviceVolume ?? -1, 0.75, accuracy: 0.001)

        // User unlocks / returns to foreground -> deferred restore commits immediately
        backend.isApplicationActive = true
        sync.handleAppDidBecomeActive()
        XCTAssertNil(sync.pendingRestoreDeviceVolume)
        XCTAssertEqual(backend.currentVolume, 0.75, accuracy: 0.001, "Returning to foreground after background finish must restore pre-cast phone volume")
    }

    @MainActor
    func testTransientReconnectDuringCommandHoldClearsStaleHoldAndConvergesToFreshTVVolume() {
        let backend = MockSystemVolumeBackend(initialVolume: 0.50)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var receiverStatusRequests = 0
        sync.onSendSetVolume = { _, _ in 10 }
        sync.onRequestReceiverStatus = {
            receiverStatusRequests += 1
            return 20 + receiverStatusRequests
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 1))

        // Press Volume Up (enters commandHoldDuration at 21%) then socket drops and reconnects within hold window
        backend.simulateUserHardwareVolumeChange(to: 0.5625)
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.21, accuracy: 0.0001)

        receiverStatusRequests = 0
        sync.updateSessionState(isCastingActive: true, isConnected: false, volumeProfile: .googleTV)
        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .googleTV)
        XCTAssertEqual(receiverStatusRequests, 1, "Reconnect must immediately refresh receiver volume")

        // Post-reconnect RECEIVER_STATUS arrives with TV's real volume (0.20) -> must be adopted immediately
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.20, isMuted: false, stepInterval: 0.01, controlType: .master, isKnown: true, requestId: 21))
        XCTAssertEqual(sync.effectiveVolumeLevel, 0.20, accuracy: 0.0001, "Stale pre-drop command hold must not discard fresh post-reconnect TV state")
    }

    @MainActor
    func testInAppSetVolumeStepDownAndToggleMuteWithChromecastRetry() async {
        let backend = MockSystemVolumeBackend(initialVolume: 0.50)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)

        var nextReqId = 500
        var sentLevels: [Double] = []
        var sentMutes: [Bool] = []
        var verifyReqIds: [Int] = []

        sync.onSendSetVolume = { level, _ in
            nextReqId += 1
            sentLevels.append(level)
            return nextReqId
        }
        sync.onSendSetMuted = { muted in
            nextReqId += 1
            sentMutes.append(muted)
            return nextReqId
        }
        sync.onRequestReceiverStatus = {
            nextReqId += 1
            verifyReqIds.append(nextReqId)
            return nextReqId
        }

        sync.updateSessionState(isCastingActive: true, isConnected: true, volumeProfile: .chromecast)
        verifyReqIds.removeAll()
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.40, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: 1))

        // setVolumeFromUI quantizes to Chromecast stepInterval (0.33 -> 0.35 on 0.05-step Ultra) and syncs device
        sync.setVolumeFromUI(0.33)
        XCTAssertEqual(sentLevels.last ?? -1, 0.35, accuracy: 0.0001)
        XCTAssertEqual(backend.currentVolume, 0.35, accuracy: 0.001)

        // Confirm 0.35
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertFalse(verifyReqIds.isEmpty)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.35, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: verifyReqIds.last!))

        // stepVolumeDirectionFromUI(-1) steps down cleanly by 0.05 -> 0.30
        sync.stepVolumeDirectionFromUI(-1)
        XCTAssertEqual(sentLevels.last ?? -1, 0.30, accuracy: 0.0001)
        XCTAssertEqual(backend.currentVolume, 0.30, accuracy: 0.001)
        try? await Task.sleep(nanoseconds: 140_000_000)
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.30, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: verifyReqIds.last!))

        // toggleMuteFromUI -> receiver drops mute once -> automatic retry succeeds
        sync.toggleMuteFromUI()
        XCTAssertEqual(sentMutes, [true])
        try? await Task.sleep(nanoseconds: 140_000_000)
        let muteVerify1 = verifyReqIds.last!
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.30, isMuted: false, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: muteVerify1))
        XCTAssertEqual(sentMutes, [true, true], "Dropped mute command must automatically retry once")

        try? await Task.sleep(nanoseconds: 140_000_000)
        let muteVerify2 = verifyReqIds.last!
        sync.handleReceiverVolume(CastVolumeStatus(level: 0.30, isMuted: true, stepInterval: 0.05, controlType: .attenuation, isKnown: true, requestId: muteVerify2))
        XCTAssertTrue(sync.effectiveIsMuted)
    }

    // MARK: - End-to-End CastController Lifecycle: Google TV vs Chromecast & SharePlay Isolation

    @MainActor
    func testEndToEndCastControllerGoogleTVOnePercentVsChromecastFivePercentAndSharePlayIsolation() async {
        let backend = MockSystemVolumeBackend(initialVolume: 0.60)
        let sync = HardwareVolumeSyncController(backend: backend, timing: fastTiming)
        let controller = CastController(volumeSync: sync)

        let braviaTV = CastDevice(
            id: "tv-bravia",
            name: "Family Room TV",
            model: "BRAVIA 4K VH2",
            endpoint: .hostPort(host: "192.168.1.40", port: 8009),
            supportsVideo: true
        )
        let chromecastUltra = CastDevice(
            id: "tv-den-ultra",
            name: "Den TV",
            model: "Chromecast Ultra",
            endpoint: .hostPort(host: "192.168.1.41", port: 8009),
            supportsVideo: true
        )

        var sentSetVolumePayloads: [[String: Any]] = []
        controller.client.testSendInterceptor = { ns, _, payload in
            if ns == "urn:x-cast:com.google.cast.receiver", (payload["type"] as? String) == "SET_VOLUME" {
                sentSetVolumePayloads.append(payload)
            }
        }

        let payload = makePayload()
        controller.selectedDevice = braviaTV
        controller.isConnected = true
        controller.startCasting(payload: payload, startTime: 0, honorPayloadDevice: true)

        // Google TV (BRAVIA 4K VH2) reports initial RECEIVER_STATUS with volume 0.30 (0.01 step, master)
        controller.client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "requestId": 1,
                "status": [
                    "volume": [
                        "level": 0.30000001192092896,
                        "muted": false,
                        "stepInterval": 0.009999999776482582,
                        "controlType": "master"
                    ],
                    "applications": [[
                        "appId": CastClient.defaultMediaReceiverAppId,
                        "transportId": "tid-bravia",
                        "sessionId": "sess-bravia"
                    ]]
                ]
            ]
        )
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(controller.volumeSync.effectiveVolumeProfile, .googleTV)
        XCTAssertEqual(controller.mediaStatus.volumeLevel, 0.30, accuracy: 0.0001)
        XCTAssertEqual(backend.currentVolume, 0.50, accuracy: 0.001, "Google TV must anchor iPhone at 0.50 instead of 30%")
        XCTAssertTrue(sentSetVolumePayloads.isEmpty)

        // User presses physical Volume Up (+0.0625 on iPhone) -> Google TV must go up EXACTLY 1% (30% -> 31%)!
        backend.simulateUserHardwareVolumeChange(to: 0.5625)
        controller.client.flushQueueForTesting()

        XCTAssertEqual(sentSetVolumePayloads.count, 1)
        let volDict = sentSetVolumePayloads[0]["volume"] as? [String: Any]
        XCTAssertEqual((volDict?["level"] as? NSNumber)?.doubleValue ?? -1, 0.31, accuracy: 0.0001, "Google TV Volume Up must step +1% (0.30 -> 0.31)")
        XCTAssertEqual(controller.mediaStatus.volumeLevel, 0.31, accuracy: 0.0001)
        XCTAssertEqual(controller.volumeHUDState?.deviceName, "Family Room TV")
        XCTAssertEqual(controller.volumeHUDState?.level ?? -1, 0.31, accuracy: 0.0001)

        // In-app Volume Down (-) on Google TV must go down EXACTLY 1% (31% -> 30%)!
        controller.stepVolumeDown()
        try? await Task.sleep(nanoseconds: 80_000_000)
        controller.client.flushQueueForTesting()
        XCTAssertEqual(controller.mediaStatus.volumeLevel, 0.30, accuracy: 0.0001, "Google TV in-app Volume Down must step -1% (0.31 -> 0.30)")

        // In-flight MEDIA_STATUS poll arrives — must NOT clobber volumeSync state!
        controller.client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-bravia",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 1,
                    "playerState": "PLAYING",
                    "currentTime": 12.0,
                    "media": ["duration": 3600.0]
                ]]
            ]
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(controller.mediaStatus.volumeLevel, 0.30, accuracy: 0.0001, "MEDIA_STATUS poll must never clobber volumeSync state")

        // Cancelling a pending device confirmation sheet over an active cast must keep/re-arm volume sync
        controller.requestDeviceConfirmation(for: makePayload(deviceId: nil, deviceName: nil))
        controller.client.onConnectionStateChange?(true, nil)
        try? await Task.sleep(nanoseconds: 30_000_000)
        controller.cancelPendingDeviceConfirmation()
        XCTAssertTrue(backend.isObserving, "Cancelling confirmation sheet over an active TV cast must re-arm hardware volume control")

        // Playback FINISHED disables volume control and restores 60%; subsequent reconnect must NOT re-arm!
        controller.client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-bravia",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 1,
                    "playerState": "IDLE",
                    "idleReason": "FINISHED",
                    "currentTime": 3600.0
                ]]
            ]
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(backend.isObserving, "IDLE(FINISHED) must stop hardware volume interception")
        XCTAssertEqual(backend.currentVolume, 0.60, accuracy: 0.001, "IDLE(FINISHED) must restore pre-cast phone volume")

        controller.client.onConnectionStateChange?(true, nil)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(backend.isObserving, "Reconnect after IDLE(FINISHED) must NOT re-arm hardware volume hijacking")

        // Switch to Den TV (Chromecast Ultra, 0.05 step, attenuation) -> uses Chromecast 5% + 1:1 synced volume!
        controller.selectedDevice = chromecastUltra
        controller.isConnected = true
        controller.startCasting(payload: makePayload(deviceId: chromecastUltra.id, deviceName: chromecastUltra.name), startTime: 0, honorPayloadDevice: true)
        controller.client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "requestId": 2,
                "status": [
                    "volume": ["level": 0.15000000596046448, "muted": false, "stepInterval": 0.05000000074505806, "controlType": "attenuation"],
                    "applications": [[
                        "appId": CastClient.defaultMediaReceiverAppId,
                        "transportId": "tid-ultra",
                        "sessionId": "sess-ultra"
                    ]]
                ]
            ]
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(controller.volumeSync.effectiveVolumeProfile, .chromecast)
        XCTAssertEqual(backend.currentVolume, 0.15, accuracy: 0.001, "Chromecast Ultra must keep 1:1 synced iPhone volume")

        // In-app stepVolumeUp on Chromecast Ultra must step by 5% (0.15 -> 0.20) and sync device immediately
        sentSetVolumePayloads.removeAll()
        controller.stepVolumeUp()
        controller.client.flushQueueForTesting()
        XCTAssertEqual(controller.mediaStatus.volumeLevel, 0.20, accuracy: 0.0001, "Chromecast Ultra in-app + must keep 5% step")
        XCTAssertEqual(backend.currentVolume, 0.20, accuracy: 0.001)
        let stepVolDict = sentSetVolumePayloads.last?["volume"] as? [String: Any]
        XCTAssertEqual((stepVolDict?["level"] as? NSNumber)?.doubleValue ?? -1, 0.20, accuracy: 0.0001)

        // Switching to local/SharePlay must synchronously stop volume interception & restore 60% BEFORE local playback
        controller.watchLocally(payload: payload, startTime: 0)
        XCTAssertFalse(backend.isObserving, "Local/SharePlay playback must synchronously stop TV hardware volume interception")
        XCTAssertEqual(backend.currentVolume, 0.60, accuracy: 0.001, "Switching to SharePlay must synchronously restore pre-cast device volume")

        // Exiting local mode must NOT re-arm TV hardware volume hijacking
        controller.sharePlay.exitLocalMode()
        controller.client.onConnectionStateChange?(true, nil)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(backend.isObserving, "Exiting local playback must NOT re-arm TV hardware volume hijacking")

        controller.client.disconnect()
    }
}
