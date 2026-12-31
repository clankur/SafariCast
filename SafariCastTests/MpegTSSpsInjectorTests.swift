import CommonCrypto
import Network
import XCTest
@testable import SafariCast

/// Regression tests for mid-GOP H.264 HLS streams (e.g. flixcloud/fernbucket AES-128 TS segments
/// sliced every ~4s without aligning to keyframes, which previously caused Chromecast `ERROR 100`
/// / `LOAD_FAILED` on seek and infinite `BUFFERING` loops mid-playback).
final class MpegTSSpsInjectorTests: XCTestCase {

    // MARK: - Helpers to build valid 188-byte MPEG-TS test fixtures

    private static let sampleSPS: [UInt8] = [
        0x67, 0x64, 0x00, 0x28, 0xAC, 0xD9, 0x40, 0x78,
        0x02, 0x27, 0xE5, 0xC0, 0x44, 0x00, 0x00, 0x03,
        0x00, 0x04, 0x00, 0x00, 0x03, 0x00, 0xC0, 0x3C,
        0x60, 0xC6, 0x58
    ]
    private static let samplePPS: [UInt8] = [0x68, 0xEB, 0xE3, 0xCB, 0x22, 0xC0]

    private func makePATPacket(pmtPID: UInt16 = 0x1000) -> Data {
        var pkt = [UInt8](repeating: 0xFF, count: 188)
        pkt[0] = 0x47
        pkt[1] = 0x40 // PUSI=1, PID=0x0000
        pkt[2] = 0x00
        pkt[3] = 0x10 // payload only, CC=0
        pkt[4] = 0x00 // pointer_field
        // PAT table_id=0x00, section_length=13 (5 header + 4 prog + 4 CRC)
        pkt[5] = 0x00
        pkt[6] = 0xB0
        pkt[7] = 13
        pkt[8] = 0x00; pkt[9] = 0x01 // transport_stream_id
        pkt[10] = 0xC1 // version 0, current_next=1
        pkt[11] = 0x00; pkt[12] = 0x00
        // Program 1 -> pmtPID
        pkt[13] = 0x00; pkt[14] = 0x01
        pkt[15] = 0xE0 | UInt8((pmtPID >> 8) & 0x1F)
        pkt[16] = UInt8(pmtPID & 0xFF)
        // Dummy CRC
        pkt[17] = 0x00; pkt[18] = 0x00; pkt[19] = 0x00; pkt[20] = 0x00
        return Data(pkt)
    }

    private func makePMTPacket(pmtPID: UInt16 = 0x1000, streams: [(type: UInt8, pid: UInt16)]) -> Data {
        var pkt = [UInt8](repeating: 0xFF, count: 188)
        pkt[0] = 0x47
        pkt[1] = 0x40 | UInt8((pmtPID >> 8) & 0x1F)
        pkt[2] = UInt8(pmtPID & 0xFF)
        pkt[3] = 0x10
        pkt[4] = 0x00 // pointer_field
        let secLen = 9 + streams.count * 5 + 4
        pkt[5] = 0x02 // PMT table_id
        pkt[6] = 0xB0 | UInt8((secLen >> 8) & 0x0F)
        pkt[7] = UInt8(secLen & 0xFF)
        pkt[8] = 0x00; pkt[9] = 0x01 // program_number
        pkt[10] = 0xC1
        pkt[11] = 0x00; pkt[12] = 0x00
        let pcrPID = streams.first?.pid ?? 0x100
        pkt[13] = 0xE0 | UInt8((pcrPID >> 8) & 0x1F)
        pkt[14] = UInt8(pcrPID & 0xFF)
        pkt[15] = 0xF0; pkt[16] = 0x00 // program_info_length = 0
        var pos = 17
        for s in streams {
            pkt[pos] = s.type
            pkt[pos + 1] = 0xE0 | UInt8((s.pid >> 8) & 0x1F)
            pkt[pos + 2] = UInt8(s.pid & 0xFF)
            pkt[pos + 3] = 0xF0
            pkt[pos + 4] = 0x00
            pos += 5
        }
        return Data(pkt)
    }

