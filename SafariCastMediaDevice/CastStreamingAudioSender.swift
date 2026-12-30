import AudioToolbox
import CommonCrypto
import Darwin
import Foundation
import Network

/// Outbound-only Google Cast Streaming (`85CDB22F` / OpenScreen) audio sender.
/// Encodes 48 kHz stereo `Float32` PCM from CoreAudio into 20 ms RFC 6716 Opus frames,
/// encrypts each frame with AES-128-CTR per OpenScreen `frame_crypto.cc`, packetizes into
/// Cast RTP headers, transmits over an outbound connected UDP `NWConnection`, sends periodic
/// RTCP Sender Reports, and handles Cast Feedback (`CAST`) NACK retransmissions.
final class CastStreamingAudioSender {
    static let sampleRate: Int = 48_000
    static let channelCount: Int = 2
    static let samplesPerFrame: Int = 960 // 20 ms at 48 kHz
    static let floatsPerFrame: Int = samplesPerFrame * channelCount // 1920 floats
    static let defaultBitRate: Int = 192_000
    static let defaultTargetDelayMs: Int = 400
    static let rtpPayloadType: UInt8 = 127 // Legacy Cast audio payload type (OpenScreen Android/Cast hack)

    private static let maxRTPPayloadSize: Int = 1380 // Safe under 1500 Ethernet MTU with IP/UDP/Cast headers
    private static let maxQueuedFloats: Int = floatsPerFrame * 4 // 80 ms cap to prevent latency buildup
    private static let trimTargetFloats: Int = floatsPerFrame * 2 // 40 ms target on overflow
    private static let fadeFrames: Int = 144 // 3 ms smooth fade-in / fade-out
    private static let nackCacheSize: Int = 128 // ~2.56 seconds of recent frames

    struct OfferSession {
        let senderSSRC: UInt32
        let aesKey: [UInt8]
        let aesIvMask: [UInt8]
        let targetDelayMs: Int
        let bitRate: Int

        var aesKeyHex: String {
            aesKey.map { String(format: "%02X", $0) }.joined()
        }

        var aesIvMaskHex: String {
            aesIvMask.map { String(format: "%02X", $0) }.joined()
        }

        func makeOfferPayload(seqNum: Int) -> [String: Any] {
            [
                "type": "OFFER",
                "seqNum": seqNum,
                "offer": [
                    "castMode": "mirroring",
                    "receiverGetStatus": true,
                    "supportedStreams": [
                        [
                            "index": 0,
                            "type": "audio_source",
                            "codecName": "opus",
                            "rtpProfile": "cast",
                            "rtpPayloadType": Int(CastStreamingAudioSender.rtpPayloadType),
                            "ssrc": Int(senderSSRC),
                            "bitRate": bitRate,
                            "sampleRate": CastStreamingAudioSender.sampleRate,
                            "channels": CastStreamingAudioSender.channelCount,
                            "timeBase": "1/\(CastStreamingAudioSender.sampleRate)",
                            "targetDelay": targetDelayMs,
                            "aesKey": aesKeyHex,
                            "aesIvMask": aesIvMaskHex
                        ]
                    ]
                ]
            ]
        }
    }

    static func makeOfferSession(
        bitRate: Int = defaultBitRate,
        targetDelayMs: Int = defaultTargetDelayMs
    ) -> OfferSession {
        let ssrc = UInt32.random(in: 100_000...999_999_999)
        let key = (0..<16).map { _ in UInt8.random(in: 0...255) }
        let iv = (0..<16).map { _ in UInt8.random(in: 0...255) }
        return OfferSession(
            senderSSRC: ssrc,
            aesKey: key,
            aesIvMask: iv,
            targetDelayMs: targetDelayMs,
            bitRate: bitRate
        )
    }

    // Callbacks (delivered asynchronously)
    var onLog: ((String) -> Void)?
    var onUDPStateChanged: ((Bool, String?) -> Void)?

    private let queue = DispatchQueue(
        label: "com.ankur.safaricast.caststreaming.sender",
        qos: .userInteractive
    )
    private var generation: UInt64 = 0
    private var udpConnection: NWConnection?
    private var paceTimer: DispatchSourceTimer?

