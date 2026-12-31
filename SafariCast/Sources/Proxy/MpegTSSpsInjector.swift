import CommonCrypto
import Foundation

/// Transparent AES-128-CBC decryptor for HLS `#EXT-X-KEY:METHOD=AES-128` playlists (RFC 8216 §5.2).
enum AES128HLSDecryptor {
    /// Parses an HLS `IV=0x...` hex string into a 16-byte big-endian IV (left-padding shorter values with zeros).
    static func parseIV(hexString: String) -> Data? {
        var hex = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("0x") || hex.hasPrefix("0X") {
            hex = String(hex.dropFirst(2))
        }
        guard !hex.isEmpty, hex.count <= 32 else { return nil }
        if hex.count < 32 {
            hex = String(repeating: "0", count: 32 - hex.count) + hex
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(16)
        var idx = hex.startIndex
        for _ in 0..<16 {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        return Data(bytes)
    }

    /// Builds the default RFC 8216 §5.2 16-byte big-endian IV from a segment's media sequence number.
    static func sequenceIV(mediaSequence: UInt64) -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        var be = mediaSequence.bigEndian
        withUnsafeBytes(of: &be) { raw in
            for i in 0..<8 {
                bytes[8 + i] = raw[i]
            }
        }
        return Data(bytes)
    }

    /// Decrypts AES-128-CBC (PKCS#7 padded) ciphertext using CommonCrypto hardware acceleration.
    static func decrypt(ciphertext: Data, key: Data, iv: Data) -> Data? {
        guard key.count == kCCKeySizeAES128,
              iv.count == kCCBlockSizeAES128,
              !ciphertext.isEmpty,
              ciphertext.count % kCCBlockSizeAES128 == 0 else {
            return nil
        }

        let outCapacity = ciphertext.count + kCCBlockSizeAES128
        var outData = Data(count: outCapacity)
        var outLength: size_t = 0

        let status: CCCryptorStatus = outData.withUnsafeMutableBytes { outPtr in
            ciphertext.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress, ciphertext.count,
                            outPtr.baseAddress, outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else { return nil }
        outData.count = outLength
        return outData
    }
}

/// Repairs mid-GOP MPEG-TS H.264 video segments that omit SPS (NAL 7) and/or PPS (NAL 8) before their first frame.
///
/// Google Cast's Default Media Receiver (`CC1AD845`, Shaka Player + `mux.js`) transmuxes each HLS `.ts` segment
/// independently into fragmented MP4 (`moov`/`avcC` + `moof`/`mdat`). When an upstream CDN slices long-GOP anime/VOD
/// streams every ~4 seconds without aligning to keyframes, segments with no SPS/PPS fail transmuxing with
/// `ERROR (code 100)` / `LOAD_FAILED` on seek or trap the player in an infinite `BUFFERING` re-fetch loop mid-playback.
///
/// For compliant segments whose first video access unit already carries SPS+PPS (or audio-only `.ts` segments with no
/// H.264 stream), this helper performs a fast header check and returns the original bytes untouched.
enum MpegTSSpsInjector {
    private static let packetSize = 188
    private static let syncByte: UInt8 = 0x47
    private static let h264StreamType: UInt8 = 0x1B

    struct InspectionResult: Equatable {
        let hasSPS: Bool
        let hasPPS: Bool
        let firstAUHasSPSPPS: Bool
        let spsPpsAnnexB: Data?
    }

    /// Returns `true` if `data` looks like a 188-byte aligned MPEG-TS stream.
    static func isMPEGTS(_ data: Data) -> Bool {
        guard data.count >= packetSize else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            if ptr[0] != syncByte { return false }
            if data.count >= packetSize * 2 && ptr[packetSize] != syncByte { return false }
            return true
        }
    }

    /// Parses PAT (PID 0x0000) and PMT to locate the H.264/AVC elementary stream PID (`stream_type == 0x1B`).
    /// Returns `nil` for non-TS data or audio-only TS segments (e.g. AAC-only streams).
    static func findH264VideoPID(in tsData: Data) -> UInt16? {
        guard isMPEGTS(tsData) else { return nil }
        return tsData.withUnsafeBytes { raw -> UInt16? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let count = tsData.count
            let scanLimit = min(count, packetSize * 64)
            var pmtPID: UInt16?

            // Pass 1: locate PMT PID from PAT (PID 0x0000)
            var off = 0
            while off + packetSize <= scanLimit {
                if base[off] == syncByte {
                    let b1 = base[off + 1]
                    let b2 = base[off + 2]
                    let pid = (UInt16(b1 & 0x1F) << 8) | UInt16(b2)
                    if pid == 0 {
                        let pusi = (b1 & 0x40) != 0
                        let afc = (base[off + 3] >> 4) & 0x03
                        var idx = off + 4
                        if afc == 2 || afc == 3 {
                            guard idx < off + packetSize else { off += packetSize; continue }
                            idx += 1 + Int(base[idx])
                        }
                        if (afc == 1 || afc == 3) && idx < off + packetSize {
                            if pusi {
                                guard idx < off + packetSize else { off += packetSize; continue }
                                idx += 1 + Int(base[idx])
                            }
                            if idx + 12 <= off + packetSize && base[idx] == 0x00 {
                                let secLen = (Int(base[idx + 1] & 0x0F) << 8) | Int(base[idx + 2])
                                let sectionEnd = min(off + packetSize, idx + 3 + max(0, secLen - 4))
                                var pos = idx + 8
                                while pos + 4 <= sectionEnd {
                                    let progNum = (UInt16(base[pos]) << 8) | UInt16(base[pos + 1])
                                    let candidatePID = (UInt16(base[pos + 2] & 0x1F) << 8) | UInt16(base[pos + 3])
                                    if progNum != 0 {
                                        pmtPID = candidatePID
                                        break
                                    }
                                    pos += 4
                                }
                            }
                        }
                        if pmtPID != nil { break }
                    }
                }
                off += packetSize
            }

            guard let targetPMT = pmtPID else { return nil }

            // Pass 2: locate H.264 stream PID in PMT (works even when PMT precedes PAT in the segment)
            off = 0
            while off + packetSize <= scanLimit {
                if base[off] == syncByte {
                    let b1 = base[off + 1]
                    let b2 = base[off + 2]
                    let pid = (UInt16(b1 & 0x1F) << 8) | UInt16(b2)
                    if pid == targetPMT {
                        let pusi = (b1 & 0x40) != 0
                        let afc = (base[off + 3] >> 4) & 0x03
                        var idx = off + 4
                        if afc == 2 || afc == 3 {
                            guard idx < off + packetSize else { off += packetSize; continue }
                            idx += 1 + Int(base[idx])
                        }
                        if (afc == 1 || afc == 3) && idx < off + packetSize {
                            if pusi {
                                guard idx < off + packetSize else { off += packetSize; continue }
                                idx += 1 + Int(base[idx])
                            }
                            if idx + 12 <= off + packetSize && base[idx] == 0x02 {
                                let secLen = (Int(base[idx + 1] & 0x0F) << 8) | Int(base[idx + 2])
                                let progInfoLen = (Int(base[idx + 10] & 0x0F) << 8) | Int(base[idx + 11])
                                let sectionEnd = min(off + packetSize, idx + 3 + max(0, secLen - 4))
                                var pos = idx + 12 + progInfoLen
                                while pos + 5 <= sectionEnd {
                                    let streamType = base[pos]
                                    let esPID = (UInt16(base[pos + 1] & 0x1F) << 8) | UInt16(base[pos + 2])
                                    let esInfoLen = (Int(base[pos + 3] & 0x0F) << 8) | Int(base[pos + 4])
                                    if streamType == h264StreamType {
                                        return esPID
                                    }
                                    pos += 5 + esInfoLen
                                }
                            }
                        }
                    }
                }
                off += packetSize
            }
            return nil
        }
    }

    /// Inspects `videoPID` elementary stream for H.264 SPS (NAL 7) and PPS (NAL 8).
    /// Fast-paths after the first VCL slice if SPS+PPS are already present before it.
    static func inspectH264Parameters(in tsData: Data, videoPID: UInt16) -> InspectionResult {
        var es = Data()
        es.reserveCapacity(min(tsData.count, 64 * 1024))

        // First collect enough ES for a fast check of the first access unit (~64 KB), and only collect the rest
        // of the segment if SPS/PPS wasn't found in the opening access unit.
        let fastScanBytes = 64 * 1024
        var collectedAll = false

        func appendVideoES(fromOffset startOff: Int, maxESBytes: Int?) -> Int {
            var nextOff = startOff
            tsData.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                let count = tsData.count
                while nextOff + packetSize <= count {
                    if let limit = maxESBytes, es.count >= limit {
                        return
                    }
                    if base[nextOff] == syncByte {
                        let b1 = base[nextOff + 1]
                        let b2 = base[nextOff + 2]
                        let pid = (UInt16(b1 & 0x1F) << 8) | UInt16(b2)
                        if pid == videoPID {
                            let pusi = (b1 & 0x40) != 0
                            let afc = (base[nextOff + 3] >> 4) & 0x03
                            var idx = nextOff + 4
                            if afc == 2 || afc == 3 {
                                if idx < nextOff + packetSize {
                                    idx += 1 + Int(base[idx])
                                }
                            }
                            if (afc == 1 || afc == 3) && idx < nextOff + packetSize {
                                let pktEnd = nextOff + packetSize
                                if pusi,
                                   idx + 9 <= pktEnd,
                                   base[idx] == 0x00,
                                   base[idx + 1] == 0x00,
                                   base[idx + 2] == 0x01,
                                   (base[idx + 3] & 0xF0) == 0xE0 {
                                    let pesHdrLen = Int(base[idx + 8])
                                    let payloadStart = idx + 9 + pesHdrLen
                                    if payloadStart < pktEnd {
                                        es.append(base + payloadStart, count: pktEnd - payloadStart)
                                    }
                                } else {
                                    es.append(base + idx, count: pktEnd - idx)
                                }
                            }
                        }
                    }
                    nextOff += packetSize
                }
                collectedAll = true
            }
            return nextOff
        }

        let resumeOff = appendVideoES(fromOffset: 0, maxESBytes: fastScanBytes)
        let fastResult = scanAnnexB(es, isCompleteES: collectedAll)
        if fastResult.firstAUHasSPSPPS || (fastResult.hasSPS && fastResult.hasPPS) || collectedAll {
            return fastResult
        }

        // First 64 KB didn't have both SPS & PPS — scan the rest of the segment in case SPS/PPS appears later (e.g. mid/late IDR).
        _ = appendVideoES(fromOffset: resumeOff, maxESBytes: nil)
        return scanAnnexB(es, isCompleteES: true)
    }

