import CryptoKit
import Foundation
import zlib

enum ScreenHex {
    static func lowercaseHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ data: Data) -> String {
        lowercaseHex(Data(SHA256.hash(data: data)))
    }

    static func isLowercaseHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

enum ScreenETag {
    static func weakMatch(_ lhs: String, _ rhs: String) -> Bool {
        func opaque(_ tag: String) -> Substring {
            tag.hasPrefix("W/") ? tag.dropFirst(2) : Substring(tag)
        }
        return opaque(lhs) == opaque(rhs)
    }
}

enum ScreenGzipError: Error, Equatable {
    case invalidStream
    case outputLimitExceeded
    case trailingBytes
}

/// Bounded streaming RFC 1952 gzip decompressor built on `zlib` (`windowBits = 15 + 32`).
enum ScreenGzip {
    private static let chunkSize = 16 * 1024

    static func isGzip(_ data: Data) -> Bool {
        guard data.count >= 2 else { return false }
        let start = data.startIndex
        return data[start] == 0x1f && data[data.index(after: start)] == 0x8b
    }

    static func decompress(_ data: Data, maxOutputBytes: Int) throws -> Data {
        guard !data.isEmpty, maxOutputBytes >= 0, isGzip(data) else {
            throw ScreenGzipError.invalidStream
        }

        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw ScreenGzipError.invalidStream
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        let decompressError: ScreenGzipError? = data.withUnsafeBytes { rawInput -> ScreenGzipError? in
            guard let baseAddress = rawInput.bindMemory(to: Bytef.self).baseAddress else {
                return .invalidStream
            }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: baseAddress)
            stream.avail_in = uInt(rawInput.count)

            while true {
                let remainingBudget = maxOutputBytes - output.count
                if remainingBudget < 0 {
                    return .outputLimitExceeded
                }
                let status: Int32 = chunk.withUnsafeMutableBytes { rawChunk in
                    guard let outBase = rawChunk.bindMemory(to: Bytef.self).baseAddress else {
                        return Z_BUF_ERROR
                    }
                    stream.next_out = outBase
                    // Allow detecting even 1 extra byte beyond `maxOutputBytes`.
                    stream.avail_out = uInt(min(chunkSize, remainingBudget + 1))
                    return inflate(&stream, Z_NO_FLUSH)
                }

                let targetAvailOut = uInt(min(chunkSize, remainingBudget + 1))
                let produced = Int(targetAvailOut - stream.avail_out)
                if produced > 0 {
                    if output.count + produced > maxOutputBytes {
                        return .outputLimitExceeded
                    }
                    output.append(contentsOf: chunk.prefix(produced))
                }

                if status == Z_STREAM_END {
                    if stream.avail_in != 0 {
                        return .trailingBytes
                    }
                    return nil
                }
                if status != Z_OK {
                    return .invalidStream
                }
                if produced == 0 && stream.avail_in == 0 {
                    return .invalidStream
                }
            }
        }

        if let decompressError {
            throw decompressError
        }
        return output
    }
}

enum CanonicalJSONError: Error {
    case nonFiniteNumber
    case invalidEncoding
}

/// Deterministic JSON encoder with UTF-16/ASCII key sorting and unescaped forward slashes.
enum CanonicalJSON {
    static func encode(_ value: JSONValue) throws -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let flag):
            return flag ? "true" : "false"
        case .int(let number):
            return String(number)
        case .double(let number):
            guard number.isFinite else { throw CanonicalJSONError.nonFiniteNumber }
            let encoded = try JSONSerialization.data(withJSONObject: number, options: [.fragmentsAllowed])
            guard let string = String(data: encoded, encoding: .utf8) else {
                throw CanonicalJSONError.invalidEncoding
            }
            return string
        case .string(let text):
            return try encodeString(text)
        case .array(let items):
            return "[" + (try items.map(encode).joined(separator: ",")) + "]"
        case .object(let dict):
            let sortedKeys = dict.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
            let pairs = try sortedKeys.map { key -> String in
                guard let child = dict[key] else { throw CanonicalJSONError.invalidEncoding }
                return "\(try encodeString(key)):\(try encode(child))"
            }
            return "{" + pairs.joined(separator: ",") + "}"
        }
    }

    private static func encodeString(_ string: String) throws -> String {
        // Use JSONSerialization for RFC 8259 minimal escaping while avoiding `\/`.
        let encoded = try JSONSerialization.data(
            withJSONObject: string,
            options: [.fragmentsAllowed, .withoutEscapingSlashes]
        )
        guard let result = String(data: encoded, encoding: .utf8) else {
            throw CanonicalJSONError.invalidEncoding
        }
        return result
    }
}

/// Strict canonical base64 decoder.
func decodeStrictBase64(_ raw: String) -> Data? {
    guard !raw.isEmpty, raw.count % 4 == 0 else { return nil }
    guard raw.utf8.allSatisfy({ byte in
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
            || byte == 43 || byte == 47 || byte == 61
    }) else {
        return nil
    }
    guard let data = Data(base64Encoded: raw), data.base64EncodedString() == raw else {
        return nil
    }
    return data
}
