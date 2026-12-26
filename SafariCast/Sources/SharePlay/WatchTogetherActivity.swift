import Compression
import CoreTransferable
import Foundation
@preconcurrency import GroupActivities
import UniformTypeIdentifiers

/// Lightweight SharePlay GroupActivity used to invite friends on FaceTime / Messages
/// into a synchronized SafariCast Watch Together session.
struct WatchTogetherActivity: GroupActivity, Codable, Hashable {
    static let activityIdentifier = "com.ankur.safaricast.watch-together"

    let streamId: String
    let title: String
    let artworkURL: String?
    let refererURL: String?
    let fallbackStreamURL: String?

    var metadata: GroupActivityMetadata {
        var meta = GroupActivityMetadata()
        meta.type = .watchTogether
        meta.title = title
        meta.subtitle = "Watch Together in SafariCast"
        if let ref = refererURL, let url = URL(string: ref) {
            meta.fallbackURL = url
        }
        return meta
    }
}

/// Control messages sent reliably over `GroupSessionMessenger` when the host switches episodes
/// during an active SharePlay session.
enum WatchTogetherControlMessage: Codable {
    case streamChanged(streamId: String, title: String)
}

/// Full stream payload transferred over `GroupSessionJournal` (handles larger manifests and
/// automatic re-delivery to late joiners without hitting `GroupSessionMessenger` size limits).
struct WatchTogetherPayloadTransfer: Codable, Transferable {
    let streamId: String
    let payload: CastPayload

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: .data) { transfer in
            try Self.encodeCompressed(transfer)
        } importing: { data in
            try Self.decodeCompressed(data)
        }
    }

    private static let magicCompressed = Data([0x53, 0x43, 0x5A, 0x31]) // "SCZ1"

    private static func encodeCompressed(_ value: WatchTogetherPayloadTransfer) throws -> Data {
        let json = try JSONEncoder().encode(value)
        guard json.count > 256 else { return json }

        let dstCapacity = json.count + 128
        var dst = Data(count: dstCapacity)
        let compressedSize = json.withUnsafeBytes { srcPtr -> Int in
            guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dst.withUnsafeMutableBytes { dstPtr -> Int in
                guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dstBase, dstCapacity, srcBase, json.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard compressedSize > 0, compressedSize + 4 < json.count else {
            return json
        }
        var out = Data(capacity: compressedSize + 4)
        out.append(magicCompressed)
        out.append(dst.prefix(compressedSize))
        return out
    }

    private static func decodeCompressed(_ data: Data) throws -> WatchTogetherPayloadTransfer {
        if data.count > 4 && data.prefix(4) == magicCompressed {
            let compressed = data.dropFirst(4)
            let maxOutput = 2 * 1024 * 1024
            var dst = Data(count: maxOutput)
            let decodedSize = compressed.withUnsafeBytes { srcPtr -> Int in
                guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return dst.withUnsafeMutableBytes { dstPtr -> Int in
                    guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(dstBase, maxOutput, srcBase, compressed.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard decodedSize > 0 else {
                throw CocoaError(.coderReadCorrupt)
            }
            dst.count = decodedSize
            return try JSONDecoder().decode(WatchTogetherPayloadTransfer.self, from: dst)
        }
        return try JSONDecoder().decode(WatchTogetherPayloadTransfer.self, from: data)
    }
}
