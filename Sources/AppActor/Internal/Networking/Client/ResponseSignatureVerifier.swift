import Foundation
import CryptoKit

// MARK: - Response Signature Verification (Ed25519)

/// Verifies Ed25519 signatures (v1 direct and v2 chained) on API responses.
@_spi(AppActorScreens)
public enum ResponseSignatureVerifier {

	// MARK: - Pinned Keys

	/// v1: Direct signing public key (base64, 32 bytes).
	static let v1PublicKeyBase64 = "ucf5p+d5KfS0hZDKe/GFsDMumPpJtwdDHQFB9ymfMlA="

	/// v2: Root public key for intermediate key chain (base64, 32 bytes).
	static let rootPublicKeyBase64 = "T7+gp+5ABLXlyTpnrWWVanJJcpuijExFBn5n/Ek/I1Q="

	/// ASN.1 DER SubjectPublicKeyInfo prefix for raw 32-byte Ed25519 keys (RFC 8410).
	static let spkiPrefix: [UInt8] = [0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00]

	/// Parsed v1 public key (cached).
	public static let v1PublicKey: Curve25519.Signing.PublicKey? = {
		guard let data = Data(base64Encoded: v1PublicKeyBase64) else { return nil }
		return try? Curve25519.Signing.PublicKey(rawRepresentation: data)
	}()

	/// Pinned v1 keyring keyed by `keyId(for:)` (first 16 lowercase hex chars of SHA-256 over SPKI DER).
	public static let v1Keyring: [String: Curve25519.Signing.PublicKey] = {
		guard let v1PublicKey else { return [:] }
		return [keyId(for: v1PublicKey): v1PublicKey]
	}()

	/// Computes the Ed25519 key identifier (first 16 lowercase hex chars of SHA-256 over SPKI DER).
	public static func keyId(for publicKey: Curve25519.Signing.PublicKey) -> String {
		var spki = Data(spkiPrefix)
		spki.append(publicKey.rawRepresentation)
		return String(Data(SHA256.hash(data: spki)).lowercaseHexString.prefix(16))
	}

	private static func isValidKeyId(_ value: String) -> Bool {
		value.utf8.count == 16 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
	}

	/// Parsed root public key for v2 (cached).
	public static let rootPublicKey: Curve25519.Signing.PublicKey? = {
		guard let data = Data(base64Encoded: rootPublicKeyBase64) else { return nil }
		return try? Curve25519.Signing.PublicKey(rawRepresentation: data)
	}()

	/// Maximum allowed timestamp drift in seconds.
	static let maxTimestampDrift: TimeInterval = 300

	/// v2 cert prefix used in root certification.
	static let certPrefix = "appactor-cert-v1"

	/// v2 blob sizes.
	static let v2BlobSize = 180
	static let v1SignatureSize = 64
	static let certHeaderSize = 52

	// MARK: - Result

	public enum VerificationResult {
		case success
		/// The response is marked as signed (nonce echo or salt header) but the signature or its
		/// timestamp is missing — possible MITM header strip.
		case signatureMissing
		/// The response carries no signature (no nonce echo, no salt header).
		/// `AppActorPaymentClient` rejects it when signatures are required.
		case unsigned
		case signatureInvalid
		case timestampOutOfRange
		case nonceMismatch
		case publicKeyUnavailable
		/// v2: Intermediate key's root certification is invalid.
		case intermediateCertInvalid
		/// v2: Intermediate key has expired.
		case intermediateKeyExpired
	}

	// MARK: - Verify (production — uses pinned keys and system clock)

	static func verify(
		response: HTTPURLResponse,
		body: Data,
		sentNonce: String?,
		apiKey: String,
		requestPath: String,
		method: String,
		requestBody: Data?
	) -> VerificationResult {
		verify(
			response: response,
			body: body,
			sentNonce: sentNonce,
			apiKey: apiKey,
			requestPath: requestPath,
			method: method,
			requestBody: requestBody,
			v1Key: v1PublicKey,
			rootKey: rootPublicKey,
			now: AppActorClock.calibratedTimestamp()
		)
	}

