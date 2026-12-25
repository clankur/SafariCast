import Foundation

/// Minimal, zero-dependency Protobuf encoder/decoder for Google CastV2 `CastMessage`.
/// Spec: extensions.api.cast_channel.CastMessage
///   1: protocol_version (varint, 0 = CASTV2_1_0)
///   2: source_id (string)
///   3: destination_id (string)
///   4: namespace (string)
///   5: payload_type (varint, 0 = STRING, 1 = BINARY)
///   6: payload_utf8 (string, optional)
///   7: payload_binary (bytes, optional)
struct CastMessage {
    var protocolVersion: UInt64 = 0
    var sourceId: String
    var destinationId: String
    var namespace: String
    var payloadType: UInt64 = 0
    var payloadUtf8: String?
    var payloadBinary: Data?

    func encode() -> Data {
        var out = Data()
        appendVarintField(1, value: protocolVersion, to: &out)
        appendStringField(2, value: sourceId, to: &out)
        appendStringField(3, value: destinationId, to: &out)
        appendStringField(4, value: namespace, to: &out)
        appendVarintField(5, value: payloadType, to: &out)
        if let s = payloadUtf8 {
            appendStringField(6, value: s, to: &out)
        }
        if let b = payloadBinary {
            appendBytesField(7, value: b, to: &out)
        }
        return out
    }

    /// Length-prefixed CastV2 frame: 4-byte big-endian UInt32 + protobuf bytes.
    func framed() -> Data {
        let body = encode()
        var length = UInt32(body.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        return frame
    }

    static func decode(_ data: Data) -> CastMessage? {
        var idx = 0
        let bytes = [UInt8](data)
        var protocolVersion: UInt64 = 0
        var sourceId = ""
        var destinationId = ""
        var namespace = ""
        var payloadType: UInt64 = 0
        var payloadUtf8: String?
        var payloadBinary: Data?

        while idx < bytes.count {
            guard let tag = readVarint(bytes, &idx) else { return nil }
            let fieldNumber = tag >> 3
            let wireType = tag & 0x7

            switch wireType {
            case 0: // varint
                guard let val = readVarint(bytes, &idx) else { return nil }
                switch fieldNumber {
                case 1: protocolVersion = val
                case 5: payloadType = val
                default: break
                }
            case 2: // length-delimited
                guard let len = readVarint(bytes, &idx) else { return nil }
                let end = idx + Int(len)
                guard end <= bytes.count else { return nil }
                let slice = Data(bytes[idx..<end])
                idx = end
                switch fieldNumber {
                case 2: sourceId = String(data: slice, encoding: .utf8) ?? ""
                case 3: destinationId = String(data: slice, encoding: .utf8) ?? ""
                case 4: namespace = String(data: slice, encoding: .utf8) ?? ""
                case 6: payloadUtf8 = String(data: slice, encoding: .utf8)
                case 7: payloadBinary = slice
                default: break
                }
            case 1: // 64-bit
                idx += 8
                if idx > bytes.count { return nil }
            case 5: // 32-bit
                idx += 4
                if idx > bytes.count { return nil }
            default:
                return nil
            }
        }

        return CastMessage(
            protocolVersion: protocolVersion,
            sourceId: sourceId,
            destinationId: destinationId,
            namespace: namespace,
            payloadType: payloadType,
            payloadUtf8: payloadUtf8,
            payloadBinary: payloadBinary
        )
    }

    private func appendVarint(_ v: UInt64, to data: inout Data) {
        var value = v
        while true {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 {
                byte |= 0x80
                data.append(byte)
            } else {
                data.append(byte)
                break
            }
        }
    }

    private func appendVarintField(_ field: UInt64, value: UInt64, to data: inout Data) {
        appendVarint((field << 3) | 0, to: &data)
        appendVarint(value, to: &data)
    }

    private func appendBytesField(_ field: UInt64, value: Data, to data: inout Data) {
        appendVarint((field << 3) | 2, to: &data)
        appendVarint(UInt64(value.count), to: &data)
        data.append(value)
    }

    private func appendStringField(_ field: UInt64, value: String, to data: inout Data) {
        appendBytesField(field, value: Data(value.utf8), to: &data)
    }

    private static func readVarint(_ bytes: [UInt8], _ idx: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while idx < bytes.count {
            let b = bytes[idx]
            idx += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 {
                return result
            }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }
}