    private var opusEncoder: OpusEncoder48k?
    private var activeSession: OfferSession?
    private var isUDPReady = false

    // Audio FIFO & smooth transition state
    private var floatFIFO: [Float] = []
    private var fifoReadOffset: Int = 0
    private var wasSilent: Bool = true
    private var lastL: Float = 0
    private var lastR: Float = 0
    private let zeroFrame = [Float](repeating: 0, count: floatsPerFrame)

    // RTP / RTCP counters
    private var rtpSeq: UInt16 = UInt16.random(in: 1...60_000)
    private var frameId: UInt32 = 0
    private var rtpTimestamp: UInt32 = 0
    private var sentPacketCount: UInt32 = 0
    private var sentOctetCount: UInt32 = 0
    private var nonSilentFrameCount: UInt64 = 0
    private var rtcpFeedbackCount: UInt64 = 0
    private var retransmitCount: UInt64 = 0
    private var lastAckedFrameId: UInt8 = 0
    private var lastPlayoutDelayMs: UInt16 = 0
    private var lastStatsLogAt: CFAbsoluteTime = 0
    private var loggedFirstRTP = false
    private var loggedFirstACK = false

    // 128-frame NACK retransmission ring cache (indexed by frameId & 0xFF)
    private var packetCache: [UInt8: [Data]] = [:]
    private var packetCacheOrder: [UInt8] = []

    deinit {
        paceTimer?.cancel()
        paceTimer = nil
        udpConnection?.stateUpdateHandler = nil
        udpConnection?.cancel()
        udpConnection = nil
    }

    /// Appends interleaved 48 kHz stereo `Float32` samples from CoreAudio.
    func feedInterleavedFloat32(_ samples: UnsafeBufferPointer<Float>) {
        guard samples.count >= 2 else { return }
        let alignedCount = samples.count & ~1
        let copy = Array(UnsafeBufferPointer(start: samples.baseAddress, count: alignedCount))
        queue.async { [weak self] in
            guard let self, self.udpConnection != nil else { return }
            self.floatFIFO.append(contentsOf: copy)
            let available = self.floatFIFO.count - self.fifoReadOffset
            if available > Self.maxQueuedFloats {
                // Keep latency bounded during transient CPU/scheduling spikes
                let drop = available - Self.trimTargetFloats
                self.fifoReadOffset += (drop & ~1)
                self.compactFIFOIfNeeded()
            }
        }
    }

    /// Starts outbound UDP Cast Streaming RTP/RTCP to `speakerIP:udpPort`.
    func start(speakerIP: String, udpPort: UInt16, session: OfferSession) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopLocked()

            self.generation &+= 1
            let gen = self.generation
            self.activeSession = session

            guard let nwPort = NWEndpoint.Port(rawValue: udpPort) else {
                self.emitLog("Invalid UDP port \(udpPort)")
                self.onUDPStateChanged?(false, "Invalid UDP port")
                return
            }

            let encoder = OpusEncoder48k(bitRate: UInt32(session.bitRate))
            guard encoder.isReady else {
                self.emitLog("Opus AudioConverter initialization failed (status=\(encoder.lastStatus))")
                self.onUDPStateChanged?(false, "Opus encoder failed (\(encoder.lastStatus))")
                return
            }
            self.opusEncoder = encoder

            self.floatFIFO.removeAll(keepingCapacity: true)
            self.fifoReadOffset = 0
            self.wasSilent = true
            self.lastL = 0
            self.lastR = 0
            self.rtpSeq = UInt16.random(in: 1...60_000)
            self.frameId = 0
            self.rtpTimestamp = 0
            self.sentPacketCount = 0
            self.sentOctetCount = 0
            self.nonSilentFrameCount = 0
            self.rtcpFeedbackCount = 0
            self.retransmitCount = 0
            self.lastAckedFrameId = 0
            self.lastPlayoutDelayMs = 0
            self.lastStatsLogAt = CFAbsoluteTimeGetCurrent()
            self.loggedFirstRTP = false
            self.loggedFirstACK = false
            self.packetCache.removeAll(keepingCapacity: true)
            self.packetCacheOrder.removeAll(keepingCapacity: true)
            self.isUDPReady = false