	/// Verifies a server response using the calibrated clock, and if a nonce-bound response fails
	/// purely due to local clock skew, verifies against the server timestamp and calibrates
	/// `AppActorClock` within safety bounds.
	public static func verifyWithClockCalibration(
		response: HTTPURLResponse,
		body: Data,
		sentNonce: String?,
		apiKey: String,
		requestPath: String,
		method: String = "GET",
		requestBody: Data? = nil,
		sentETag: String? = nil,
		cachedBodySha256: String? = nil,
		v1Key: Curve25519.Signing.PublicKey? = v1PublicKey,
		rootKey: Curve25519.Signing.PublicKey? = rootPublicKey,
		keyring: [String: Curve25519.Signing.PublicKey] = v1Keyring,
		deviceNow: () -> TimeInterval = { Date().timeIntervalSince1970 },
		uptimeProvider: () -> TimeInterval = { AppActorClock.monotonicSeconds() }
	) -> VerificationResult {
		let currentDeviceNow = deviceNow()
		let currentUptime = uptimeProvider()
		let calibratedNow = AppActorClock.calibratedTimestamp(deviceNow: currentDeviceNow, uptime: currentUptime)
		let initialResult = verify(
			response: response,
			body: body,
			sentNonce: sentNonce,
			apiKey: apiKey,
			requestPath: requestPath,
			method: method,
			requestBody: requestBody,
			v1Key: v1Key,
			rootKey: rootKey,
			keyring: keyring,
			sentETag: sentETag,
			cachedBodySha256: cachedBodySha256,
			now: calibratedNow
		)

		if isCatalog(response) {
			return initialResult
		}

		guard let sentNonce,
		      let sigTimestampStr = response.value(forHTTPHeaderField: "X-AppActor-Signature-Timestamp"),
		      let sigTimestamp = TimeInterval(sigTimestampStr),
		      sigTimestamp.isFinite else {
			return initialResult
		}

		switch initialResult {
		case .success:
			if !AppActorClock.hasCalibrated() || abs(sigTimestamp - calibratedNow) > 15 {
				AppActorClock.calibrate(serverTimestamp: sigTimestamp, deviceNow: currentDeviceNow, uptime: currentUptime)
			}
			return .success

		case .timestampOutOfRange, .intermediateCertInvalid, .intermediateKeyExpired:
			guard sigTimestamp >= AppActorClock.minimumPlausibleTimestamp,
			      sigTimestamp <= AppActorClock.maximumPlausibleTimestamp,
			      abs(sigTimestamp - currentDeviceNow) <= AppActorClock.maxOffsetMagnitude else {
				return initialResult
			}
			let calibratedResult = verify(
				response: response,
				body: body,
				sentNonce: sentNonce,
				apiKey: apiKey,
				requestPath: requestPath,
				method: method,
				requestBody: requestBody,
				v1Key: v1Key,
				rootKey: rootKey,
				keyring: keyring,
				now: sigTimestamp
			)
			guard calibratedResult == .success else {
				return initialResult
			}
			AppActorClock.calibrate(serverTimestamp: sigTimestamp, deviceNow: currentDeviceNow, uptime: currentUptime)
			return .success

		default:
			return initialResult
		}
	}

	// MARK: - Verify (test-injectable — accepts custom keys and time)

	/// Test-injectable overload; production `verify()` delegates here.
	static func verify(
		response: HTTPURLResponse,
		body: Data,
		sentNonce: String?,
		apiKey: String,
		requestPath: String,
		method: String = "GET",
		requestBody: Data? = nil,
		v1Key: Curve25519.Signing.PublicKey?,
		rootKey: Curve25519.Signing.PublicKey?,
		keyring: [String: Curve25519.Signing.PublicKey] = v1Keyring,
		sentETag: String? = nil,
		cachedBodySha256: String? = nil,
		now: TimeInterval
	) -> VerificationResult {
		if isCatalog(response) {
			guard sentNonce == nil, method == "GET", requestPath.hasPrefix(PublicCatalog.prefix) else {
				return .signatureInvalid
			}
			return verifyCatalog(response, body: body, apiKey: apiKey, target: requestPath,
			                     sentETag: sentETag, digest: cachedBodySha256,
			                     key: v1Key, keyring: keyring, now: now)
		}

		// ── Route 1: Nonce-based verification, bound to the request ──
		if let sentNonce {
			let echoedNonce = response.value(forHTTPHeaderField: "X-AppActor-Request-Nonce")

			guard let echoedNonce else {
				return .unsigned
			}

			guard let signatureBase64 = response.value(forHTTPHeaderField: "X-AppActor-Signature") else {
				return .signatureMissing
			}

			guard let timestampStr = response.value(forHTTPHeaderField: "X-AppActor-Signature-Timestamp"),
			      let timestamp = TimeInterval(timestampStr),
			      timestamp.isFinite else {
				return .signatureMissing
			}

			if echoedNonce != sentNonce {
				return .nonceMismatch
			}

			if abs(now - timestamp) > maxTimestampDrift {
				return .timestampOutOfRange
			}

			guard let signatureData = Data(base64Encoded: signatureBase64) else {
				return .signatureInvalid
			}

			// Bind verification to status code, API key, and request metadata.
			let binding = requestBinding(method: method, target: requestPath, body: requestBody)
			guard let payloadData = signedPayload(
				header: "\(sentNonce)\n\(timestampStr)\n\(response.statusCode)\n\(apiKey)\n\(binding)\n",
				statusCode: response.statusCode,
				body: body
			) else {
				return .signatureInvalid
			}

			return verifySignature(signatureData, payloadData: payloadData, v1Key: v1Key, rootKey: rootKey, now: now)
		}

		// ── Route 2: Salt-based verification (CDN-cacheable) ──
		guard let saltBase64 = response.value(forHTTPHeaderField: "X-AppActor-Signature-Salt") else {
			return .unsigned
		}

		guard let signatureBase64 = response.value(forHTTPHeaderField: "X-AppActor-Signature") else {
			return .signatureMissing
		}

		guard let timestampStr = response.value(forHTTPHeaderField: "X-AppActor-Signature-Timestamp"),
		      let timestamp = TimeInterval(timestampStr),
		      timestamp.isFinite else {
			return .signatureMissing
		}

		if abs(now - timestamp) > maxTimestampDrift {
			return .timestampOutOfRange
		}

		guard let signatureData = Data(base64Encoded: signatureBase64) else {
			return .signatureInvalid
		}

		let eTag = response.value(forHTTPHeaderField: "ETag") ?? ""
		guard let payloadData = signedPayload(
			header: "\(saltBase64)\n\(apiKey)\n\(requestPath)\n\(timestampStr)\n\(eTag)\n", statusCode: response.statusCode, body: body
		) else {
			return .signatureInvalid
		}

		return verifySignature(signatureData, payloadData: payloadData, v1Key: v1Key, rootKey: rootKey, now: now)
	}

