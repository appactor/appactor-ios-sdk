import CryptoKit
import Foundation
@_spi(AppActorScreens) import AppActor

/// Decoded and verified Tier 2 offline fallback pack envelope (`formatVersion == 2`).
public struct VerifiedOfflinePack: Sendable, Equatable {
    public let appId: String
    public let environment: ScreenEnvironment
    public let screenRowId: String
    public let screenKey: String
    public let buildId: String
    public let revisionId: String
    public let revisionNumber: Int
    public let schemaVersion: String
    public let compilerVersion: String
    public let compilerDigest: String
    public let minSdkVersion: String
    public let capabilities: [String]
    public let sourceLanguage: String
    public let languages: [String]
    public let issuedAt: Date
    public let refreshAfter: Date
    public let expiresAt: Date
    public let keyId: String
    public let totalBytes: Int
    public let needsRefresh: Bool
    public let resolvedLocale: ResolvedLocale
    public let jsonData: Data
    public let jsonSha256: String
}

/// Reason an embedded offline fallback pack failed verification.
public enum OfflinePackVerificationError: Error, Sendable, Equatable {
    case tooLarge
    case invalidDomain
    case invalidEnvelope(String)
    case unknownKey(String)
    case keyIdMismatch
    case invalidSignature
    case scopeMismatch
    case unsupportedCompatibility(String)
    case invalidPack(String)
    case revisionBlocked
    case expired
}

/// Strict verifier for Ed25519 v2 embedded offline fallback packs (`<= 100 KiB`).
public enum OfflinePackV2Verifier {
    public static let formatVersion = 2
    public static let signatureDomain = "appactor-offline-pack-v2"
    public static let maxEnvelopeBytes = 102_400
    public static let expiredBehavior = "fallback_disabled"

    private static let envelopeKeys: Set<String> = ["formatVersion", "signatureDomain", "payload", "signature"]
    private static let signatureKeys: Set<String> = ["version", "domain", "algorithm", "keyId", "value"]
    private static let payloadKeys: Set<String> = [
        "appId", "environment", "screenRowId", "screenKey", "buildId", "revisionId", "revisionNumber",
        "schemaVersion", "compilerVersion", "compilerDigest", "minSdkVersion", "capabilities",
        "sourceLanguage", "languages", "issuedAt", "refreshAfter", "expiresAt", "expiredBehavior", "packs"
    ]
    private static let blobKeys: Set<String> = [
        "encoding", "jsonSha256", "gzipSha256", "jsonBytes", "gzipBytes", "dataBase64"
    ]

