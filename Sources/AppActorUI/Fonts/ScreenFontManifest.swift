import Foundation
import AppActorScreens

/// The server attaches these entries to the resolved flow. XML cannot supply a download URL.
struct ScreenFontAsset: Sendable, Hashable {
    let family: String
    let url: URL
    let sha256: String
    let bytes: Int
    let format: String
    let weight: Int
    let italic: Bool
    let range: ClosedRange<Int>

    static let maxBytes = 5 * 1024 * 1024
    private static let uuid = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
    private static let path = #"\Ahttps://storage\.appactor\.com/fonts/orgs/"# + uuid +
        "/projects/" + uuid + #"/[A-Za-z0-9_-]{32,64}\z"#

    init?(_ value: JSONValue) {
        guard let object = value.objectValue,
              let family = object["family"]?.stringValue, !family.isEmpty, family.utf8.count <= 256,
              family.trimmingCharacters(in: .whitespacesAndNewlines) == family,
              family.rangeOfCharacter(from: .controlCharacters) == nil,
              let raw = object["url"]?.stringValue, raw.utf8.count <= 256,
              raw.range(of: Self.path, options: .regularExpression) != nil,
              let url = URL(string: raw), url.absoluteString == raw,
              let hash = object["sha256"]?.stringValue, hash.utf8.count == 64,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let bytes = object["bytes"]?.intValue, (12...Self.maxBytes).contains(bytes),
              let format = object["format"]?.stringValue, format == "ttf" || format == "otf",
              let weight = object["weight"]?.intValue, (1...1000).contains(weight),
              let italic = object["italic"]?.boolValue else { return nil }
        if object["minWeight"] != nil || object["maxWeight"] != nil {
            guard let lower = object["minWeight"]?.intValue, let upper = object["maxWeight"]?.intValue,
                  lower >= 1, upper <= 1000, lower <= weight, weight <= upper else { return nil }
            range = lower...upper
        } else {
            range = weight...weight
        }
        self.family = family
        self.url = url
        self.sha256 = hash
        self.bytes = bytes
        self.format = format
        self.weight = weight
        self.italic = italic
    }

    static func used(in flow: ResolvedFlow) -> [Self] {
        guard flow.additionalFields["fonts"] != nil else { return [] }
        return ScreenMediaPreloader.extractFlowMedia(from: flow).fonts
    }

    static func referenced(in flow: ResolvedFlow, families: Set<String>) -> [Self] {
        guard let entries = flow.additionalFields["fonts"]?.arrayValue,
              !entries.isEmpty, entries.count <= 16 else { return [] }
        let assets = entries.compactMap(Self.init)
        guard let first = assets.first,
              assets.allSatisfy({ $0.url.deletingLastPathComponent() == first.url.deletingLastPathComponent() }),
              assets.reduce(0, { $0 + $1.bytes }) <= 20 * 1024 * 1024 else { return [] }
        var seen = Set<Self>()
        return assets.filter { families.contains($0.family) && seen.insert($0).inserted }
    }
}