    private func makeVideoTSPackets(
        pid: UInt16 = 0x100,
        esPayload: Data,
        startCC: UInt8 = 0,
        includePCR: Bool = true,
        includeAdaptOnlyTail: Bool = false,
        pesPacketLength: UInt16 = 0
    ) -> Data {
        // Minimal 14-byte PES header (video stream_id=0xE0, PTS present)
        let pesHeader: [UInt8] = [
            0x00, 0x00, 0x01, 0xE0,
            UInt8((pesPacketLength >> 8) & 0xFF), UInt8(pesPacketLength & 0xFF),
            0x80, 0x80, 0x05,
            0x21, 0x00, 0x01, 0x00, 0x01
        ]
        var full = Data(pesHeader)
        full.append(esPayload)

        var out = Data()
        var cc = startCC
        var cursor = 0
        var first = true

        while cursor < full.count {
            var pkt = [UInt8](repeating: 0xFF, count: 188)
            pkt[0] = 0x47
            pkt[1] = (first ? 0x40 : 0x00) | UInt8((pid >> 8) & 0x1F)
            pkt[2] = UInt8(pid & 0xFF)

            if first && includePCR {
                // 8-byte adaptation field (length=7, PCR flag=0x10 + 6 bytes PCR)
                let adaptBytes: [UInt8] = [0x07, 0x10, 0x00, 0x01, 0x02, 0x03, 0x7E, 0x00]
                let cap = 184 - adaptBytes.count
                let take = min(cap, full.count - cursor)
                pkt[3] = 0x30 | (cc & 0x0F)
                cc = (cc &+ 1) & 0x0F
                if take < cap {
                    let extra = cap - take
                    pkt[4] = UInt8(7 + extra)
                    for i in 1..<adaptBytes.count { pkt[4 + i] = adaptBytes[i] }
                    pkt.withUnsafeMutableBufferPointer { buf in
                        full.copyBytes(to: buf.baseAddress!.advanced(by: 4 + adaptBytes.count + extra), from: cursor..<(cursor + take))
                    }
                } else {
                    for i in 0..<adaptBytes.count { pkt[4 + i] = adaptBytes[i] }
                    pkt.withUnsafeMutableBufferPointer { buf in
                        full.copyBytes(to: buf.baseAddress!.advanced(by: 4 + adaptBytes.count), from: cursor..<(cursor + take))
                    }
                }
                cursor += take
            } else {
                let remaining = full.count - cursor
                if remaining >= 184 {
                    pkt[3] = 0x10 | (cc & 0x0F)
                    cc = (cc &+ 1) & 0x0F
                    pkt.withUnsafeMutableBufferPointer { buf in
                        full.copyBytes(to: buf.baseAddress!.advanced(by: 4), from: cursor..<(cursor + 184))
                    }
                    cursor += 184
                } else {
                    let stuff = 184 - remaining
                    pkt[3] = 0x30 | (cc & 0x0F)
                    cc = (cc &+ 1) & 0x0F
                    if stuff == 1 {
                        pkt[4] = 0x00
                    } else {
                        pkt[4] = UInt8(stuff - 1)
                        pkt[5] = 0x00
                    }
                    pkt.withUnsafeMutableBufferPointer { buf in
                        full.copyBytes(to: buf.baseAddress!.advanced(by: 4 + stuff), from: cursor..<full.count)
                    }
                    cursor = full.count
                }
            }
            first = false
            out.append(contentsOf: pkt)
        }

        if includeAdaptOnlyTail {
            var adaptOnly = [UInt8](repeating: 0xFF, count: 188)
            adaptOnly[0] = 0x47
            adaptOnly[1] = UInt8((pid >> 8) & 0x1F)
            adaptOnly[2] = UInt8(pid & 0xFF)
            let prevCC = (cc &+ 15) & 0x0F
            adaptOnly[3] = 0x20 | prevCC // afc=2 (adaptation-only, CC must not increment)
            adaptOnly[4] = 183
            adaptOnly[5] = 0x00
            out.append(contentsOf: adaptOnly)
        }
        return out
    }

    private func extractVideoES(from tsData: Data, videoPID: UInt16 = 0x100) -> (es: Data, firstPESLength: UInt16?) {
        var es = Data()
        var firstPESLen: UInt16?
        for off in stride(from: 0, to: tsData.count, by: 188) {
            guard off + 188 <= tsData.count, tsData[off] == 0x47 else { continue }
            let pid = (UInt16(tsData[off + 1] & 0x1F) << 8) | UInt16(tsData[off + 2])
            guard pid == videoPID else { continue }
            let pusi = (tsData[off + 1] & 0x40) != 0
            let afc = (tsData[off + 3] >> 4) & 0x03
            var idx = off + 4
            if afc == 2 || afc == 3 {
                idx += 1 + Int(tsData[idx])
            }
            guard (afc == 1 || afc == 3), idx < off + 188 else { continue }
            let pktEnd = off + 188
            if pusi, idx + 9 <= pktEnd, tsData[idx] == 0x00, tsData[idx + 1] == 0x00, tsData[idx + 2] == 0x01 {
                if firstPESLen == nil {
                    firstPESLen = (UInt16(tsData[idx + 4]) << 8) | UInt16(tsData[idx + 5])
                }
                let start = idx + 9 + Int(tsData[idx + 8])
                if start < pktEnd {
                    es.append(tsData.subdata(in: start..<pktEnd))
                }
            } else {
                es.append(tsData.subdata(in: idx..<pktEnd))
            }
        }
        return (es, firstPESLen)
    }