    /// Verifies raw UTF-8 JSON bytes of a v2 offline pack envelope.
    ///
    /// Language selection uses `ScreenLocaleResolver` against the embedded pack languages,
    /// falling back to `"en-US"` when present, and only falling back to `payload.sourceLanguage`
    /// if `"en-US"` was explicitly omitted when the single-language offline pack was minted.
    public static func verify(
        data: Data,
        expectedAppId: String,
        expectedEnvironment: ScreenEnvironment,
        preferredLocales: [String],
        blockedRevisionIds: Set<String> = [],
        keyring: [String: Curve25519.Signing.PublicKey]? = nil,
        currentSdkVersion: String = AppActor.sdkVersion,
        supportedCapabilities: Set<String>? = nil,
        now: TimeInterval? = nil
    ) -> Result<VerifiedOfflinePack, OfflinePackVerificationError> {
        let effectiveKeyring = keyring ?? ResponseSignatureVerifier.v1Keyring
        let effectiveCapabilities = supportedCapabilities ?? ScreenCompatibilityValidator.defaultSupportedCapabilities
        let effectiveNow = now ?? AppActorClock.calibratedTimestamp()
        guard expectedEnvironment.supportsCatalogManifest else {
            return .failure(.scopeMismatch)
        }
        guard data.count <= maxEnvelopeBytes else {
            return .failure(.tooLarge)
        }

        let rootValue: JSONValue
        do {
            rootValue = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            return .failure(.invalidEnvelope("Envelope is not valid JSON."))
        }

        guard case .object(let root) = rootValue else {
            return .failure(.invalidEnvelope("Envelope root must be a JSON object."))
        }

        guard let rawDomain = root["signatureDomain"]?.stringValue,
              rawDomain == signatureDomain else {
            return .failure(.invalidDomain)
        }
        guard case .object(let sigObject) = root["signature"],
              let sigDomain = sigObject["domain"]?.stringValue,
              sigDomain == signatureDomain else {
            return .failure(.invalidDomain)
        }

        guard Set(root.keys) == envelopeKeys,
              Set(sigObject.keys) == signatureKeys,
              intValue(root["formatVersion"]) == formatVersion,
              intValue(sigObject["version"]) == formatVersion,
              sigObject["algorithm"]?.stringValue == "ed25519",
              let keyId = sigObject["keyId"]?.stringValue,
              ScreenHex.isLowercaseHex(keyId, count: 16),
              let sigBase64 = sigObject["value"]?.stringValue,
              let sigBytes = decodeStrictBase64(sigBase64),
              sigBytes.count == 64,
              let payloadValue = root["payload"],
              case .object(let payloadDict) = payloadValue else {
            return .failure(.invalidEnvelope("Envelope or signature schema validation failed."))
        }

        guard let publicKey = effectiveKeyring[keyId] else {
            return .failure(.unknownKey(keyId))
        }
        guard ResponseSignatureVerifier.keyId(for: publicKey) == keyId else {
            return .failure(.keyIdMismatch)
        }

        let canonicalPayload: String
        do {
            canonicalPayload = try CanonicalJSON.encode(payloadValue)
        } catch {
            return .failure(.invalidEnvelope("Payload cannot be canonically encoded."))
        }
        let payloadDigest = ScreenHex.sha256Hex(Data(canonicalPayload.utf8))
        let signedMessage = "\(signatureDomain)\n\(payloadDigest)"
        let sigResult = ResponseSignatureVerifier.verifyEd25519Signature(
            sigBytes,
            for: Data(signedMessage.utf8),
            keyId: keyId,
            keyring: effectiveKeyring,
            fallbackKey: nil
        )
        guard sigResult == .success else {
            return .failure(.invalidSignature)
        }

        guard Set(payloadDict.keys) == payloadKeys else {
            return .failure(.invalidEnvelope("Payload contains missing or unexpected fields."))
        }

        guard let appId = payloadDict["appId"]?.stringValue,
              isUUID(appId),
              let envRaw = payloadDict["environment"]?.stringValue,
              let env = ScreenEnvironment(rawValue: envRaw),
              env.supportsCatalogManifest,
              let screenRowId = payloadDict["screenRowId"]?.stringValue,
              isUUID(screenRowId),
              let screenKey = payloadDict["screenKey"]?.stringValue,
              !screenKey.isEmpty,
              let buildId = payloadDict["buildId"]?.stringValue,
              isUUID(buildId),
              let revisionId = payloadDict["revisionId"]?.stringValue,
              isUUID(revisionId),
              let revisionNumber = intValue(payloadDict["revisionNumber"]),
              revisionNumber > 0,
              let schemaVersion = payloadDict["schemaVersion"]?.stringValue,
              !schemaVersion.isEmpty,
              let compilerVersion = payloadDict["compilerVersion"]?.stringValue,
              !compilerVersion.isEmpty,
              let compilerDigest = payloadDict["compilerDigest"]?.stringValue,
              ScreenHex.isLowercaseHex(compilerDigest, count: 64),
              let minSdkVersion = payloadDict["minSdkVersion"]?.stringValue,
              !minSdkVersion.isEmpty,
              let capabilities = payloadDict["capabilities"]?.stringArrayValue,
              let sourceLanguage = payloadDict["sourceLanguage"]?.stringValue,
              !sourceLanguage.isEmpty, sourceLanguage.count <= 32,
              let languages = payloadDict["languages"]?.stringArrayValue,
              !languages.isEmpty, languages.allSatisfy({ !$0.isEmpty && $0.count <= 32 }),
              let issuedAtRaw = payloadDict["issuedAt"]?.stringValue,
              let refreshAfterRaw = payloadDict["refreshAfter"]?.stringValue,
              let expiresAtRaw = payloadDict["expiresAt"]?.stringValue,
              let behavior = payloadDict["expiredBehavior"]?.stringValue,
              behavior == expiredBehavior,
              let packsDict = payloadDict["packs"]?.objectValue else {
            return .failure(.invalidEnvelope("Payload failed field validation."))
        }

        guard let issuedAt = parseISO8601(issuedAtRaw),
              let refreshAfter = parseISO8601(refreshAfterRaw),
              let expiresAt = parseISO8601(expiresAtRaw),
              issuedAt < refreshAfter,
              refreshAfter <= expiresAt else {
            return .failure(.invalidEnvelope("Invalid offline pack timestamp ordering."))
        }

        let uniqueLanguages = Set(languages)
        guard uniqueLanguages.count == languages.count,
              uniqueLanguages == Set(packsDict.keys) else {
            return .failure(.invalidEnvelope("Languages must be unique and match embedded packs."))
        }

        guard appId.lowercased() == expectedAppId.lowercased(),
              env == expectedEnvironment else {
            return .failure(.scopeMismatch)
        }

        guard ScreenCompatibilityValidator.isMinSdkVersionSatisfied(
            minSdkVersion: minSdkVersion,
            currentSdkVersion: currentSdkVersion
        ) else {
            return .failure(.unsupportedCompatibility("Requires SDK >= \(minSdkVersion)."))
        }
        guard ScreenCompatibilityValidator.areCapabilitiesSupported(capabilities, supported: effectiveCapabilities) else {
            return .failure(.unsupportedCompatibility("Contains unsupported capabilities."))
        }

        // Verify all embedded language blobs before selecting one so tampered unused entries fail closed.
        var verifiedJSONByLanguage: [String: (data: Data, sha256: String)] = [:]
        verifiedJSONByLanguage.reserveCapacity(languages.count)

        for language in languages {
            guard let blobDict = packsDict[language]?.objectValue,
                  Set(blobDict.keys) == blobKeys,
                  blobDict["encoding"]?.stringValue == "gzip+base64",
                  let jsonSha256 = blobDict["jsonSha256"]?.stringValue,
                  ScreenHex.isLowercaseHex(jsonSha256, count: 64),
                  let gzipSha256 = blobDict["gzipSha256"]?.stringValue,
                  ScreenHex.isLowercaseHex(gzipSha256, count: 64),
                  let jsonBytes = intValue(blobDict["jsonBytes"]),
                  jsonBytes > 0, jsonBytes <= ScreenCompatibilityValidator.maxPackJSONBytes,
                  let gzipBytes = intValue(blobDict["gzipBytes"]),
                  gzipBytes > 0, gzipBytes <= maxEnvelopeBytes,
                  let dataBase64 = blobDict["dataBase64"]?.stringValue,
                  let rawGzip = decodeStrictBase64(dataBase64) else {
                return .failure(.invalidPack("Embedded pack blob invalid for \"\(language)\"."))
            }

            let jsonData: Data
            do {
                jsonData = try ScreenCompatibilityValidator.verifyGzippedPackBytes(
                    rawGzip,
                    expectedGzipBytes: gzipBytes,
                    expectedGzipSha256: gzipSha256,
                    expectedJSONBytes: jsonBytes,
                    expectedJSONSha256: jsonSha256,
                    maxGzipLimit: maxEnvelopeBytes
                )
            } catch {
                return .failure(.invalidPack("Pack integrity check failed for \"\(language)\": \(error)"))
            }
            verifiedJSONByLanguage[language] = (jsonData, jsonSha256)
        }

        let revisionLower = revisionId.lowercased()
        if blockedRevisionIds.contains(where: { $0.lowercased() == revisionLower }) {
            return .failure(.revisionBlocked)
        }

        // Strict `<`: at `now == expiresAt` the embedded fallback is disabled.
        guard effectiveNow < expiresAt.timeIntervalSince1970 else {
            return .failure(.expired)
        }

        let resolvedCandidate = ScreenLocaleResolver.resolve(
            preferredLocales: preferredLocales,
            availableLanguages: uniqueLanguages
        )
        let selectedLanguage: String
        if uniqueLanguages.contains(resolvedCandidate.language) {
            selectedLanguage = resolvedCandidate.language
        } else if uniqueLanguages.contains(ScreenLocaleResolver.defaultLanguage) {
            selectedLanguage = ScreenLocaleResolver.defaultLanguage
        } else {
            // Only reached when a single-language offline pack explicitly omitted "en-US".
            selectedLanguage = sourceLanguage
        }
        guard let selected = verifiedJSONByLanguage[selectedLanguage] else {
            return .failure(.invalidPack("Selected language \"\(selectedLanguage)\" missing from verified blobs."))
        }
        let resolvedLocale = ResolvedLocale(
            language: selectedLanguage,
            direction: ScreenLocaleResolver.direction(of: selectedLanguage) ?? .ltr
        )

        return .success(
            VerifiedOfflinePack(
                appId: appId,
                environment: env,
                screenRowId: screenRowId,
                screenKey: screenKey,
                buildId: buildId,
                revisionId: revisionId,
                revisionNumber: revisionNumber,
                schemaVersion: schemaVersion,
                compilerVersion: compilerVersion,
                compilerDigest: compilerDigest,
                minSdkVersion: minSdkVersion,
                capabilities: capabilities,
                sourceLanguage: sourceLanguage,
                languages: languages,
                issuedAt: issuedAt,
                refreshAfter: refreshAfter,
                expiresAt: expiresAt,
                keyId: keyId,
                totalBytes: data.count,
                needsRefresh: effectiveNow >= refreshAfter.timeIntervalSince1970,
                resolvedLocale: resolvedLocale,
                jsonData: selected.data,
                jsonSha256: selected.sha256
            )
        )
    }

    private static func intValue(_ value: JSONValue?) -> Int? {
        guard case .int(let intVal) = value else { return nil }
        return Int(exactly: intVal)
    }

    private static func isUUID(_ value: String) -> Bool {
        UUID(uuidString: value) != nil
    }

    static func parseISO8601(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }
}
