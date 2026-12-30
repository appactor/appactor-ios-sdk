import Foundation
import CryptoKit

@_spi(AppActorScreens)
public enum PublicCatalog {
    public static let prefix = "/v1/public/catalog/"

    public static func hash(_ bytes: Data) -> String {
        Data(SHA256.hash(data: bytes)).lowercaseHexString
    }

    public static func query(appVersion: String?, country: String?) -> String? {
        var fields: [String] = []
        // Trim standard whitespace including BOM while preserving U+0085.
        let whitespace = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\u{feff}"))
            .subtracting(CharacterSet(charactersIn: "\u{85}"))
        if let version = appVersion?.trimmingCharacters(in: whitespace),
           version.utf16.count <= 64,
           version.range(of: #"^[vV]?[0-9]+(?:\.[0-9]+)*"#, options: .regularExpression) != nil {
            fields.append("app_version=" + formEncode(version))
        }
        if let country = country.flatMap(validCountry) {
            fields.append("country=" + country)
        }
        return fields.isEmpty ? nil : fields.joined(separator: "&")
    }

    public static func validCountry(_ value: String) -> String? {
        guard value.utf8.count == 2,
              value.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        return value.uppercased()
    }

    private static func formEncode(_ value: String) -> String {
        value.utf8.map { byte in
            switch byte {
            case 48...57, 65...90, 97...122, 45, 95, 46, 42: return String(UnicodeScalar(byte))
            case 32: return "+"
            default: return String(format: "%%%02X", byte)
            }
        }.joined()
    }
}

/// The digest covers the exact wire bytes, never the re-encoded model on disk.
struct ResponseMetadata: Codable, Sendable {
    var bodySha256: String?
    var requiresUserContext: Bool?
    var pollTTL: TimeInterval?

    static func catalog(_ http: HTTPURLResponse, body: Data) -> Self {
        Self(bodySha256: http.statusCode == 200 ? PublicCatalog.hash(body) : nil)
    }

    static func customer(_ http: HTTPURLResponse, body: Data) -> Self {
        var seconds = http.value(forHTTPHeaderField: "X-AppActor-Customer-Poll-Ttl").flatMap(Double.init)
        if seconds == nil, let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            let customer = (root["customer"] ?? root["data"]) as? [String: Any]
            seconds = root["recommendedRefreshSeconds"] as? Double ?? customer?["recommendedRefreshSeconds"] as? Double
        }
        return Self(pollTTL: seconds.flatMap { $0.isFinite ? min(86400, max(300, $0)) : nil })
    }
}