    private static func scanAnnexB(_ es: Data, isCompleteES: Bool) -> InspectionResult {
        guard es.count >= 5 else {
            return InspectionResult(hasSPS: false, hasPPS: false, firstAUHasSPSPPS: false, spsPpsAnnexB: nil)
        }

        var spsPayload: Data?
        var ppsPayload: Data?
        var sawVCLBeforeComplete = false
        var firstAUHasSPSPPS = false

        es.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let n = es.count

            var nalStarts: [(pos: Int, scLen: Int, nalType: UInt8)] = []
            var i = 0
            while i < n - 3 {
                if base[i] == 0x00 && base[i + 1] == 0x00 {
                    if base[i + 2] == 0x01 {
                        let nt = base[i + 3] & 0x1F
                        nalStarts.append((i, 3, nt))
                        i += 4
                        continue
                    } else if i + 4 < n && base[i + 2] == 0x00 && base[i + 3] == 0x01 {
                        let nt = base[i + 4] & 0x1F
                        nalStarts.append((i, 4, nt))
                        i += 5
                        continue
                    }
                }
                i += 1
            }

            for k in 0..<nalStarts.count {
                if !isCompleteES && k + 1 == nalStarts.count {
                    // Wait for the full ES scan before trusting a NAL that might straddle the fast-scan boundary
                    break
                }
                let item = nalStarts[k]
                let payloadStart = item.pos + item.scLen
                var payloadEnd = (k + 1 < nalStarts.count) ? nalStarts[k + 1].pos : n
                // Strip trailing Annex-B zero_byte padding before the next start code (RBSP always ends with non-zero stop bit)
                while payloadEnd > payloadStart + 1 && base[payloadEnd - 1] == 0x00 {
                    payloadEnd -= 1
                }
                guard payloadEnd > payloadStart else { continue }

                switch item.nalType {
                case 7:
                    if spsPayload == nil {
                        spsPayload = Data(bytes: base + payloadStart, count: payloadEnd - payloadStart)
                    }
                case 8:
                    if ppsPayload == nil {
                        ppsPayload = Data(bytes: base + payloadStart, count: payloadEnd - payloadStart)
                    }
                case 1, 2, 5:
                    if spsPayload == nil || ppsPayload == nil {
                        sawVCLBeforeComplete = true
                    } else if !sawVCLBeforeComplete {
                        firstAUHasSPSPPS = true
                    }
                default:
                    break
                }

                if spsPayload != nil && ppsPayload != nil && (firstAUHasSPSPPS || sawVCLBeforeComplete) {
                    break
                }
            }
        }