	private static func isCatalog(_ response: HTTPURLResponse) -> Bool {
		response.value(forHTTPHeaderField: "X-AppActor-Signature-Mode")?.lowercased() == "catalog-v1"
	}

	public static func verifyCatalog(
		_ response: HTTPURLResponse,
		body: Data,
		apiKey: String,
		target: String,
		sentETag: String?,
		digest: String?,
		key: Curve25519.Signing.PublicKey? = v1PublicKey,
		keyring: [String: Curve25519.Signing.PublicKey] = v1Keyring,
		now: TimeInterval
	) -> VerificationResult {
		let header = response.value(forHTTPHeaderField:)
		guard let signature = header("X-AppActor-Signature"),
		      let signed = header("X-AppActor-Signature-Timestamp"),
		      let expires = header("X-AppActor-Signature-Expires"),
		      let sha = header("X-AppActor-Body-SHA256"),
		      let tag = header("ETag") else { return .signatureMissing }
		guard let bytes = Data(base64Encoded: signature), bytes.count == v1SignatureSize,
		      let start = TimeInterval(signed), let end = TimeInterval(expires),
		      start.isFinite, end.isFinite, end > start, end - start <= 86400,
		      sha.utf8.count == 64, sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
		else { return .signatureInvalid }

		guard AppActorETagManager.weakETagsMatch(tag, "\"\(sha)\"") else { return .signatureInvalid }
		switch response.statusCode {
		case 200:
			guard PublicCatalog.hash(body) == sha else { return .signatureInvalid }
		case 304:
			guard body.isEmpty, let sentETag, AppActorETagManager.weakETagsMatch(tag, sentETag),
			      sha == digest else { return .signatureInvalid }
		default: return .signatureInvalid
		}
		guard start <= now + maxTimestampDrift, now < end else { return .timestampOutOfRange }
		let payload = ["catalog-v1", PublicCatalog.hash(Data(apiKey.utf8)), target, tag, signed, expires, sha]
			.joined(separator: "\n")
		return verifyEd25519Signature(
			bytes,
			for: Data(payload.utf8),
			keyId: header("X-AppActor-Key-Id"),
			keyring: keyring,
			fallbackKey: key
		)
	}

	/// Verifies a raw 64-byte Ed25519 signature against `keyring` when `keyId` is present
	/// (failing closed on malformed or unknown IDs without falling back). When `keyId` is
	/// `nil`, verifies against `fallbackKey` (defaults to the pinned v1 key).
	public static func verifyEd25519Signature(
		_ signature: Data,
		for payload: Data,
		keyId: String?,
		keyring: [String: Curve25519.Signing.PublicKey] = v1Keyring,
		fallbackKey: Curve25519.Signing.PublicKey? = v1PublicKey
	) -> VerificationResult {
		guard signature.count == v1SignatureSize else {
			return .signatureInvalid
		}
		guard let rawKeyId = keyId else {
			return verifyV1(signature: signature, payloadData: payload, v1Key: fallbackKey)
		}
		guard isValidKeyId(rawKeyId), let pinnedKey = keyring[rawKeyId] else {
			return .signatureInvalid
		}
		return pinnedKey.isValidSignature(signature, for: payload) ? .success : .signatureInvalid
	}

