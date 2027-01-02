@preconcurrency import CoreText
import CryptoKit
import Foundation

/// Never register a remote font in the process. Two flows may use the same family
/// name for unrelated files, including a name already bundled by the host app.
struct ScreenFontFace: Sendable {
    let asset: ScreenFontAsset
    private let base: CTFont
    private let weights: ClosedRange<Double>?
    private static let weightAxis = NSNumber(value: 0x77676874) // wght

    init?(_ asset: ScreenFontAsset, data: Data) {
        guard data.count == asset.bytes,
              data.starts(with: asset.format == "otf" ? [79, 84, 84, 79] : [0, 1, 0, 0]),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == asset.sha256,
              let provider = CGDataProvider(data: data as CFData), let font = CGFont(provider),
              font.numberOfGlyphs > 0, font.unitsPerEm > 0 else { return nil }
        self.asset = asset
        let base = CTFontCreateWithGraphicsFont(font, 17, nil, nil)
        self.base = base
        weights = Self.weightRange(base)
    }

    static func weightRange(_ base: CTFont) -> ClosedRange<Double>? {
        if let axes = CTFontCopyVariationAxes(base) as? [[CFString: Any]],
           let axis = axes.first(where: { $0[kCTFontVariationAxisIdentifierKey] as? NSNumber == Self.weightAxis }),
           let min = axis[kCTFontVariationAxisMinimumValueKey] as? Double,
           let max = axis[kCTFontVariationAxisMaximumValueKey] as? Double,
           min.isFinite, max.isFinite, min < max {
            return min...max
        }
        return nil
    }

    func font(size: CGFloat, weight: Int) -> CTFont {
        guard let weights else { return CTFontCreateCopyWithAttributes(base, size, nil, nil) }
        return Self.variableFont(base, weights: weights, size: size, weight: weight)
    }

    static func variableFont(_ base: CTFont, weights: ClosedRange<Double>, size: CGFloat, weight: Int) -> CTFont {
        let value = min(weights.upperBound, max(weights.lowerBound, Double(weight)))
        let descriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontVariationAttribute: [Self.weightAxis: value]
        ] as CFDictionary)
        return CTFontCreateCopyWithAttributes(base, size, nil, descriptor)
    }
}

struct ScreenFontSet: Sendable {
    let assets: [ScreenFontAsset]
    var faces: [ScreenFontFace] = []
    static let empty = Self(assets: [])

    func contains(_ family: String) -> Bool { assets.contains { $0.family == family } }

    func match(_ family: String, weight: Int, italic: Bool) -> ScreenFontFace? {
        // A missing download must not change which face this text asks for.
        let request = ScreenFontRequest(family: family, weight: weight, italic: italic)
        guard let expected = request.best(in: assets) else { return nil }
        return faces.first { $0.asset == expected }
    }
}

/// Use the same style and weight selection for preload and rendering.
struct ScreenFontRequest: Hashable, Sendable {
    let family: String
    let weight: Int
    let italic: Bool

    init(family: String, weight: Int, italic: Bool) {
        self.family = family
        self.weight = min(1000, max(1, weight))
        self.italic = italic
    }

    func best(in candidates: [ScreenFontAsset]) -> ScreenFontAsset? {
        candidates.filter { $0.family == family }.min { rank($0) < rank($1) }
    }

    // Match CSS font selection in the Dashboard, independent of download order.
    private func rank(_ asset: ScreenFontAsset) -> (Int, Int, Int, String) {
        let range = asset.range
        let style = asset.italic == italic ? 0 : 1
        let value = min(range.upperBound, max(range.lowerBound, weight))
        let group: Int
        if weight < 400 {
            group = value <= weight ? 0 : 1
        } else if weight > 500 {
            group = value >= weight ? 0 : 1
        } else {
            group = value < weight ? 1 : (value <= 500 ? 0 : 2)
        }
        return (style, group, abs(value - weight), asset.sha256)
    }
}