            let host: NWEndpoint.Host
            if let ipv4 = IPv4Address(speakerIP) {
                host = .ipv4(ipv4)
            } else {
                host = NWEndpoint.Host(speakerIP)
            }

            let udpOptions = NWProtocolUDP.Options()
            let params = NWParameters(dtls: nil, udp: udpOptions)
            params.serviceClass = .bestEffort

            let conn = NWConnection(to: .hostPort(host: host, port: nwPort), using: params)
            self.udpConnection = conn
            self.emitLog("Opening outbound UDP Cast Streaming to \(speakerIP):\(udpPort) (ssrc=\(session.senderSSRC))")

            conn.stateUpdateHandler = { [weak self] state in
                guard let self, self.generation == gen else { return }
                switch state {
                case .preparing:
                    self.emitLog("UDP Cast Streaming preparing")
                case .ready:
                    self.isUDPReady = true
                    self.emitLog("UDP Cast Streaming READY -> \(speakerIP):\(udpPort)")
                    self.onUDPStateChanged?(true, nil)
                    self.receiveRTCPLoop(conn: conn, gen: gen)
                    self.sendRTCPSenderReportLocked(conn: conn, session: session)
                    self.startPaceTimerLocked(conn: conn, session: session, gen: gen)
                case .waiting(let err):
                    self.emitLog("UDP Cast Streaming waiting: \(err.localizedDescription)")
                case .failed(let err):
                    self.emitLog("UDP Cast Streaming FAILED: \(err.localizedDescription)")
                    self.isUDPReady = false
                    self.paceTimer?.cancel()
                    self.paceTimer = nil
                    self.onUDPStateChanged?(false, err.localizedDescription)
                case .cancelled:
                    self.isUDPReady = false
                default:
                    break
                }
            }

            conn.start(queue: self.queue)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    // MARK: - Internal Pipeline

    private func stopLocked() {
        generation &+= 1
        paceTimer?.cancel()
        paceTimer = nil
        udpConnection?.stateUpdateHandler = nil
        udpConnection?.cancel()
        udpConnection = nil
        opusEncoder = nil
        activeSession = nil
        isUDPReady = false
        floatFIFO.removeAll(keepingCapacity: false)
        fifoReadOffset = 0
        packetCache.removeAll(keepingCapacity: false)
        packetCacheOrder.removeAll(keepingCapacity: false)
    }

