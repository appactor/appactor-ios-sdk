import Foundation

/// Reading direction for localized screen layouts.
public enum TextDirection: String, Codable, Sendable, Equatable {
    case ltr
    case rtl
}

/// Canonical language code paired with its reading direction.
public struct ResolvedLocale: Sendable, Equatable {
    public let language: String
    public let direction: TextDirection

    public init(language: String, direction: TextDirection) {
        self.language = language
        self.direction = direction
    }
}

/// Resolves device preferred locales against the supported 50-language table.
public enum ScreenLocaleResolver {
    public static let defaultLanguage = "en-US"

    /// Supported 50-language reading-direction table.
    /// Arabic (`ar`), Hebrew (`he`), and Urdu (`ur`) are `rtl`; all other 47 languages are `ltr`.
    public static let directionsByLanguage: [String: TextDirection] = [
        "ar": .rtl,
        "bn": .ltr,
        "ca": .ltr,
        "cs": .ltr,
        "da": .ltr,
        "de": .ltr,
        "el": .ltr,
        "en-AU": .ltr,
        "en-CA": .ltr,
        "en-GB": .ltr,
        "en-US": .ltr,
        "es-ES": .ltr,
        "es-MX": .ltr,
        "fi": .ltr,
        "fr-CA": .ltr,
        "fr-FR": .ltr,
        "gu": .ltr,
        "he": .rtl,
        "hi": .ltr,
        "hr": .ltr,
        "hu": .ltr,
        "id": .ltr,
        "it": .ltr,
        "ja": .ltr,
        "kn": .ltr,
        "ko": .ltr,
        "ml": .ltr,
        "mr": .ltr,
        "ms": .ltr,
        "nl": .ltr,
        "no": .ltr,
        "or": .ltr,
        "pa": .ltr,
        "pl": .ltr,
        "pt-BR": .ltr,
        "pt-PT": .ltr,
        "ro": .ltr,
        "ru": .ltr,
        "sk": .ltr,
        "sl": .ltr,
        "sv": .ltr,
        "ta": .ltr,
        "te": .ltr,
        "th": .ltr,
        "tr": .ltr,
        "uk": .ltr,
        "ur": .rtl,
        "vi": .ltr,
        "zh-Hans": .ltr,
        "zh-Hant": .ltr
    ]

    public static let supportedLanguages: Set<String> = Set(directionsByLanguage.keys)

    private static let exactLowercaseLookup: [String: String] = {
        var table: [String: String] = [:]
        table.reserveCapacity(directionsByLanguage.count)
        for code in directionsByLanguage.keys {
            table[code.lowercased()] = code
        }
        return table
    }()

    public static func direction(of language: String) -> TextDirection? {
        directionsByLanguage[language]
    }

    public static func isSupported(_ language: String) -> Bool {
        directionsByLanguage[language] != nil
    }

    /// Resolves ordered preferred locales against `availableLanguages`.
    /// Resolution order:
    /// 1. Exact canonical match (normalizing `_` -> `-`)
    /// 2. Bare/script/region canonical mapping (`de-AT -> de`, `nb-NO -> no`, `zh-CN`/`zh-SG -> zh-Hans`,
    ///    `zh-TW`/`zh-HK -> zh-Hant`, `en -> en-US`, `es -> es-ES`, `fr -> fr-FR`, `pt -> pt-BR`)
    /// 3. Strict fallback `"en-US"` (never an arbitrary `sourceLanguage`).
    public static func resolve(
        preferredLocales: [String],
        availableLanguages: Set<String>
    ) -> ResolvedLocale {
        for raw in preferredLocales {
            let candidates = canonicalCandidates(for: raw)
            for candidate in candidates where availableLanguages.contains(candidate) {
                return ResolvedLocale(
                    language: candidate,
                    direction: directionsByLanguage[candidate] ?? .ltr
                )
            }
        }
        return ResolvedLocale(
            language: defaultLanguage,
            direction: directionsByLanguage[defaultLanguage] ?? .ltr
        )
    }

    /// Maps a single locale tag to its canonical supported language code, or `"en-US"`.
    public static func resolve(_ locale: String) -> ResolvedLocale {
        resolve(preferredLocales: [locale], availableLanguages: supportedLanguages)
    }

    /// Returns candidate canonical language codes in strict priority order for one raw locale string.
    static func canonicalCandidates(for rawLocale: String) -> [String] {
        let normalized = rawLocale
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        guard !normalized.isEmpty else { return [] }

        let lowered = normalized.lowercased()
        if let exact = exactLowercaseLookup[lowered] {
            return [exact]
        }

        let parts = lowered.split(separator: "-", omittingEmptySubsequences: true).map(String.init)
        guard let primary = parts.first else { return [] }
        let rest = Array(parts.dropFirst())
        let script = rest.first(where: { $0.count == 4 })
        let region = rest.first(where: { $0.count == 2 || ($0.count == 3 && $0.allSatisfy(\.isNumber)) })

        if primary == "zh" {
            if script == "hant" || region == "tw" || region == "hk" || region == "mo" {
                return ["zh-Hant"]
            }
            if script == "hans" || region == "cn" || region == "sg" || rest.isEmpty {
                return ["zh-Hans"]
            }
            return ["zh-Hans"]
        }

        if primary == "nb" || primary == "nn" || primary == "no" {
            return ["no"]
        }

        if primary == "iw" {
            return ["he"]
        }
        if primary == "in" {
            return ["id"]
        }

        switch primary {
        case "en":
            if let region, let exact = exactLowercaseLookup["en-\(region)"] {
                return [exact]
            }
            return ["en-US"]
        case "es":
            if let region, let exact = exactLowercaseLookup["es-\(region)"] {
                return [exact]
            }
            return ["es-ES"]
        case "fr":
            if let region, let exact = exactLowercaseLookup["fr-\(region)"] {
                return [exact]
            }
            return ["fr-FR"]
        case "pt":
            if let region, let exact = exactLowercaseLookup["pt-\(region)"] {
                return [exact]
            }
            return ["pt-BR"]
        default:
            if let exact = exactLowercaseLookup[primary] {
                return [exact]
            }
            return []
        }
    }
}
