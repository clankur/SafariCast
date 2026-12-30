#if canImport(MediaDevice)
import CryptoKit
import Darwin
import dnssd
import ExtensionFoundation
import Foundation
import MediaDevice
import Network
import OSLog
import UniformTypeIdentifiers

/// Native iOS 27 Control Center MediaDeviceExtension entry point.
/// Uses the standard ExtensionFoundation `@main struct` pattern delegating to a
/// `@MainActor` controller with an eagerly bound `MediaDeviceRoutingManager`.
@main
@MainActor
struct SafariCastMediaDeviceExtension: MediaDeviceExtension, RealtimeSampleHandling {
    static let protocolIdentifier = "media-device-protocol.com.ankur.safaricast.cast"

    private let controller = SafariCastMediaDeviceController.shared

    init() {
        controller.bind(extensionInstance: self)
    }

    var protocolType: UTType {
        UTType(Self.protocolIdentifier) ?? UTType(exportedAs: Self.protocolIdentifier)
    }

    var supportsSimultaneousSessions: Bool {
        false
    }

    func startDeviceDiscovery() {
        controller.startDeviceDiscovery()
    }

    func stopDeviceDiscovery() {
        controller.stopDeviceDiscovery()
    }

    func activateDevice(
        _ device: MediaOutputDevice,
        session: MediaOutputSession,
        for deviceFeatures: MediaOutputDevice.Capabilities
    ) {
        controller.activateDevice(device, session: session, for: deviceFeatures)
    }

    func connectUsingPairingCode(
        _ pairingCode: String?,
        to device: MediaOutputDevice,
        session: MediaOutputSession
    ) {
        controller.connectUsingPairingCode(pairingCode, to: device, session: session)
    }

    func deactivateDevice(_ device: MediaOutputDevice, session: MediaOutputSession) {
        controller.deactivateDevice(device, session: session)
    }

    func setVolume(_ volume: Float, for device: MediaOutputDevice) {
        controller.setVolume(volume, for: device)
    }

    func volume(for device: MediaOutputDevice) -> Float {
        controller.volume(for: device)
    }

    func changeVolume(by increments: Int, for device: MediaOutputDevice) {
        controller.changeVolume(by: increments, for: device)
    }

    func muteDevice(_ device: MediaOutputDevice) {
        controller.muteDevice(device)
    }

    func isDeviceMuted(_ device: MediaOutputDevice) -> Bool {
        controller.isDeviceMuted(device)
    }

    func startSession(_ session: MediaOutputSession, identifier: String?, url: URL) {
        controller.startSession(session, identifier: identifier, url: url)
    }

    func stopSession(_ session: MediaOutputSession) {
        controller.stopSession(session)
    }

    func sendData(_ data: Data, toApplication applicationIdentifier: String, session: MediaOutputSession) {
        controller.sendData(data, toApplication: applicationIdentifier, session: session)
    }

    func startRealtimeSampleDelivery(session: MediaOutputSession) {
        controller.startRealtimeSampleDelivery(session: session)
    }

    func stopRealtimeSampleDelivery(session: MediaOutputSession) {
        controller.stopRealtimeSampleDelivery(session: session)
    }
}

// MARK: - Stateful MainActor Controller

@MainActor
final class SafariCastMediaDeviceController {
    static let shared = SafariCastMediaDeviceController()

    private let logger = Logger(subsystem: "com.ankur.safaricast.mediadevice", category: "Extension")
    private var routingManager: MediaDeviceRoutingManager?

    private static let traceFileQueue = DispatchQueue(label: "com.ankur.safaricast.mediadevice.tracelog")
    private static let traceFileURL: URL? = {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("mediadevice_trace.log")
    }()