    private func startPaceTimerLocked(conn: NWConnection, session: OfferSession, gen: UInt64) {
        paceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == gen, self.isUDPReady else { return }
            self.sendNextAudioFrameLocked(conn: conn, session: session)
        }
        paceTimer = timer
        timer.resume()
    }

    private func sendNextAudioFrameLocked(conn: NWConnection, session: OfferSession) {
        guard let encoder = opusEncoder else { return }

        let available = floatFIFO.count - fifoReadOffset
        var framePCM: [Float]
        var hasLiveAudio = false

        if available >= Self.floatsPerFrame {
            framePCM = Array(floatFIFO[fifoReadOffset..<(fifoReadOffset + Self.floatsPerFrame)])
            fifoReadOffset += Self.floatsPerFrame
            compactFIFOIfNeeded()
            hasLiveAudio = true
        } else if available > 0 {
            framePCM = [Float](repeating: 0, count: Self.floatsPerFrame)
            let count = available & ~1
            for i in 0..<count {
                framePCM[i] = floatFIFO[fifoReadOffset + i]
            }
            fifoReadOffset = floatFIFO.count
            compactFIFOIfNeeded()
            hasLiveAudio = true
        } else {
            if !wasSilent {
                // Smooth 3 ms fade-out from last sample to zero so pause never clicks
                framePCM = zeroFrame
                let ramp = min(Self.fadeFrames, Self.samplesPerFrame)
                for f in 0..<ramp {
                    let gain = Float(ramp - f) / Float(ramp)
                    framePCM[f * 2] = lastL * gain
                    framePCM[f * 2 + 1] = lastR * gain
                }
                lastL = 0
                lastR = 0
                wasSilent = true
            } else {
                framePCM = zeroFrame
            }
        }

        if hasLiveAudio {
            let peak = Self.applySoftLimiter(&framePCM)
            if peak > 1e-5 {
                nonSilentFrameCount &+= 1
            }
            if wasSilent {
                Self.applyFadeIn(&framePCM, frames: Self.fadeFrames)
                wasSilent = false
            }
            lastL = framePCM[Self.floatsPerFrame - 2]
            lastR = framePCM[Self.floatsPerFrame - 1]
        }

        guard let opusPayload = encoder.encode(interleavedFloats: framePCM) else { return }
        guard let encrypted = Self.encryptAES128CTR(
            plaintext: opusPayload,
            key: session.aesKey,
            ivMask: session.aesIvMask,
            frameId: frameId
        ) else { return }

        let packets = buildCastRTPPacketsLocked(
            encryptedPayload: encrypted,
            ssrc: session.senderSSRC,
            frameId: frameId,
            rtpTimestamp: rtpTimestamp
        )

        let truncatedId = UInt8(frameId & 0xFF)
        cacheFramePacketsLocked(truncatedFrameId: truncatedId, packets: packets)

        for pkt in packets {
            conn.send(content: pkt, completion: .idempotent)
            sentPacketCount &+= 1
        }
        sentOctetCount &+= UInt32(encrypted.count)

        if !loggedFirstRTP {
            loggedFirstRTP = true
            let toc = opusPayload.first ?? 0
            emitLog("Sent first Opus RTP frame: opus=\(opusPayload.count)B toc=0x\(String(format: "%02x", toc)) packets=\(packets.count)")
        }

        // Send RTCP Sender Report every 12 frames (240 ms) to keep playout clock locked
        if frameId % 12 == 0 {
            sendRTCPSenderReportLocked(conn: conn, session: session)
        }

        frameId &+= 1
        rtpTimestamp &+= UInt32(Self.samplesPerFrame)

        let now = CFAbsoluteTimeGetCurrent()
        if now - lastStatsLogAt >= 5.0 {
            lastStatsLogAt = now
            emitLog(
                "CastStreaming health: sentPkts=\(sentPacketCount) audioFrames=\(nonSilentFrameCount) " +
                "rtcpAcks=\(rtcpFeedbackCount) ckpt=\(lastAckedFrameId) delay=\(lastPlayoutDelayMs)ms nacks=\(retransmitCount)"
            )
        }
    }

    private func buildCastRTPPacketsLocked(
        encryptedPayload: Data,
        ssrc: UInt32,
        frameId: UInt32,
        rtpTimestamp: UInt32
    ) -> [Data] {
        let totalBytes = encryptedPayload.count
        let maxChunk = Self.maxRTPPayloadSize
        let numPackets = max(1, (totalBytes + maxChunk - 1) / maxChunk)
        let maxPacketId = UInt16(numPackets - 1)
        let truncFrameId = UInt8(frameId & 0xFF)

        var result: [Data] = []
        result.reserveCapacity(numPackets)

        for pid in 0..<numPackets {
            let start = pid * maxChunk
            let end = min(totalBytes, start + maxChunk)
            let chunk = encryptedPayload[start..<end]
            let isLast = (pid == numPackets - 1)

            var pkt = Data(capacity: 19 + chunk.count)
            // Standard 12-byte RTP header
            pkt.append(0x80) // V=2, P=0, X=0, CC=0
            pkt.append((isLast ? 0x80 : 0x00) | (Self.rtpPayloadType & 0x7F))
            let seq = rtpSeq
            rtpSeq &+= 1
            pkt.append(UInt8((seq >> 8) & 0xFF))
            pkt.append(UInt8(seq & 0xFF))
            Self.appendBE32(rtpTimestamp, to: &pkt)
            Self.appendBE32(ssrc, to: &pkt)

            // 7-byte Cast header (OpenScreen rtp_packetizer.cc)
            pkt.append(0xC0) // KeyFrame (0x80) | HasReferenceFrameId (0x40) | 0 extensions
            pkt.append(truncFrameId)
            let pid16 = UInt16(pid)
            pkt.append(UInt8((pid16 >> 8) & 0xFF))
            pkt.append(UInt8(pid16 & 0xFF))
            pkt.append(UInt8((maxPacketId >> 8) & 0xFF))
            pkt.append(UInt8(maxPacketId & 0xFF))
            pkt.append(truncFrameId) // referencedFrameId == frameId for audio keyframes

            pkt.append(chunk)
            result.append(pkt)
        }
        return result
    }

    private func sendRTCPSenderReportLocked(conn: NWConnection, session: OfferSession) {
        let unix = Date().timeIntervalSince1970
        let ntpSec = UInt32(max(0.0, unix + 2_208_988_800.0))
        let ntpFrac = UInt32((unix - floor(unix)) * 4_294_967_296.0)

        var pkt = Data(capacity: 28)
        pkt.append(0x80) // V=2, P=0, RC=0
        pkt.append(200)  // RTCP Sender Report
        pkt.append(0x00)
        pkt.append(0x06) // length = 6 words (24 payload bytes)
        Self.appendBE32(session.senderSSRC, to: &pkt)
        Self.appendBE32(ntpSec, to: &pkt)
        Self.appendBE32(ntpFrac, to: &pkt)
        Self.appendBE32(rtpTimestamp, to: &pkt)
        Self.appendBE32(sentPacketCount, to: &pkt)
        Self.appendBE32(sentOctetCount, to: &pkt)

        conn.send(content: pkt, completion: .idempotent)
    }

    private func receiveRTCPLoop(conn: NWConnection, gen: UInt64) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.generation == gen else { return }
            if let data, data.count >= 8 {
                self.parseCompoundRTCP(data, conn: conn)
            }
            if error == nil {
                self.receiveRTCPLoop(conn: conn, gen: gen)
            }
        }
    }

    private func parseCompoundRTCP(_ data: Data, conn: NWConnection) {
        let bytes = [UInt8](data)
        var offset = 0
        while offset + 4 <= bytes.count {
            let vpx = bytes[offset]
            guard (vpx & 0xC0) == 0x80 else { break }
            let subtype = vpx & 0x1F
            let pt = bytes[offset + 1]
            let lengthWords = (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
            let packetLen = (lengthWords + 1) * 4
            guard offset + packetLen <= bytes.count else { break }

            // PT=206 (PSFB), subtype=15 (Cast Feedback)
            if pt == 206 && subtype == 15 && packetLen >= 20 {
                // Header (4) + receiverSSRC (4) + senderSSRC (4) + 'C''A''S''T' (4) + ckpt (1) + lossCount (1) + delayMs (2)
                if bytes[offset + 12] == 0x43 && // C
                   bytes[offset + 13] == 0x41 && // A
                   bytes[offset + 14] == 0x53 && // S
                   bytes[offset + 15] == 0x54 {  // T
                    let ckpt = bytes[offset + 16]
                    let lossCount = Int(bytes[offset + 17])
                    let delayMs = (UInt16(bytes[offset + 18]) << 8) | UInt16(bytes[offset + 19])
                    rtcpFeedbackCount &+= 1
                    lastAckedFrameId = ckpt
                    lastPlayoutDelayMs = delayMs

                    if !loggedFirstACK {
                        loggedFirstACK = true
                        emitLog("Received first Cast RTCP ACK! ckptFrameId=\(ckpt) lossFields=\(lossCount) playoutDelay=\(delayMs)ms")
                    }

                    // Handle NACK retransmission requests
                    var lossOffset = offset + 20
                    for _ in 0..<lossCount {
                        guard lossOffset + 4 <= offset + packetLen else { break }
                        let targetFrame = bytes[lossOffset]
                        let lostPid = (UInt16(bytes[lossOffset + 1]) << 8) | UInt16(bytes[lossOffset + 2])
                        let bitVector = bytes[lossOffset + 3]
                        retransmitFrameLocked(
                            truncatedFrameId: targetFrame,
                            lostPacketId: lostPid,
                            bitVector: bitVector,
                            conn: conn
                        )
                        lossOffset += 4
                    }
                }
            }

            offset += packetLen
        }
    }

    private func cacheFramePacketsLocked(truncatedFrameId: UInt8, packets: [Data]) {
        if packetCache[truncatedFrameId] == nil {
            packetCacheOrder.append(truncatedFrameId)
        }
        packetCache[truncatedFrameId] = packets
        while packetCacheOrder.count > Self.nackCacheSize {
            let oldest = packetCacheOrder.removeFirst()
            packetCache.removeValue(forKey: oldest)
        }
    }

    private func retransmitFrameLocked(
        truncatedFrameId: UInt8,
        lostPacketId: UInt16,
        bitVector: UInt8,
        conn: NWConnection
    ) {
        guard let cached = packetCache[truncatedFrameId], !cached.isEmpty else { return }
        if lostPacketId == 0xFFFF {
            for pkt in cached {
                conn.send(content: pkt, completion: .idempotent)
                retransmitCount &+= 1
            }
            return
        }
        let firstIdx = Int(lostPacketId)
        if firstIdx < cached.count {
            conn.send(content: cached[firstIdx], completion: .idempotent)
            retransmitCount &+= 1
        }
        if bitVector != 0 {
            for bit in 0..<8 {
                if (bitVector & (1 << bit)) != 0 {
                    let idx = firstIdx + 1 + bit
                    if idx < cached.count {
                        conn.send(content: cached[idx], completion: .idempotent)
                        retransmitCount &+= 1
                    }
                }
            }
        }
    }

    private func compactFIFOIfNeeded() {
        if fifoReadOffset >= floatFIFO.count {
            floatFIFO.removeAll(keepingCapacity: true)
            fifoReadOffset = 0
        } else if fifoReadOffset >= Self.floatsPerFrame * 4 {
            floatFIFO.removeFirst(fifoReadOffset)
            fifoReadOffset = 0
        }
    }

    // MARK: - DSP & Crypto Helpers

    /// Applies -1.5 dB headroom + smooth tanh soft-limiter to prevent intersample clipping in Opus.
    @discardableResult
    private static func applySoftLimiter(_ samples: inout [Float]) -> Float {
        let gain: Float = 0.841395 // -1.5 dB
        let knee: Float = 0.85
        let headroom: Float = 0.145
        var peak: Float = 0
        for i in 0..<samples.count {
            var x = samples[i] * gain
            if !x.isFinite { x = 0 }
            let a = abs(x)
            if a > peak { peak = a }
            if a > knee {
                let over = (a - knee) / headroom
                let limited = knee + headroom * tanhf(over)
                x = x >= 0 ? limited : -limited
            }
            samples[i] = x
        }
        return peak
    }

    private static func applyFadeIn(_ samples: inout [Float], frames: Int) {
        let totalFrames = samples.count / 2
        let ramp = min(frames, totalFrames)
        guard ramp > 1 else { return }
        for f in 0..<ramp {
            let g = Float(f) / Float(ramp)
            samples[f * 2] *= g
            samples[f * 2 + 1] *= g
        }
    }

    private static func encryptAES128CTR(
        plaintext: Data,
        key: [UInt8],
        ivMask: [UInt8],
        frameId: UInt32
    ) -> Data? {
        guard key.count == 16, ivMask.count == 16 else { return nil }
        var nonce = [UInt8](repeating: 0, count: 16)
        nonce[8]  = UInt8((frameId >> 24) & 0xFF)
        nonce[9]  = UInt8((frameId >> 16) & 0xFF)
        nonce[10] = UInt8((frameId >> 8) & 0xFF)
        nonce[11] = UInt8(frameId & 0xFF)
        for i in 0..<16 {
            nonce[i] ^= ivMask[i]
        }

        var cryptor: CCCryptorRef?
        let st1 = CCCryptorCreateWithMode(
            CCOperation(kCCEncrypt),
            CCMode(kCCModeCTR),
            CCAlgorithm(kCCAlgorithmAES),
            CCPadding(ccNoPadding),
            nonce,
            key,
            key.count,
            nil,
            0,
            0,
            CCModeOptions(kCCModeOptionCTR_BE),
            &cryptor
        )
        guard st1 == kCCSuccess, let c = cryptor else { return nil }
        defer { CCCryptorRelease(c) }

        var out = Data(count: plaintext.count)
        var outMoved: Int = 0
        let st2 = plaintext.withUnsafeBytes { inPtr in
            out.withUnsafeMutableBytes { outPtr in
                CCCryptorUpdate(
                    c,
                    inPtr.baseAddress,
                    plaintext.count,
                    outPtr.baseAddress,
                    outPtr.count,
                    &outMoved
                )
            }
        }
        guard st2 == kCCSuccess else { return nil }
        return out.prefix(outMoved)
    }

    private static func appendBE32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private func emitLog(_ message: String) {
        let cb = onLog
        DispatchQueue.main.async {
            cb?("[CastStream] \(message)")
        }
    }
}