    private func encryptAES128CBC(_ plaintext: Data, key: Data, iv: Data) throws -> Data {
        let outCapacity = plaintext.count + kCCBlockSizeAES128
        var out = Data(count: outCapacity)
        var outLen: size_t = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            plaintext.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress, plaintext.count,
                            outPtr.baseAddress, outCapacity,
                            &outLen
                        )
                    }
                }
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        out.count = outLen
        return out
    }

    private func makeCompliantKeyframeSegment() -> Data {
        var es = Data([0x00, 0x00, 0x00, 0x01, 0x09, 0x10]) // AUD
        es.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        es.append(contentsOf: Self.sampleSPS)
        es.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        es.append(contentsOf: Self.samplePPS)
        es.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x65]) // IDR slice
        es.append(Data(repeating: 0xAB, count: 300))

        var seg = Data()
        seg.append(makePATPacket())
        seg.append(makePMTPacket(streams: [(type: 0x1B, pid: 0x100)]))
        seg.append(makeVideoTSPackets(pid: 0x100, esPayload: es, startCC: 0))
        return seg
    }

    // MARK: - AES-128 Decryptor Tests

    func testAES128DecryptorExplicitIVSequenceIVAndRoundTrip() throws {
        let key = Data((0..<16).map { UInt8($0 + 1) })
        let explicitIV = try XCTUnwrap(AES128HLSDecryptor.parseIV(hexString: "0x34666292db9b707a9def577a0c013bf2"))
        XCTAssertEqual(explicitIV.count, 16)
        XCTAssertEqual(explicitIV[0], 0x34)
        XCTAssertEqual(explicitIV[15], 0xF2)

        // Short hex IV must left-pad with zeros per RFC 8216
        let shortIV = try XCTUnwrap(AES128HLSDecryptor.parseIV(hexString: "0x1A2B"))
        XCTAssertEqual(shortIV.count, 16)
        XCTAssertEqual(shortIV[14], 0x1A)
        XCTAssertEqual(shortIV[15], 0x2B)
        XCTAssertNil(AES128HLSDecryptor.parseIV(hexString: "0xZZZZ"))

        // Sequence number IV (RFC 8216 §5.2)
        let seqIV = AES128HLSDecryptor.sequenceIV(mediaSequence: 22)
        XCTAssertEqual(seqIV.count, 16)
        XCTAssertEqual(seqIV[15], 22)
        XCTAssertTrue(seqIV.prefix(15).allSatisfy { $0 == 0 })

        // Round-trip encrypt & decrypt
        let samplePlain = Data(repeating: 0x47, count: 188 * 3)
        let cipher = try encryptAES128CBC(samplePlain, key: key, iv: explicitIV)
        XCTAssertEqual(cipher.count % 16, 0)
        let decrypted = AES128HLSDecryptor.decrypt(ciphertext: cipher, key: key, iv: explicitIV)
        XCTAssertEqual(decrypted, samplePlain)

        // Truncated ciphertext (not multiple of 16) must fail cleanly
        XCTAssertNil(AES128HLSDecryptor.decrypt(ciphertext: cipher.dropLast(3), key: key, iv: explicitIV))
    }

    // MARK: - MPEG-TS H.264 SPS/PPS Inspection & Repair Tests

    func testFindH264VideoPIDHandlesVideoAudioOnlyAndPMTBeforePAT() {
        var videoTS = Data()
        videoTS.append(makePATPacket())
        videoTS.append(makePMTPacket(streams: [(type: 0x1B, pid: 0x100)]))
        XCTAssertEqual(MpegTSSpsInjector.findH264VideoPID(in: videoTS), 0x100)

        // PMT appearing before PAT must still resolve via two-pass scan
        var pmtFirstTS = Data()
        pmtFirstTS.append(makePMTPacket(pmtPID: 0x1000, streams: [(type: 0x1B, pid: 0x102)]))
        pmtFirstTS.append(makePATPacket(pmtPID: 0x1000))
        XCTAssertEqual(MpegTSSpsInjector.findH264VideoPID(in: pmtFirstTS), 0x102)

        var audioOnlyTS = Data()
        audioOnlyTS.append(makePATPacket())
        audioOnlyTS.append(makePMTPacket(streams: [(type: 0x0F, pid: 0x101)]))
        XCTAssertNil(MpegTSSpsInjector.findH264VideoPID(in: audioOnlyTS), "Audio-only AAC TS must return nil video PID")
    }

    func testInjectSPSPPSRepairsMidGOPSegmentPreservesExactESBytesAndContinuityCounters() throws {
        let seg0 = makeCompliantKeyframeSegment()
        let vpid = try XCTUnwrap(MpegTSSpsInjector.findH264VideoPID(in: seg0))
        XCTAssertEqual(vpid, 0x100)
        let seg0Insp = MpegTSSpsInjector.inspectH264Parameters(in: seg0, videoPID: vpid)
        XCTAssertTrue(seg0Insp.firstAUHasSPSPPS, "Compliant seg-0 already has SPS+PPS before first VCL slice")
        let extractedSpsPps = try XCTUnwrap(seg0Insp.spsPpsAnnexB)

        // Build mid-GOP seg-30 with AUD + distinctive non-IDR payload (ZERO SPS, ZERO PPS, ZERO IDR)
        let aud = Data([0x00, 0x00, 0x00, 0x01, 0x09, 0x30])
        var slicePayload = Data([0x00, 0x00, 0x00, 0x01, 0x41])
        slicePayload.append(Data((0..<400).map { UInt8(($0 * 7 + 13) & 0xFF) }))
        var seg30ES = Data()
        seg30ES.append(aud)
        seg30ES.append(slicePayload)

        var seg30 = Data()
        seg30.append(makePATPacket())
        seg30.append(makePMTPacket(streams: [(type: 0x1B, pid: 0x100)]))
        seg30.append(makeVideoTSPackets(pid: 0x100, esPayload: seg30ES, startCC: 5, includePCR: true, includeAdaptOnlyTail: true))

        let beforeInsp = MpegTSSpsInjector.inspectH264Parameters(in: seg30, videoPID: vpid)
        XCTAssertFalse(beforeInsp.hasSPS)
        XCTAssertFalse(beforeInsp.hasPPS)
        XCTAssertFalse(beforeInsp.firstAUHasSPSPPS)

        let repaired = MpegTSSpsInjector.injectSPSPPS(extractedSpsPps, into: seg30, videoPID: vpid)
        XCTAssertGreaterThan(repaired.count, seg30.count)
        XCTAssertEqual(repaired.count % 188, 0, "Repaired TS must stay strictly 188-byte packet aligned")

        // Verify reassembled ES equals AUD + extractedSpsPps + original slicePayload byte-for-byte!
        var expectedES = Data()
        expectedES.append(aud)
        expectedES.append(extractedSpsPps)
        expectedES.append(slicePayload)
        let (reassembledES, _) = extractVideoES(from: repaired, videoPID: vpid)
        XCTAssertEqual(reassembledES, expectedES, "Original ES bytes must survive intact immediately after injected SPS+PPS")

        let afterInsp = MpegTSSpsInjector.inspectH264Parameters(in: repaired, videoPID: vpid)
        XCTAssertTrue(afterInsp.firstAUHasSPSPPS)
        XCTAssertEqual(afterInsp.spsPpsAnnexB, extractedSpsPps)

        // Verify sync byte (0x47) on every packet AND strictly contiguous continuity counters on videoPID
        var expectedCC: UInt8?
        for off in stride(from: 0, to: repaired.count, by: 188) {
            XCTAssertEqual(repaired[off], 0x47, "Missing TS sync byte at offset \(off)")
            let pid = (UInt16(repaired[off + 1] & 0x1F) << 8) | UInt16(repaired[off + 2])
            guard pid == vpid else { continue }
            let afc = (repaired[off + 3] >> 4) & 0x03
            let cc = repaired[off + 3] & 0x0F
            if let exp = expectedCC {
                if afc == 2 {
                    XCTAssertEqual(cc, (exp &+ 15) & 0x0F, "Adaptation-only packet must repeat previous CC")
                } else {
                    XCTAssertEqual(cc, exp, "Video PID continuity counter broke at offset \(off)")
                    expectedCC = (exp &+ 1) & 0x0F
                }
            } else {
                expectedCC = (cc &+ 1) & 0x0F
            }
        }
    }

    func testInjectSPSPPSUpdatesPESPacketLengthHandlesOverflowAndMultiPacketSpill() throws {
        // Large synthetic SPS+PPS (>200B) forces a 2-packet continuation spill (testing full 184B packet + partial tail)
        let largeSpsPps = Data([0x00, 0x00, 0x00, 0x01, 0x67]) + Data(repeating: 0x55, count: 210)
            + Data([0x00, 0x00, 0x00, 0x01, 0x68, 0xEE, 0x3C, 0x80])

        let origES = Data([0x00, 0x00, 0x00, 0x01, 0x41]) + Data((0..<260).map { UInt8($0 & 0xFF) })

        // Case 1: non-zero PES_packet_length (e.g. 500) -> increments by largeSpsPps.count
        var tsBounded = Data()
        tsBounded.append(makePATPacket())
        tsBounded.append(makePMTPacket(streams: [(type: 0x1B, pid: 0x100)]))
        tsBounded.append(makeVideoTSPackets(pid: 0x100, esPayload: origES, pesPacketLength: 500))

        let repairedBounded = MpegTSSpsInjector.injectSPSPPS(largeSpsPps, into: tsBounded, videoPID: 0x100)
        XCTAssertEqual(repairedBounded.count % 188, 0)
        let (es1, pesLen1) = extractVideoES(from: repairedBounded, videoPID: 0x100)
        XCTAssertEqual(pesLen1, UInt16(500 + largeSpsPps.count))
        XCTAssertEqual(es1, largeSpsPps + origES, "Multi-packet spill must preserve every ES byte in order")

        // Case 2: PES_packet_length near 65535 -> overflows to 0 (valid unbounded video PES)
        var tsOverflow = Data()
        tsOverflow.append(makePATPacket())
        tsOverflow.append(makePMTPacket(streams: [(type: 0x1B, pid: 0x100)]))
        tsOverflow.append(makeVideoTSPackets(pid: 0x100, esPayload: origES, pesPacketLength: 65500))

        let repairedOverflow = MpegTSSpsInjector.injectSPSPPS(largeSpsPps, into: tsOverflow, videoPID: 0x100)
        let (_, pesLen2) = extractVideoES(from: repairedOverflow, videoPID: 0x100)
        XCTAssertEqual(pesLen2, 0, "Overflowing non-zero video PES_packet_length must reset to 0 (unbounded)")
    }

    func testInspectDetectsLateSPSPPSAfterInitialNonIDRFrames() throws {
        var es = Data([0x00, 0x00, 0x00, 0x01, 0x09, 0x30])
        es.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x41]) // non-IDR slice FIRST
        es.append(Data(repeating: 0x22, count: 250))
        es.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        es.append(contentsOf: Self.sampleSPS)
        es.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        es.append(contentsOf: Self.samplePPS)
        es.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x65]) // IDR later
        es.append(Data(repeating: 0x33, count: 100))

        var seg25 = Data()
        seg25.append(makePATPacket())
        seg25.append(makePMTPacket(streams: [(type: 0x1B, pid: 0x100)]))
        seg25.append(makeVideoTSPackets(pid: 0x100, esPayload: es))

        let insp = MpegTSSpsInjector.inspectH264Parameters(in: seg25, videoPID: 0x100)
        XCTAssertTrue(insp.hasSPS)
        XCTAssertTrue(insp.hasPPS)
        XCTAssertFalse(insp.firstAUHasSPSPPS, "SPS+PPS appearing after initial non-IDR slice must flag firstAUHasSPSPPS == false")
        let spsPps = try XCTUnwrap(insp.spsPpsAnnexB)

        let repaired = MpegTSSpsInjector.injectSPSPPS(spsPps, into: seg25, videoPID: 0x100)
        let after = MpegTSSpsInjector.inspectH264Parameters(in: repaired, videoPID: 0x100)
        XCTAssertTrue(after.firstAUHasSPSPPS)
    }

    // MARK: - LocalMediaProxy Playlist Rewriting & Master Synthesis Regressions

    func testRewriteM3U8HandlesStandardAES128SampleAESFMP4ByteRangeAndMixedKeys() {
        let proxy = LocalMediaProxy()
        defer { proxy.stop() }
        XCTAssertTrue(proxy.startIfNeeded(allowLoopbackFallback: true))

        let sid = proxy.registerSession(referer: "https://flixcloud.cc/e/test", userAgent: nil, cookies: nil)

        // 1. Standard AES-128 MPEG-TS playlist -> #EXT-X-KEY stripped for transparent proxy decryption
        let aesTS = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="https://fetch8.flixcloud.cc/key.bin",IV=0x34666292db9b707a9def577a0c013bf2
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:0
        #EXTINF:4.0,
        https://fernbucket.cc/seg-0.png
        #EXT-X-ENDLIST
        """
        let rewrittenTS = proxy.rewriteM3U8(aesTS, baseURL: URL(string: "https://fetch8.flixcloud.cc/video.m3u8")!, sessionId: sid)
        XCTAssertFalse(rewrittenTS.contains("#EXT-X-KEY:"), "Standard AES-128 TS playlist must strip #EXT-X-KEY for transparent proxy decryption + SPS/PPS repair")
        XCTAssertTrue(rewrittenTS.contains("k=seg_ts&"))

        // 2. SAMPLE-AES DRM playlist -> #EXT-X-KEY MUST be preserved untouched
        let sampleAES = """
        #EXTM3U
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="https://drm.example.com/key.bin",KEYFORMAT="com.apple.streamingkeydelivery"
        #EXTINF:4.0,
        https://drm.example.com/seg-0.ts
        #EXT-X-ENDLIST
        """
        let rewrittenSample = proxy.rewriteM3U8(sampleAES, baseURL: URL(string: "https://drm.example.com/video.m3u8")!, sessionId: sid)
        XCTAssertTrue(rewrittenSample.contains("#EXT-X-KEY:METHOD=SAMPLE-AES"), "SAMPLE-AES / FairPlay keys must pass through untouched")

        // 3. Mixed SAMPLE-AES -> AES-128 playlist -> must emit METHOD=NONE before proxy-decrypted segments!
        let mixedKeys = """
        #EXTM3U
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="https://drm.example.com/drm.key",KEYFORMAT="com.apple.streamingkeydelivery"
        #EXTINF:4.0,
        https://cdn.example.com/seg-0.ts
        #EXT-X-KEY:METHOD=AES-128,URI="https://cdn.example.com/aes.key",IV=0x00000000000000000000000000000001
        #EXTINF:4.0,
        https://cdn.example.com/seg-1.ts
        #EXT-X-ENDLIST
        """
        let rewrittenMixed = proxy.rewriteM3U8(mixedKeys, baseURL: URL(string: "https://cdn.example.com/video.m3u8")!, sessionId: sid)
        XCTAssertTrue(rewrittenMixed.contains("#EXT-X-KEY:METHOD=SAMPLE-AES"))
        XCTAssertTrue(rewrittenMixed.contains("#EXT-X-KEY:METHOD=NONE"), "Transition from passthrough SAMPLE-AES to proxy-decrypted AES-128 must emit METHOD=NONE")
        XCTAssertFalse(rewrittenMixed.contains("METHOD=AES-128"))

        // 4. fMP4 playlist (#EXT-X-MAP) -> #EXT-X-KEY MUST be preserved untouched
        let fmp4AES = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="https://cdn.example.com/key.bin"
        #EXT-X-MAP:URI="https://cdn.example.com/init.mp4"
        #EXTINF:4.0,
        https://cdn.example.com/seg-0.m4s
        #EXT-X-ENDLIST
        """
        let rewrittenFMP4 = proxy.rewriteM3U8(fmp4AES, baseURL: URL(string: "https://cdn.example.com/video.m3u8")!, sessionId: sid)
        XCTAssertTrue(rewrittenFMP4.contains("#EXT-X-KEY:METHOD=AES-128"), "fMP4 playlists must preserve #EXT-X-KEY untouched")

        // 5. #EXT-X-BYTERANGE MPEG-TS playlist -> must preserve #EXT-X-KEY and use seg_ts_br (streaming pass-through)
        let byteRangeTS = """
        #EXTM3U
        #EXT-X-VERSION:4
        #EXT-X-KEY:METHOD=AES-128,URI="https://cdn.example.com/key.bin"
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:100000@0
        https://cdn.example.com/full.ts
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:100000@100000
        https://cdn.example.com/full.ts
        #EXT-X-ENDLIST
        """
        let rewrittenBR = proxy.rewriteM3U8(byteRangeTS, baseURL: URL(string: "https://cdn.example.com/br.m3u8")!, sessionId: sid)
        XCTAssertTrue(rewrittenBR.contains("#EXT-X-KEY:METHOD=AES-128"), "#EXT-X-BYTERANGE TS playlists must preserve #EXT-X-KEY untouched")
        XCTAssertTrue(rewrittenBR.contains("k=seg_ts_br&"), "#EXT-X-BYTERANGE TS segments must use seg_ts_br so Range headers stream directly upstream")
    }

    func testSynthesizedMasterOmitsIndependentSegmentsWhenSourcePlaylistLacksIt() async throws {
        let proxy = LocalMediaProxy()
        defer { proxy.stop() }
        XCTAssertTrue(proxy.startIfNeeded(allowLoopbackFallback: true))

        let videoManifest = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXTINF:4.0,
        https://fernbucket.cc/seg-0.png
        #EXT-X-ENDLIST
        """
        let audioManifest = """
        #EXTM3U
        #EXT-X-VERSION:6
        #EXT-X-TARGETDURATION:4
        #EXTINF:4.0,
        https://fernbucket.cc/audio/seg-0.png
        #EXT-X-ENDLIST
        """
        let sid = proxy.registerSession(
            referer: "https://flixcloud.cc/e/test",
            userAgent: nil,
            cookies: nil,
            inlineManifest: videoManifest,
            inlineBaseURL: "https://fetch8.flixcloud.cc/video.m3u8",
            inlineAudioManifest: audioManifest,
            inlineAudioBaseURL: "https://fetch8.flixcloud.cc/audio.m3u8",
            audioTracks: [(label: "Native", language: "jpn", url: "https://fetch8.flixcloud.cc/audio.m3u8", inlineManifest: audioManifest)],
            useLoopback: true
        )

        let masterURL = try XCTUnwrap(proxy.inlinePlaylistURL(sessionId: sid).flatMap(URL.init(string:)))
        let (data, response) = try await URLSession.shared.data(from: masterURL)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        let body = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(body.contains("#EXT-X-STREAM-INF:"))
        XCTAssertFalse(
            body.contains("#EXT-X-INDEPENDENT-SEGMENTS"),
            "Synthesized master must NOT claim #EXT-X-INDEPENDENT-SEGMENTS when source playlist omits it"
        )
    }

    // MARK: - End-to-End LocalMediaProxy HTTP Test (AES-128 + Cold-Start SPS/PPS Repair + Range 206/416)

    func testEndToEndProxyDecryptsAES128RepairsMidGOPSegmentAndServesRangeRequests() async throws {
        guard let lanIP = LocalMediaProxy.currentWiFiIPv4(),
              LocalMediaProxy.classifyHost(lanIP) == .privateLAN else {
            throw XCTSkip("No private LAN IPv4 available for local upstream test server")
        }

        let aesKey = Data((0..<16).map { UInt8(0xA0 + $0) })
        let ivHex = "0x34666292db9b707a9def577a0c013bf2"
        let iv = try XCTUnwrap(AES128HLSDecryptor.parseIV(hexString: ivHex))

        // Build plaintext keyframe seg-0 and mid-GOP seg-22 (no SPS/PPS!)
        let seg0Plain = makeCompliantKeyframeSegment()
        let seg0Insp = MpegTSSpsInjector.inspectH264Parameters(in: seg0Plain, videoPID: 0x100)
        let expectedSpsPps = try XCTUnwrap(seg0Insp.spsPpsAnnexB)

        let seg22ES = Data([0x00, 0x00, 0x00, 0x01, 0x09, 0x30, 0x00, 0x00, 0x00, 0x01, 0x41]) + Data(repeating: 0x5A, count: 320)
        var seg22Plain = Data()
        seg22Plain.append(makePATPacket())
        seg22Plain.append(makePMTPacket(streams: [(type: 0x1B, pid: 0x100)]))
        seg22Plain.append(makeVideoTSPackets(pid: 0x100, esPayload: seg22ES, startCC: 3))

        let seg0Cipher = try encryptAES128CBC(seg0Plain, key: aesKey, iv: iv)
        let seg22Cipher = try encryptAES128CBC(seg22Plain, key: aesKey, iv: iv)

        // Spin up a tiny in-process upstream HTTP server bound on the LAN IP
        let serverQueue = DispatchQueue(label: "test.upstream.http")
        let listener = try NWListener(using: .tcp, on: .any)
        let readySem = DispatchSemaphore(value: 0)
        var upstreamPort: UInt16 = 0
        listener.stateUpdateHandler = { state in
            if case .ready = state {
                upstreamPort = listener.port?.rawValue ?? 0
                readySem.signal()
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: serverQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let firstLine = req.components(separatedBy: "\r\n").first ?? ""
                let path = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let body: Data
                let ct: String
                if path == "/key.bin" {
                    body = aesKey; ct = "application/octet-stream"
                } else if path == "/seg-0.png" {
                    body = seg0Cipher; ct = "image/png"
                } else if path == "/seg-22.png" {
                    body = seg22Cipher; ct = "image/png"
                } else {
                    let resp = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    conn.send(content: resp, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }
                var resp = Data("HTTP/1.1 200 OK\r\nContent-Type: \(ct)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                resp.append(body)
                conn.send(content: resp, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        listener.start(queue: serverQueue)
        _ = readySem.wait(timeout: .now() + 2.0)
        defer { listener.cancel() }
        XCTAssertGreaterThan(upstreamPort, 0)

        let upstreamBase = "http://\(lanIP):\(upstreamPort)"
        let mediaManifest = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="\(upstreamBase)/key.bin",IV=\(ivHex)
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:0
        #EXTINF:4.0,
        \(upstreamBase)/seg-0.png
        #EXTINF:4.0,
        \(upstreamBase)/seg-22.png
        #EXT-X-ENDLIST
        """

        let proxy = LocalMediaProxy()
        proxy.allowLocalNetworkStreams = true
        defer { proxy.stop() }
        XCTAssertTrue(proxy.startIfNeeded(allowLoopbackFallback: true))

        let sid = proxy.registerSession(
            referer: upstreamBase,
            userAgent: nil,
            cookies: nil,
            inlineManifest: mediaManifest,
            inlineBaseURL: "\(upstreamBase)/video.m3u8",
            useLoopback: true
        )

        // 1. Fetch rewritten inline playlist -> must NOT contain #EXT-X-KEY
        let playlistURL = try XCTUnwrap(proxy.inlinePlaylistURL(sessionId: sid).flatMap(URL.init(string:)))
        let (plData, plResp) = try await URLSession.shared.data(from: playlistURL)
        XCTAssertEqual((plResp as? HTTPURLResponse)?.statusCode, 200)
        let plText = try XCTUnwrap(String(data: plData, encoding: .utf8))
        XCTAssertFalse(plText.contains("#EXT-X-KEY:"))

        let segURLs = plText.components(separatedBy: .newlines).filter { $0.hasPrefix("http://") }
        XCTAssertEqual(segURLs.count, 2)

        // 2. Fetch mid-GOP seg-22 directly -> proxy must decrypt AES-128 AND inject SPS+PPS!
        let seg22URL = try XCTUnwrap(URL(string: segURLs[1]))
        let (s22Data, s22Resp) = try await URLSession.shared.data(from: seg22URL)
        let s22HTTP = try XCTUnwrap(s22Resp as? HTTPURLResponse)
        XCTAssertEqual(s22HTTP.statusCode, 200)
        XCTAssertEqual(s22HTTP.value(forHTTPHeaderField: "Content-Type"), "video/mp2t")
        XCTAssertEqual(s22Data.count % 188, 0)
        let s22Insp = MpegTSSpsInjector.inspectH264Parameters(in: s22Data, videoPID: 0x100)
        XCTAssertTrue(s22Insp.firstAUHasSPSPPS, "Proxy must serve decrypted & SPS+PPS-repaired mid-GOP segment")
        XCTAssertEqual(s22Insp.spsPpsAnnexB, expectedSpsPps)

        // 3. Valid Range request on repaired seg-22 -> must return 206 Partial Content matching first 188 bytes
        var rangeReq = URLRequest(url: seg22URL)
        rangeReq.setValue("bytes=0-187", forHTTPHeaderField: "Range")
        let (rData, rResp) = try await URLSession.shared.data(for: rangeReq)
        let rHTTP = try XCTUnwrap(rResp as? HTTPURLResponse)
        XCTAssertEqual(rHTTP.statusCode, 206)
        XCTAssertEqual(rData, s22Data.prefix(188))

        // 4. Out-of-bounds Range request -> must return 416 Range Not Satisfiable
        var badRangeReq = URLRequest(url: seg22URL)
        badRangeReq.setValue("bytes=999999-1000000", forHTTPHeaderField: "Range")
        let (_, badResp) = try await URLSession.shared.data(for: badRangeReq)
        XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, 416)
    }
}
