import Foundation

/// Cross-platform MurmurHash3 (`murmurhash3_x86_32`) implementation for deterministic placement bucketing.
@_spi(AppActorScreens)
public enum MurmurHash3 {
    public static let bucketModulo: UInt32 = 10_000

    public struct VariantWeight: Sendable, Equatable, Decodable {
        public let id: String
        public let weightBp: Int
        public let position: Int

        public init(id: String, weightBp: Int, position: Int) {
            self.id = id
            self.weightBp = weightBp
            self.position = position
        }
    }

    public static func hash32(_ input: String, seed: UInt32 = 0) -> UInt32 {
        let bytes = Array(input.utf8)
        let length = bytes.count
        let c1: UInt32 = 0xcc9e2d51
        let c2: UInt32 = 0x1b873593

        var h1 = seed
        let blockCount = length / 4

        for i in 0..<blockCount {
            let offset = i * 4
            var k1 = UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)

            k1 = k1 &* c1
            k1 = (k1 << 15) | (k1 >> 17)
            k1 = k1 &* c2

            h1 ^= k1
            h1 = (h1 << 13) | (h1 >> 19)
            h1 = h1 &* 5 &+ 0xe6546b64
        }

        let tailOffset = blockCount * 4
        var k1: UInt32 = 0
        switch length & 3 {
        case 3:
            k1 ^= UInt32(bytes[tailOffset + 2]) << 16
            fallthrough
        case 2:
            k1 ^= UInt32(bytes[tailOffset + 1]) << 8
            fallthrough
        case 1:
            k1 ^= UInt32(bytes[tailOffset])
            k1 = k1 &* c1
            k1 = (k1 << 15) | (k1 >> 17)
            k1 = k1 &* c2
            h1 ^= k1
        default:
            break
        }

        h1 ^= UInt32(truncatingIfNeeded: length)
        h1 ^= h1 >> 16
        h1 = h1 &* 0x85ebca6b
        h1 ^= h1 >> 13
        h1 = h1 &* 0xc2b2ae35
        h1 ^= h1 >> 16
        return h1
    }

    public static func bucket(installId: String, salt: String) -> Int {
        Int(hash32("\(installId):\(salt)") % bucketModulo)
    }

    public static func selectVariant(installId: String, salt: String, variants: [VariantWeight]) -> String? {
        guard !variants.isEmpty else { return nil }
        let sorted = variants.sorted {
            $0.position != $1.position ? $0.position < $1.position : $0.id < $1.id
        }
        let targetBucket = bucket(installId: installId, salt: salt)
        var cumulative = 0
        for variant in sorted {
            cumulative += variant.weightBp
            if targetBucket < cumulative {
                return variant.id
            }
        }
        return sorted.last?.id
    }
}