// MARK: - Apple AudioToolbox Opus 48 kHz Stereo Encoder

private final class OpusEncoder48k {
    private var converter: AudioConverterRef?
    private let frameSamples: UInt32 = UInt32(CastStreamingAudioSender.samplesPerFrame)
    private let channels: UInt32 = UInt32(CastStreamingAudioSender.channelCount)
    private var outScratch = [UInt8](repeating: 0, count: 1600)
    private(set) var lastStatus: OSStatus = noErr

    var isReady: Bool { converter != nil }

    init(bitRate: UInt32) {
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Double(CastStreamingAudioSender.sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: channels * 4,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Double(CastStreamingAudioSender.sampleRate),
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: frameSamples,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var conv: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &conv)
        lastStatus = status
        guard status == noErr, let c = conv else { return }

        var br = bitRate
        _ = AudioConverterSetProperty(
            c,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &br
        )
        self.converter = c
    }

    deinit {
        if let c = converter {
            AudioConverterDispose(c)
        }
    }

    func encode(interleavedFloats: [Float]) -> Data? {
        guard let converter else { return nil }
        guard interleavedFloats.count == Int(frameSamples * channels) else { return nil }

        final class InputBox {
            let ptr: UnsafeRawPointer
            let byteCount: UInt32
            let frames: UInt32
            var consumed = false

            init(ptr: UnsafeRawPointer, byteCount: UInt32, frames: UInt32) {
                self.ptr = ptr
                self.byteCount = byteCount
                self.frames = frames
            }
        }

        return interleavedFloats.withUnsafeBytes { rawBuf -> Data? in
            guard let base = rawBuf.baseAddress else { return nil }
            let box = InputBox(ptr: base, byteCount: UInt32(rawBuf.count), frames: frameSamples)
            let boxPtr = Unmanaged.passUnretained(box).toOpaque()

            var outPacketDesc = AudioStreamPacketDescription()
            var outPacketCount: UInt32 = 1

            let status: OSStatus = outScratch.withUnsafeMutableBytes { outRaw in
                var outList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: channels,
                        mDataByteSize: UInt32(outRaw.count),
                        mData: outRaw.baseAddress
                    )
                )
                return AudioConverterFillComplexBuffer(
                    converter,
                    { _, ioNumPackets, ioData, _, userData in
                        guard let userData else { return -1 }
                        let b = Unmanaged<InputBox>.fromOpaque(userData).takeUnretainedValue()
                        if b.consumed {
                            ioNumPackets.pointee = 0
                            return noErr
                        }
                        b.consumed = true
                        ioNumPackets.pointee = b.frames
                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers.mNumberChannels = 2
                        ioData.pointee.mBuffers.mDataByteSize = b.byteCount
                        ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: b.ptr)
                        return noErr
                    },
                    boxPtr,
                    &outPacketCount,
                    &outList,
                    &outPacketDesc
                )
            }

            guard status == noErr, outPacketCount == 1, outPacketDesc.mDataByteSize > 0 else {
                lastStatus = status
                return nil
            }
            let start = Int(outPacketDesc.mStartOffset)
            let end = start + Int(outPacketDesc.mDataByteSize)
            guard start >= 0, end <= outScratch.count else { return nil }
            return Data(outScratch[start..<end])
        }
    }
}