	/// Combines the signature header with the raw response body; returns `nil` if 304/body presence disagrees.
	private static func signedPayload(header: String, statusCode: Int, body: Data) -> Data? {
		guard (statusCode == 304) == body.isEmpty else { return nil }
		return Data(header.utf8) + body
	}

	/// Routes signature verification to v1 or v2 based on blob size.
	private static func verifySignature(
		_ signatureData: Data,
		payloadData: Data,
		v1Key: Curve25519.Signing.PublicKey?,
		rootKey: Curve25519.Signing.PublicKey?,
		now: TimeInterval
	) -> VerificationResult {
		if signatureData.count == v2BlobSize {
			return verifyV2(blob: signatureData, payloadData: payloadData, rootKey: rootKey, now: now)
		} else if signatureData.count == v1SignatureSize {
			return verifyV1(signature: signatureData, payloadData: payloadData, v1Key: v1Key)
		} else {
			return .signatureInvalid
		}
	}

	// MARK: - v1 Direct Verification

	private static func verifyV1(
		signature: Data,
		payloadData: Data,
		v1Key: Curve25519.Signing.PublicKey?
	) -> VerificationResult {
		guard let key = v1Key else {
			return .publicKeyUnavailable
		}
		return key.isValidSignature(signature, for: payloadData) ? .success : .signatureInvalid
	}

	// MARK: - v2 Intermediate Chain Verification

	private static func verifyV2(
		blob: Data,
		payloadData: Data,
		rootKey: Curve25519.Signing.PublicKey?,
		now: TimeInterval
	) -> VerificationResult {
		guard let rootKey else {
			return .publicKeyUnavailable
		}

		// Parse blob fields — use startIndex-relative offsets for safety
		let base = blob.startIndex
		let certHeader = blob[base..<base.advanced(by: certHeaderSize)]   // [0..51]
		let rootCertSig = blob[base.advanced(by: 52)..<base.advanced(by: 116)]  // [52..115]
		let payloadSig = blob[base.advanced(by: 116)..<base.advanced(by: 180)]  // [116..179]

		// Verify version and flags
		guard certHeader[certHeader.startIndex] == 0x02 else {
			return .signatureInvalid
		}
		// Reject unknown flags — fail closed for forward compatibility
		guard certHeader[certHeader.startIndex.advanced(by: 1)] == 0x00 else {
			return .signatureInvalid
		}

		// Extract issuedAt (uint64 BE at offset 4) and expiresAt (offset 12)
		let issuedAt = readUInt64BE(certHeader, offset: 4)
		let expiresAt = readUInt64BE(certHeader, offset: 12)

		// Check intermediate key validity window
		let nowUInt = UInt64(max(0, now))
		if nowUInt < issuedAt {
			return .intermediateCertInvalid
		}
		if nowUInt >= expiresAt {
			return .intermediateKeyExpired
		}

		// Verify root certification: rootPublicKey.verify("appactor-cert-v1" + certHeader)
		var certPayload = Data(certPrefix.utf8)
		certPayload.append(certHeader)

		guard rootKey.isValidSignature(rootCertSig, for: certPayload) else {
			return .intermediateCertInvalid
		}

		// Extract intermediate public key (32 bytes at offset 20 within certHeader)
		let pubStart = certHeader.startIndex.advanced(by: 20)
		let intermediatePubRaw = certHeader[pubStart..<pubStart.advanced(by: 32)]
		guard let intermediateKey = try? Curve25519.Signing.PublicKey(rawRepresentation: intermediatePubRaw) else {
			return .signatureInvalid
		}

		return intermediateKey.isValidSignature(payloadSig, for: payloadData) ? .success : .signatureInvalid
	}

	// MARK: - Helpers

	static func generateNonce() -> String {
		UUID().uuidString
	}

	/// Canonical request binding digest string (method, request target, and body SHA-256).
	static func requestBinding(method: String, target: String, body: Data?) -> String {
		"\(method)\n\(target)\n\(Data(SHA256.hash(data: body ?? Data())).lowercaseHexString)"
	}

	static func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
		let startIndex = data.startIndex.advanced(by: offset)
		var value: UInt64 = 0
		for i in 0..<8 {
			value = (value << 8) | UInt64(data[startIndex.advanced(by: i)])
		}
		return value
	}
}