    nonisolated func trace(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        guard let url = Self.traceFileURL else { return }
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "\(ts) \(message)\n"
        Self.traceFileQueue.async {
            if let existing = try? Data(contentsOf: url), existing.count > 32_768 {
                let tail = existing.suffix(16_384)
                try? tail.write(to: url, options: .atomic)
            }
            if FileManager.default.fileExists(atPath: url.path),
               let fh = try? FileHandle(forWritingTo: url) {
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: Data(line.utf8))
                try? fh.close()
            } else {
                try? Data(line.utf8).write(to: url, options: .atomic)
            }
        }
    }

    // Discovery
    private var browser: NWBrowser?
    private let browserQueue = DispatchQueue(label: "com.ankur.safaricast.mediadevice.discovery")
    private var browserGeneration: UInt64 = 0
    private var discoveredByUUID: [UUID: (output: MediaOutputDevice, cast: CastDevice)] = [:]
    private var serviceNameToUUID: [String: UUID] = [:]
    private var reportedDeviceIDs: Set<UUID> = []
    private var resolvedHostPortByService: [String: (ip: String, port: UInt16)] = [:]
    private var resolvingServices: Set<String> = []

    // Active Cast Session
    private var activationGeneration: UInt64 = 0
    private var activeSession: MediaOutputSession?
    private var activeOutputDevice: MediaOutputDevice?
    private var activeCastDevice: CastDevice?
    private var activationTimeoutTask: Task<Void, Never>?
    private var hasNotifiedActivation = false
    private var pendingRealtimeLoad = false
    private var pendingSessionURL: URL?

    private var castClient = CastClient()
    private let streamSender = CastStreamingAudioSender()
    private var activeOfferSession: CastStreamingAudioSender.OfferSession?
    private var hasLaunchedStreamingApp = false
    private var offerSeqNum: Int = 1

    // Speaker Volume / Mute State
    private var currentVolume: Float = 0.5
    private var isMuted: Bool = false
    private var volumeHoldUntil: Date = .distantPast

    // CoreAudio Ring Buffer Drain Loop
    private let drainQueue = DispatchQueue(
        label: "com.ankur.safaricast.mediadevice.audio-drain",
        qos: .userInteractive
    )
    private var drainTimer: DispatchSourceTimer?
    private var isDriverRegistered = false

    private init() {
        setupCastClientCallbacks()
    }

    func bind(extensionInstance: SafariCastMediaDeviceExtension) {
        if routingManager == nil {
            routingManager = MediaDeviceRoutingManager.routingManager(for: extensionInstance)
            let proto = extensionInstance.protocolType
            let parentType = UTType("public.media-sharing-protocol")
            let conforms = parentType.map { proto.conforms(to: $0) } ?? false
            trace("bound routingManager protocolType=\(proto.identifier) conformsToMediaSharing=\(conforms)")
        }
    }

    // MARK: - Discovery

    func startDeviceDiscovery() {
        stopDeviceDiscoveryInternal(logStop: false)
        browserGeneration &+= 1
        let gen = browserGeneration
        trace("startDeviceDiscovery gen=\(gen) cached=\(discoveredByUUID.count)")

        // Immediately re-announce cached speakers so Control Center shows them with 0ms delay
        for (uuid, entry) in discoveredByUUID {
            reportedDeviceIDs.insert(uuid)
            routingManager?.foundDevice(entry.output)
        }

        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_googlecast._tcp", domain: "local.")
        let browser = NWBrowser(for: descriptor, using: params)
        self.browser = browser

        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.browserGeneration == gen else { return }
                switch state {
                case .ready:
                    self.trace("Cast speaker browser ready")
                case .failed(let error):
                    self.trace("Cast speaker browser failed: \(error.localizedDescription)")
                    self.routingManager?.discoveryFailed(MediaDeviceError(.discoveryFailed))
                default:
                    break
                }
            }
        }

        browser.browseResultsChangedHandler = { [weak self] results, changes in
            var parsedItems: [(
                serviceName: String,
                serviceType: String,
                serviceDomain: String,
                rawEndpoint: NWEndpoint,
                txtRecord: NWTXTRecord?,
                uuid: UUID,
                rawId: String,
                friendlyName: String,
                model: String
            )] = []

            var explicitlyRemovedServiceNames: [String] = []
            for change in changes {
                if case .removed(let oldResult) = change {
                    if case .service(let name, _, _, _) = oldResult.endpoint {
                        explicitlyRemovedServiceNames.append(name)
                    }
                }
            }

            for result in results {
                let txtRecord: NWTXTRecord?
                let txt: [String: String]
                if case .bonjour(let record) = result.metadata {
                    txtRecord = record
                    txt = record.dictionary
                } else {
                    txtRecord = nil
                    txt = [:]
                }

                let serviceName: String
                let serviceType: String
                let serviceDomain: String
                if case .service(let name, let type, let domain, _) = result.endpoint {
                    serviceName = name
                    serviceType = type
                    serviceDomain = domain
                } else {
                    continue
                }

                let hasTXT = !txt.isEmpty
                let rawId = txt["id"] ?? serviceName
                let friendlyName = txt["fn"] ?? serviceName
                let model = txt["md"] ?? "Google Cast"
                let supportsVideo: Bool
                if let caStr = txt["ca"], let ca = Int(caStr) {
                    supportsVideo = (ca & 0x01) != 0
                } else if hasTXT {
                    let lower = model.lowercased()
                    supportsVideo = !(lower.contains("mini") || lower.contains("audio") || lower.contains("speaker") || lower.contains("home"))
                } else {
                    let lower = serviceName.lowercased()
                    let looksLikeSpeaker = lower.contains("mini") || lower.contains("audio") || lower.contains("speaker") || lower.contains("home")
                    guard looksLikeSpeaker else { continue }
                    supportsVideo = false
                }

                // Expose audio-only Cast speakers & speaker groups in Control Center
                guard !supportsVideo else { continue }

                let uuid = Self.deterministicUUID(for: rawId)
                parsedItems.append((
                    serviceName: serviceName,
                    serviceType: serviceType,
                    serviceDomain: serviceDomain,
                    rawEndpoint: result.endpoint,
                    txtRecord: txtRecord,
                    uuid: uuid,
                    rawId: rawId,
                    friendlyName: friendlyName,
                    model: model
                ))
            }

            parsedItems.sort {
                $0.friendlyName.localizedCaseInsensitiveCompare($1.friendlyName) == .orderedAscending
            }

            Task { @MainActor in
                guard let self, self.browserGeneration == gen else { return }
                let liveServiceNames = Set(parsedItems.map(\.serviceName))

                for item in parsedItems {
                    if let resolved = self.resolvedHostPortByService[item.serviceName] {
                        self.publishDiscoveredSpeaker(item: item, resolvedIP: resolved.ip, resolvedPort: resolved.port)
                    } else if !self.resolvingServices.contains(item.serviceName) {
                        self.resolvingServices.insert(item.serviceName)
                        Self.resolveBonjourIPv4(
                            name: item.serviceName,
                            type: item.serviceType,
                            domain: item.serviceDomain
                        ) { [weak self] ip, port in
                            Task { @MainActor in
                                guard let self else { return }
                                self.resolvingServices.remove(item.serviceName)
                                if let ip, port > 0 {
                                    self.resolvedHostPortByService[item.serviceName] = (ip, port)
                                    self.trace("resolved \(item.friendlyName) -> \(ip):\(port)")
                                } else {
                                    self.trace("resolve fallback for \(item.friendlyName) (no IPv4, using service endpoint)")
                                }
                                guard self.browserGeneration == gen else { return }
                                self.publishDiscoveredSpeaker(item: item, resolvedIP: ip, resolvedPort: port)
                            }
                        }
                    }
                }

                for removedService in explicitlyRemovedServiceNames where !liveServiceNames.contains(removedService) {
                    self.resolvedHostPortByService.removeValue(forKey: removedService)
                    if let removedUUID = self.serviceNameToUUID.removeValue(forKey: removedService),
                       let removedEntry = self.discoveredByUUID.removeValue(forKey: removedUUID),
                       self.reportedDeviceIDs.remove(removedUUID) != nil {
                        self.routingManager?.lostDevice(removedEntry.output)
                        self.trace("lostDevice: \(removedEntry.output.displayName)")
                    }
                }
            }
        }

        browser.start(queue: browserQueue)
    }

    private func publishDiscoveredSpeaker(
        item: (
            serviceName: String,
            serviceType: String,
            serviceDomain: String,
            rawEndpoint: NWEndpoint,
            txtRecord: NWTXTRecord?,
            uuid: UUID,
            rawId: String,
            friendlyName: String,
            model: String
        ),
        resolvedIP: String?,
        resolvedPort: UInt16
    ) {
        let endpoints: [NWEndpoint] = [item.rawEndpoint]
        var preferredCastEndpoint: NWEndpoint = item.rawEndpoint

        if let ip = resolvedIP,
           let ipv4 = IPv4Address(ip),
           let nwPort = NWEndpoint.Port(rawValue: resolvedPort) {
            preferredCastEndpoint = NWEndpoint.hostPort(host: .ipv4(ipv4), port: nwPort)
        }

        guard let outputDevice = MediaOutputDevice(
            id: item.uuid,
            displayName: item.friendlyName,
            capabilities: [.realtimeAudioStreaming],
            canGroupWithCurrentlyActivatedDevices: true,
            deviceType: .hifiSpeaker,
            volumeControl: .absolute,
            canMute: true,
            requiredNetworkEndpoints: endpoints,
            txtRecords: item.txtRecord.map { [$0] } ?? [],
            supportsSimultaneousSessions: false
        ) else {
            trace("MediaOutputDevice init returned nil for \(item.friendlyName)")
            return
        }

        let castDevice = CastDevice(
            id: item.rawId,
            name: item.friendlyName,
            model: item.model,
            endpoint: preferredCastEndpoint,
            supportsVideo: false
        )

        let previous = discoveredByUUID[item.uuid]
        discoveredByUUID[item.uuid] = (outputDevice, castDevice)
        serviceNameToUUID[item.serviceName] = item.uuid

        if !reportedDeviceIDs.contains(item.uuid) {
            reportedDeviceIDs.insert(item.uuid)
            routingManager?.foundDevice(outputDevice)
            trace("foundDevice: \(outputDevice.displayName) uuid=\(item.uuid.uuidString) endpoints=\(endpoints.count)")
        } else if previous?.output != outputDevice {
            routingManager?.updateDevices([outputDevice])
            trace("updateDevices: \(outputDevice.displayName)")
        }
    }

    func stopDeviceDiscovery() {
        stopDeviceDiscoveryInternal(logStop: true)
    }

    private func stopDeviceDiscoveryInternal(logStop: Bool) {
        if logStop {
            trace("stopDeviceDiscovery")
        }
        browserGeneration &+= 1
        resolvingServices.removeAll()
        browser?.cancel()
        browser = nil
    }

    // MARK: - Device Activation / Deactivation

    func activateDevice(
        _ device: MediaOutputDevice,
        session: MediaOutputSession,
        for deviceFeatures: MediaOutputDevice.Capabilities
    ) {
        trace("activateDevice: \(device.displayName) id=\(device.id.uuidString) session=\(session.id) features=\(deviceFeatures)")

        teardownActivePlayback(disconnectCast: true)

        activationGeneration &+= 1
        let gen = activationGeneration

        let castDevice: CastDevice
        if let entry = discoveredByUUID[device.id] {
            castDevice = entry.cast
            trace("activateDevice: matched discovered castDevice id=\(castDevice.id) endpoint=\(castDevice.endpoint)")
        } else if let endpoint = device.networkEndpoints.first {
            castDevice = CastDevice(
                id: device.id.uuidString,
                name: device.displayName,
                model: "Google Cast",
                endpoint: endpoint,
                supportsVideo: false
            )
            trace("activateDevice: using fallback endpoint=\(endpoint)")
        } else {
            trace("activateDevice: FAIL no network endpoint")
            routingManager?.failedToActivateDevice(device, session: session, error: MediaDeviceError(.connectionFailed))
            return
        }

        activeSession = session
        activeOutputDevice = device
        activeCastDevice = castDevice
        activeOfferSession = nil
        hasLaunchedStreamingApp = false
        hasNotifiedActivation = false
        pendingRealtimeLoad = deviceFeatures.contains(.realtimeAudioStreaming) || deviceFeatures.isEmpty
        pendingSessionURL = nil

        // Use a fresh CastClient per activation so pre-queued main-queue callbacks from a
        // previous speaker's CastClient can never fire into the new activation generation.
        let client = CastClient()
        castClient = client
        bindCastClientCallbacks(on: client, for: gen)
        client.connect(to: castDevice, stopPreviousApp: false)

        activationTimeoutTask?.cancel()
        activationTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self,
                  !Task.isCancelled,
                  self.activationGeneration == gen,
                  self.activeSession?.id == session.id,
                  !self.hasNotifiedActivation else { return }
            self.trace("activateDevice: TIMEOUT waiting for CastClient connection")
            self.teardownActivePlayback(disconnectCast: true)
            self.routingManager?.failedToActivateDevice(device, session: session, error: MediaDeviceError(.connectionFailed))
        }
    }

    func connectUsingPairingCode(
        _ pairingCode: String?,
        to device: MediaOutputDevice,
        session: MediaOutputSession
    ) {
        trace("connectUsingPairingCode device=\(device.displayName) session=\(session.id)")
    }

    func deactivateDevice(_ device: MediaOutputDevice, session: MediaOutputSession) {
        trace("deactivateDevice: \(device.displayName) session=\(session.id)")
        guard activeSession?.id == session.id || activeOutputDevice?.id == device.id else { return }
        teardownActivePlayback(disconnectCast: true)
    }

    // MARK: - RealtimeSampleHandling (CoreAudio AudioServerPlugIn)

    func startRealtimeSampleDelivery(session: MediaOutputSession) {
        trace("startRealtimeSampleDelivery called session=\(session.id)")
        guard let device = activeOutputDevice, activeSession?.id == session.id else {
            trace("startRealtimeSampleDelivery: FAIL no matching active session")
            routingManager?.sessionFailed(session, error: MediaDeviceError(.sessionFailed))
            return
        }

        let uid = device.id.uuidString
        let name = device.displayName
        trace("Registering CoreAudio driver uid=\(uid) name=\(name)")

        let contextPtr = Unmanaged.passUnretained(self).toOpaque()
        let status: OSStatus = uid.withCString { uidCStr in
            name.withCString { nameCStr in
                CastAudioDriverRegister(
                    uidCStr,
                    nameCStr,
                    { isRunning, ctx in
                        guard let ctx else { return }
                        let ctrl = Unmanaged<SafariCastMediaDeviceController>.fromOpaque(ctx).takeUnretainedValue()
                        ctrl.trace("CoreAudio IO state changed: \(isRunning ? "running" : "stopped")")
                    },
                    { ctx in
                        guard let ctx else { return }
                        let ctrl = Unmanaged<SafariCastMediaDeviceController>.fromOpaque(ctx).takeUnretainedValue()
                        ctrl.trace("CoreAudio interruption handler fired")
                        Task { @MainActor in
                            ctrl.handleDriverInterruption()
                        }
                    },
                    { msgPtr, ctx in
                        guard let ctx else { return }
                        let ctrl = Unmanaged<SafariCastMediaDeviceController>.fromOpaque(ctx).takeUnretainedValue()
                        let msg = String(cString: msgPtr)
                        DispatchQueue.global(qos: .utility).async {
                            ctrl.trace("CoreAudio: \(msg)")
                        }
                    },
                    contextPtr
                )
            }
        }

        trace("CastAudioDriverRegister returned OSStatus=\(status)")
        guard status == noErr else {
            routingManager?.sessionFailed(session, error: MediaDeviceError(.sessionFailed))
            return
        }

        isDriverRegistered = true
        startAudioDrainLoop()

        // Ensure Cast Streaming Audio (`85CDB22F`) is launched and negotiating OFFER/ANSWER
        ensureCastStreamingLaunched()
    }

    func stopRealtimeSampleDelivery(session: MediaOutputSession) {
        trace("stopRealtimeSampleDelivery session=\(session.id)")
        stopAudioDrainLoop()
        unregisterAudioDriver()
        routingManager?.reportQualityMetricsPassed(true, forSession: session)
    }

    // MARK: - Volume & Mute Control (Hardware Buttons + Control Center Slider)

    func setVolume(_ volume: Float, for device: MediaOutputDevice) {
        trace("setVolume \(volume) for \(device.displayName)")
        let clamped = max(0.0, min(1.0, volume))
        currentVolume = clamped
        if clamped > 0.001 && isMuted {
            isMuted = false
            castClient.setMuted(false)
        }
        volumeHoldUntil = Date().addingTimeInterval(1.2)
        castClient.setVolume(Double(clamped))
    }

    func volume(for device: MediaOutputDevice) -> Float {
        currentVolume
    }

    func changeVolume(by increments: Int, for device: MediaOutputDevice) {
        trace("changeVolume(by: \(increments) for: \(device.displayName))")
        let step: Float = 1.0 / 16.0
        setVolume(currentVolume + Float(increments) * step, for: device)
    }

    func muteDevice(_ device: MediaOutputDevice) {
        trace("muteDevice(\(device.displayName))")
        isMuted.toggle()
        volumeHoldUntil = Date().addingTimeInterval(1.2)
        castClient.setMuted(isMuted)
    }

    func isDeviceMuted(_ device: MediaOutputDevice) -> Bool {
        isMuted
    }

    // MARK: - URL Playback Session Support

    func startSession(_ session: MediaOutputSession, identifier: String?, url: URL) {
        trace("startSession session=\(session.id) id=\(identifier ?? "nil") url=\(url.absoluteString)")
        pendingSessionURL = url
        castClient.loadMedia(
            contentURL: url.absoluteString,
            contentType: "audio/mpeg",
            title: url.lastPathComponent,
            subtitle: "SafariCast",
            artworkURL: nil,
            subtitles: [],
            subtitleStyle: nil,
            startTime: 0,
            streamType: "BUFFERED"
        )
    }

    func stopSession(_ session: MediaOutputSession) {
        trace("stopSession session=\(session.id)")
        if activeSession?.id == session.id {
            teardownActivePlayback(disconnectCast: true)
        }
    }

    func sendData(_ data: Data, toApplication applicationIdentifier: String, session: MediaOutputSession) {
        trace("sendData bytes=\(data.count) app=\(applicationIdentifier) session=\(session.id)")
    }

    // MARK: - Internal Cast Streaming (`85CDB22F`) + CoreAudio Wiring

    private func ensureCastStreamingLaunched() {
        guard !hasLaunchedStreamingApp else { return }
        hasLaunchedStreamingApp = true
        trace("Launching Cast Streaming Audio app (85CDB22F)")
        castClient.launchCastStreamingAudio()
    }

    private func setupCastClientCallbacks() {
        streamSender.onLog = { [weak self] msg in
            self?.trace(msg)
        }
        streamSender.onUDPStateChanged = { [weak self] ready, err in
            self?.trace("StreamSender UDP ready=\(ready) err=\(err ?? "nil")")
        }
        bindCastClientCallbacks(on: castClient, for: activationGeneration)
    }

    private func bindCastClientCallbacks(on client: CastClient, for gen: UInt64) {
        client.onLog = { [weak self] msg in
            self?.trace("CastClient: \(msg)")
        }
        client.onConnectionStateChange = { [weak self] connected, errorMessage in
            self?.trace("CastClient onConnectionStateChange connected=\(connected) err=\(errorMessage ?? "nil")")
            Task { @MainActor in
                guard let self,
                      self.activationGeneration == gen,
                      let device = self.activeOutputDevice,
                      let session = self.activeSession else { return }

                if connected {
                    self.activationTimeoutTask?.cancel()
                    self.activationTimeoutTask = nil

                    if self.pendingRealtimeLoad {
                        self.ensureCastStreamingLaunched()
                    }

                    if !self.hasNotifiedActivation {
                        self.hasNotifiedActivation = true
                        self.routingManager?.activatedDevice(device, session: session)
                        self.trace("Called routingManager.activatedDevice for \(device.displayName)")
                    }
                } else if let errorMessage, !errorMessage.isEmpty {
                    self.trace("CastClient fatal connection error: \(errorMessage)")
                    if !self.hasNotifiedActivation {
                        self.activationTimeoutTask?.cancel()
                        self.activationTimeoutTask = nil
                        self.teardownActivePlayback(disconnectCast: true)
                        self.routingManager?.failedToActivateDevice(device, session: session, error: MediaDeviceError(.connectionFailed))
                    } else {
                        self.teardownActivePlayback(disconnectCast: false)
                        self.routingManager?.sessionFailed(session, error: MediaDeviceError(.connectionFailed))
                    }
                }
            }
        }

        client.onAppTransportReady = { [weak self] appId, transportId in
            Task { @MainActor in
                guard let self,
                      self.activationGeneration == gen,
                      appId == CastClient.castStreamingAudioAppId,
                      self.activeOutputDevice != nil else { return }
                let offerSession = CastStreamingAudioSender.makeOfferSession()
                self.activeOfferSession = offerSession
                let seq = self.offerSeqNum
                self.offerSeqNum += 1
                self.trace("85CDB22F transport ready (\(transportId)); sending OFFER seq=\(seq) ssrc=\(offerSession.senderSSRC)")
                self.castClient.sendWebRTCJSON(offerSession.makeOfferPayload(seqNum: seq))
            }
        }

        client.onWebRTCMessage = { [weak self] json in
            Task { @MainActor in
                guard let self,
                      self.activationGeneration == gen,
                      let offerSession = self.activeOfferSession else { return }
                let type = (json["type"] as? String) ?? ""
                let result = (json["result"] as? String) ?? ""
                self.trace("WebRTC recv type=\(type) result=\(result)")
                guard type == "ANSWER",
                      result == "ok",
                      let answer = json["answer"] as? [String: Any],
                      let udpPortInt = (answer["udpPort"] as? NSNumber)?.intValue,
                      udpPortInt > 0 && udpPortInt <= 65535 else {
                    self.trace("WebRTC non-OK answer: \(json)")
                    return
                }
                guard let speakerIP = self.castClient.remoteIPv4Address else {
                    self.trace("WebRTC ANSWER received (udpPort=\(udpPortInt)) but missing remoteIPv4Address!")
                    return
                }
                self.trace("WebRTC ANSWER OK! Starting outbound UDP Opus streaming -> \(speakerIP):\(udpPortInt)")
                self.streamSender.start(
                    speakerIP: speakerIP,
                    udpPort: UInt16(udpPortInt),
                    session: offerSession
                )
            }
        }

        client.onMediaStatus = { [weak self] status in
            Task { @MainActor in
                guard let self,
                      self.activationGeneration == gen,
                      let device = self.activeOutputDevice else { return }
                guard Date() >= self.volumeHoldUntil else { return }

                let newVol = Float(max(0.0, min(1.0, status.volumeLevel)))
                let volChanged = abs(newVol - self.currentVolume) > 0.015
                let muteChanged = status.isMuted != self.isMuted
                if volChanged || muteChanged {
                    self.currentVolume = newVol
                    self.isMuted = status.isMuted
                    self.routingManager?.volumeChanged(for: device)
                }
            }
        }

        client.onLoadError = { [weak self] reason in
            Task { @MainActor in
                guard let self,
                      self.activationGeneration == gen else { return }
                self.trace("CastClient onLoadError: \(reason)")
                if let session = self.activeSession {
                    self.teardownActivePlayback(disconnectCast: true)
                    self.routingManager?.sessionFailed(session, error: MediaDeviceError(.sessionFailed))
                }
            }
        }
    }

    private func startAudioDrainLoop() {
        stopAudioDrainLoop()
        let sender = streamSender
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: drainQueue)
        timer.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(10), leeway: .milliseconds(2))

        let maxFloats = 8192
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: maxFloats)

        timer.setEventHandler {
            while true {
                let count = Int(CastAudioDriverReadFloatSamples(scratch, UInt32(maxFloats)))
                if count < 2 { break }
                let buffer = UnsafeBufferPointer(start: scratch, count: count)
                sender.feedInterleavedFloat32(buffer)
                if count < maxFloats { break }
            }
        }

        timer.setCancelHandler {
            scratch.deallocate()
        }

        drainTimer = timer
        timer.resume()
    }

    private func stopAudioDrainLoop() {
        drainTimer?.cancel()
        drainTimer = nil
    }

    private func unregisterAudioDriver() {
        if isDriverRegistered {
            _ = CastAudioDriverUnregister()
            isDriverRegistered = false
        }
    }

    private func handleDriverInterruption() {
        trace("CoreAudio MediaDeviceExtension driver connection interrupted")
        stopAudioDrainLoop()
        isDriverRegistered = false
        if let session = activeSession {
            routingManager?.sessionFailed(session, error: MediaDeviceError(.sessionFailed))
        }
        teardownActivePlayback(disconnectCast: true)
    }

    private func teardownActivePlayback(disconnectCast: Bool) {
        let hadActive = (activeOutputDevice != nil || activeSession != nil)
        activationGeneration &+= 1
        activationTimeoutTask?.cancel()
        activationTimeoutTask = nil
        stopAudioDrainLoop()
        unregisterAudioDriver()

        streamSender.stop()
        let oldClient = castClient
        oldClient.onConnectionStateChange = nil
        oldClient.onAppTransportReady = nil
        oldClient.onWebRTCMessage = nil
        oldClient.onMediaStatus = nil
        oldClient.onLoadError = nil
        if disconnectCast {
            oldClient.disconnect(stopActiveApp: hadActive)
        }

        activeSession = nil
        activeOutputDevice = nil
        activeCastDevice = nil
        activeOfferSession = nil
        hasLaunchedStreamingApp = false
        hasNotifiedActivation = false
        pendingRealtimeLoad = false
        pendingSessionURL = nil
    }

    // MARK: - Helpers

    nonisolated private static func deterministicUUID(for castDeviceId: String) -> UUID {
        let digest = SHA256.hash(data: Data("safaricast.mediadevice.cast:\(castDeviceId)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// Resolves a Bonjour `_googlecast._tcp` service to its concrete LAN IPv4 address + port
    /// using POSIX `dnssd` without opening any TCP connections prior to `activateDevice`.
    nonisolated private static func resolveBonjourIPv4(
        name: String,
        type: String,
        domain: String,
        timeout: TimeInterval = 2.0,
        completion: @escaping (String?, UInt16) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            final class State {
                var hostTarget: String?
                var port: UInt16 = 0
                var ipv4: String?
                var done = false
            }
            let state = State()
            let statePtr = Unmanaged.passUnretained(state).toOpaque()

            var resolveRef: DNSServiceRef?
            let err1 = DNSServiceResolve(
                &resolveRef,
                0,
                0,
                name,
                type,
                domain,
                { _, _, _, errorCode, _, hosttarget, port, _, _, context in
                    guard let context else { return }
                    let st = Unmanaged<State>.fromOpaque(context).takeUnretainedValue()
                    if errorCode == kDNSServiceErr_NoError, let hosttarget {
                        st.hostTarget = String(cString: hosttarget)
                        st.port = UInt16(bigEndian: port)
                    }
                    st.done = true
                },
                statePtr
            )
            guard err1 == kDNSServiceErr_NoError, let ref1 = resolveRef else {
                completion(nil, 0)
                return
            }
            let fd1 = DNSServiceRefSockFD(ref1)
            let deadline1 = CFAbsoluteTimeGetCurrent() + timeout
            while !state.done && CFAbsoluteTimeGetCurrent() < deadline1 {
                var pfd = pollfd(fd: fd1, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, 100) > 0 {
                    if DNSServiceProcessResult(ref1) != kDNSServiceErr_NoError { break }
                }
            }
            DNSServiceRefDeallocate(ref1)

            guard let target = state.hostTarget, state.port > 0 else {
                completion(nil, 0)
                return
            }

            state.done = false
            var addrRef: DNSServiceRef?
            let err2 = DNSServiceGetAddrInfo(
                &addrRef,
                0,
                0,
                DNSServiceProtocol(kDNSServiceProtocol_IPv4),
                target,
                { _, _, _, errorCode, _, address, _, context in
                    guard let context else { return }
                    let st = Unmanaged<State>.fromOpaque(context).takeUnretainedValue()
                    if errorCode == kDNSServiceErr_NoError, let address, address.pointee.sa_family == sa_family_t(AF_INET) {
                        var sin = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                            st.ipv4 = String(cString: buf)
                            st.done = true
                        }
                    } else if errorCode != kDNSServiceErr_NoError {
                        st.done = true
                    }
                },
                statePtr
            )
            guard err2 == kDNSServiceErr_NoError, let ref2 = addrRef else {
                completion(nil, state.port)
                return
            }
            let fd2 = DNSServiceRefSockFD(ref2)
            let deadline2 = CFAbsoluteTimeGetCurrent() + timeout
            while !state.done && CFAbsoluteTimeGetCurrent() < deadline2 {
                var pfd = pollfd(fd: fd2, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, 100) > 0 {
                    if DNSServiceProcessResult(ref2) != kDNSServiceErr_NoError { break }
                }
            }
            DNSServiceRefDeallocate(ref2)
            completion(state.ipv4, state.port)
        }
    }
}
#else
import Foundation

@main
struct SafariCastMediaDeviceSimulatorStub {
    static func main() {}
}
#endif