        if spsPayload != nil && ppsPayload != nil && !sawVCLBeforeComplete {
            firstAUHasSPSPPS = true
        }

        var combined: Data?
        if let sps = spsPayload, let pps = ppsPayload {
            let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
            var out = Data(capacity: 8 + sps.count + pps.count)
            out.append(contentsOf: startCode)
            out.append(sps)
            out.append(contentsOf: startCode)
            out.append(pps)
            combined = out
        }

        return InspectionResult(
            hasSPS: spsPayload != nil,
            hasPPS: ppsPayload != nil,
            firstAUHasSPSPPS: firstAUHasSPSPPS,
            spsPpsAnnexB: combined
        )
    }

    /// Injects `spsPps` (Annex-B formatted `00 00 00 01 <SPS> 00 00 00 01 <PPS>`) into the opening video PES access unit
    /// of `tsData`, splitting any spilled bytes into valid continuation TS packets and renumbering continuity counters
    /// on `videoPID` while leaving all other PIDs, PAT/PMT, PCR, and PTS/DTS intact.
    static func injectSPSPPS(_ spsPps: Data, into tsData: Data, videoPID: UInt16) -> Data {
        guard !spsPps.isEmpty, isMPEGTS(tsData), tsData.count % packetSize == 0 else {
            return tsData
        }

        var out = Data(capacity: tsData.count + packetSize * 2)
        var nextCC: UInt8?
        var injected = false

        tsData.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = tsData.count
            var off = 0

            while off + packetSize <= count {
                let pktPtr = base + off
                if pktPtr[0] != syncByte {
                    out.append(pktPtr, count: packetSize)
                    off += packetSize
                    continue
                }

                let b1 = pktPtr[1]
                let b2 = pktPtr[2]
                let b3 = pktPtr[3]
                let pid = (UInt16(b1 & 0x1F) << 8) | UInt16(b2)
                if pid != videoPID {
                    out.append(pktPtr, count: packetSize)
                    off += packetSize
                    continue
                }

                let pusi = (b1 & 0x40) != 0
                let afc = (b3 >> 4) & 0x03
                let origCC = b3 & 0x0F
                if nextCC == nil {
                    nextCC = origCC
                }

                if !injected && pusi && (afc == 1 || afc == 3) {
                    var adaptLenWithByte = 0
                    if afc == 3 {
                        let afl = Int(pktPtr[4])
                        adaptLenWithByte = 1 + afl
                    }
                    let payloadOffset = 4 + adaptLenWithByte
                    if payloadOffset + 9 <= packetSize,
                       pktPtr[payloadOffset] == 0x00,
                       pktPtr[payloadOffset + 1] == 0x00,
                       pktPtr[payloadOffset + 2] == 0x01,
                       (pktPtr[payloadOffset + 3] & 0xF0) == 0xE0 {
                        let pesHdrDataLen = Int(pktPtr[payloadOffset + 8])
                        let pesHdrTotal = 9 + pesHdrDataLen
                        let payloadLen = packetSize - payloadOffset

                        if pesHdrTotal <= payloadLen {
                            var pesHdr = [UInt8](repeating: 0, count: pesHdrTotal)
                            for k in 0..<pesHdrTotal {
                                pesHdr[k] = pktPtr[payloadOffset + k]
                            }
                            let origPESLen = (Int(pesHdr[4]) << 8) | Int(pesHdr[5])
                            if origPESLen != 0 {
                                let updated = origPESLen + spsPps.count
                                if updated <= 65535 {
                                    pesHdr[4] = UInt8((updated >> 8) & 0xFF)
                                    pesHdr[5] = UInt8(updated & 0xFF)
                                } else {
                                    pesHdr[4] = 0
                                    pesHdr[5] = 0
                                }
                            }

                            let esStart = payloadOffset + pesHdrTotal
                            let esLen = packetSize - esStart
                            var insAt = 0
                            // Insert right after a leading H.264 AUD (NAL 9, 2 bytes: 09 xx) if wholly inside this packet
                            if esLen >= 6,
                               pktPtr[esStart] == 0x00,
                               pktPtr[esStart + 1] == 0x00,
                               pktPtr[esStart + 2] == 0x00,
                               pktPtr[esStart + 3] == 0x01,
                               (pktPtr[esStart + 4] & 0x1F) == 9 {
                                insAt = 6
                            } else if esLen >= 5,
                                      pktPtr[esStart] == 0x00,
                                      pktPtr[esStart + 1] == 0x00,
                                      pktPtr[esStart + 2] == 0x01,
                                      (pktPtr[esStart + 3] & 0x1F) == 9 {
                                insAt = 5
                            }

                            var newPayload = Data(capacity: payloadLen + spsPps.count)
                            newPayload.append(contentsOf: pesHdr)
                            if insAt > 0 {
                                newPayload.append(pktPtr + esStart, count: insAt)
                            }
                            newPayload.append(spsPps)
                            if esLen > insAt {
                                newPayload.append(pktPtr + esStart + insAt, count: esLen - insAt)
                            }

                            // 1. Emit the first TS packet preserving PUSI=1 and any original adaptation field (PCR etc.)
                            let firstCapacity = 184 - adaptLenWithByte
                            let firstCount = min(firstCapacity, newPayload.count)
                            var p1 = [UInt8](repeating: 0, count: packetSize)
                            p1[0] = syncByte
                            p1[1] = b1
                            p1[2] = b2
                            let ccVal = nextCC ?? origCC
                            p1[3] = (b3 & 0xF0) | (ccVal & 0x0F)
                            nextCC = (ccVal &+ 1) & 0x0F
                            if adaptLenWithByte > 0 {
                                for k in 0..<adaptLenWithByte {
                                    p1[4 + k] = pktPtr[4 + k]
                                }
                            }
                            p1.withUnsafeMutableBufferPointer { buf in
                                newPayload.copyBytes(to: buf.baseAddress!.advanced(by: 4 + adaptLenWithByte), from: 0..<firstCount)
                            }
                            out.append(contentsOf: p1)

                            // 2. Emit continuation TS packets (PUSI=0) for spilled payload bytes
                            var cursor = firstCount
                            while cursor < newPayload.count {
                                let remaining = newPayload.count - cursor
                                let curCC = nextCC ?? 0
                                nextCC = (curCC &+ 1) & 0x0F
                                var pk = [UInt8](repeating: 0xFF, count: packetSize)
                                pk[0] = syncByte
                                pk[1] = b1 & 0xBF // clear PUSI
                                pk[2] = b2

                                if remaining >= 184 {
                                    pk[3] = 0x10 | (curCC & 0x0F) // payload only
                                    pk.withUnsafeMutableBufferPointer { buf in
                                        newPayload.copyBytes(to: buf.baseAddress!.advanced(by: 4), from: cursor..<(cursor + 184))
                                    }
                                    cursor += 184
                                } else {
                                    let stuffTotal = 184 - remaining
                                    pk[3] = 0x30 | (curCC & 0x0F) // adaptation field + payload
                                    if stuffTotal == 1 {
                                        pk[4] = 0
                                    } else {
                                        pk[4] = UInt8(stuffTotal - 1)
                                        pk[5] = 0x00 // adaptation flags (stuffing only)
                                        // pk[6..<(4 + stuffTotal)] already initialized to 0xFF
                                    }
                                    pk.withUnsafeMutableBufferPointer { buf in
                                        newPayload.copyBytes(to: buf.baseAddress!.advanced(by: 4 + stuffTotal), from: cursor..<newPayload.count)
                                    }
                                    cursor = newPayload.count
                                }
                                out.append(contentsOf: pk)
                            }

                            injected = true
                            off += packetSize
                            continue
                        }
                    }
                }

                // Subsequent packets on videoPID: keep CC contiguous after insertion
                if injected {
                    var pktCopy = [UInt8](repeating: 0, count: packetSize)
                    for k in 0..<packetSize {
                        pktCopy[k] = pktPtr[k]
                    }
                    if afc == 1 || afc == 3 {
                        let curCC = nextCC ?? origCC
                        pktCopy[3] = (b3 & 0xF0) | (curCC & 0x0F)
                        nextCC = (curCC &+ 1) & 0x0F
                    } else if afc == 2 {
                        // Adaptation-only packet must repeat the previous CC without incrementing (ISO/IEC 13818-1 §2.4.3.3)
                        let prevCC = ((nextCC ?? origCC) &+ 15) & 0x0F
                        pktCopy[3] = (b3 & 0xF0) | prevCC
                    }
                    out.append(contentsOf: pktCopy)
                } else {
                    if afc == 1 || afc == 3 {
                        nextCC = (origCC &+ 1) & 0x0F
                    }
                    out.append(pktPtr, count: packetSize)
                }
                off += packetSize
            }
        }

        return injected ? out : tsData
    }
}
