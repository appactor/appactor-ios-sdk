import Foundation
import StoreKit
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Customer Attributes Public API

struct AppActorLaunchProfile: Sendable {
    let request: AppActorLaunchRequest
    let identity: UInt64
    let acknowledge: @MainActor @Sendable () -> Void
}

extension AppActor {
    public func setAttributes(_ attributes: [String: AppActorAttributeValue]) async throws {
        try validateAttributes(attributes, allowReserved: false)
        try await enqueueAttributes(attributes)
    }

    public func setAttribute(_ key: String, value: AppActorAttributeValue) async throws {
        try AppActorAttributeKey.validateCustom(key)
        try AppActorAttributeKey.validateValue(value, key: key)
        try await enqueueAttributes([key: value])
    }

    public func unsetAttribute(_ key: String) async throws {
        try AppActorAttributeKey.validateCustom(key)
        try await enqueueAttributes([:], unsetKeys: [key])
    }

    public func setEmail(_ email: String?) async throws {
        if let email {
            try AppActorAttributeKey.validateEmail(email)
        }
        try await setReservedAttribute(AppActorAttributeKey.email, value: email.map { .string($0) })
    }

    public func setDisplayName(_ displayName: String?) async throws {
        try await setReservedAttribute(AppActorAttributeKey.displayName, value: displayName.map { .string($0) })
    }

    public func setPhoneNumber(_ phoneNumber: String?) async throws {
        if let phoneNumber {
            try AppActorAttributeKey.validatePhoneNumber(phoneNumber)
        }
        try await setReservedAttribute(AppActorAttributeKey.phoneNumber, value: phoneNumber.map { .string($0) })
    }

    func collectAutomaticProfileContext() async throws {
        try await collectSystemProfileContext()
    }

    func collectAutomaticProfileContextIfCurrent(appUserId: String) async throws {
        try await collectSystemProfileContext(targetAppUserId: appUserId)
    }

    @discardableResult
    func collectSystemProfileContext(
        targetAppUserId: String? = nil,
        stageForIdentify: Bool = false
    ) async throws -> AppActorLaunchProfile? {
        let session = sessionGeneration
        let identity = paymentContext.identityGeneration
        let receiptGeneration = paymentContext.receiptPreparationGeneration
        let effectiveAppUserId = try targetAppUserId ?? attributesAppUserId()
        func isCurrent() -> Bool {
            isSessionCurrent(session) && paymentContext.identityGeneration == identity &&
                paymentStorage?.currentAppUserId == effectiveAppUserId
        }
        guard isCurrent() else { return nil }
        var attributes: [String: AppActorAttributeValue] = [:]

        attributes[AppActorAttributeKey.sdkVersion] = .string(AppActorSDK.version)
        attributes[AppActorAttributeKey.platform] = .string(Self.platformName)
        if let platformInfo = paymentConfig?.options.platformInfo {
            let platformFlavor = platformInfo.flavor.trimmingCharacters(in: .whitespacesAndNewlines)
            if !platformFlavor.isEmpty {
                attributes[AppActorAttributeKey.platformFlavor] = .string(platformFlavor)
            }
            if let platformVersion = platformInfo.version?.trimmingCharacters(in: .whitespacesAndNewlines),
               !platformVersion.isEmpty {
                attributes[AppActorAttributeKey.platformVersion] = .string(platformVersion)
            }
        }
        attributes[AppActorAttributeKey.locale] = .string(Self.normalizedLocale(Locale.current.identifier))
        if let build = Self.systemString("kern.osversion"), build.utf16.count <= 64 {
            attributes[AppActorAttributeKey.osBuild] = .string(build)
        }
        attributes[AppActorAttributeKey.timezone] = .string(TimeZone.current.identifier)
        attributes[AppActorAttributeKey.osVersion] = .string(Self.osVersion)

        if let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty {
            attributes[AppActorAttributeKey.bundleId] = .string(bundleId)
        }
        if let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !appVersion.isEmpty {
            attributes[AppActorAttributeKey.appVersion] = .string(appVersion)
        }
        if let appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           !appBuild.isEmpty, appBuild.utf16.count <= 64 {
            attributes[AppActorAttributeKey.appBuild] = .string(appBuild)
        }
        if let deviceModel = Self.deviceModelName, !deviceModel.isEmpty, deviceModel.utf16.count <= 120 {
            attributes[AppActorAttributeKey.deviceModel] = .string(deviceModel)
        }
        if let localeCountry = Self.localeCountryCode {
            attributes[AppActorAttributeKey.localeCountry] = .string(localeCountry)
        }
        if let storefrontCountry = await paymentContext.storefrontCountryProvider() {
            attributes[AppActorAttributeKey.storefrontCountry] = .string(storefrontCountry)
        }
        try Task.checkCancellation()
        guard isCurrent() else { return nil }

        guard !attributes.isEmpty else {
            Log.customer.debug("No supported profile context values found on this platform")
            return nil
        }
        try validateAttributes(attributes, allowReserved: true)

        let fingerprint = Self.profileContextFingerprint(attributes)
        if paymentStorage?.automaticProfileContextFingerprint(appUserId: effectiveAppUserId) == fingerprint {
            return nil
        }

        guard isCurrent() else { return nil }
        try customerAttributesManager.enqueueAttributes(
            appUserId: effectiveAppUserId,
            attributes: attributes
        )
        if stageForIdentify {
            // Enqueue first. A crash, old API, ignored profile or failed verification must leave
            // the original per-user PATCH available for the normal post-bootstrap drain.
            let request = AppActorLaunchRequest(appUserId: effectiveAppUserId, profile: attributes)
            return AppActorLaunchProfile(request: request, identity: identity) { [weak self] in
                guard let self, !Task.isCancelled, self.isSessionCurrent(session),
                      self.paymentContext.identityGeneration == identity,
                      self.paymentContext.receiptPreparationGeneration == receiptGeneration,
                      self.paymentStorage?.currentAppUserId == effectiveAppUserId else { return }
                self.customerAttributesManager.acknowledgeLaunchProfile(request)
                self.paymentContext.queuedLaunchReceipt = (effectiveAppUserId, Set(request.profile.keys))
            }
        }
        try await flushIfConfigured(appUserId: effectiveAppUserId)

        // Persist the fingerprint only once the bucket is actually delivered (queue drained),
        // not merely "flush didn't throw" — `flush` swallows transient errors and leaves the
        // bucket queued, so a transient failure must re-send on the next launch.
        try Task.checkCancellation()
        guard isCurrent() else { return nil }
        if customerAttributesManager.pendingBucket(appUserId: effectiveAppUserId)?.isEmpty ?? true {
            paymentStorage?.setAutomaticProfileContextFingerprint(fingerprint, appUserId: effectiveAppUserId)
        }
        return nil
    }

    /// Also remember successful PATCH delivery after a missing/negative identify acknowledgement.
    /// A rejected field or a newer edit must not be marked as delivered by the older response.
    func rememberDeliveredLaunchProfile(_ launch: AppActorLaunchProfile) {
        let request = launch.request
        guard paymentContext.identityGeneration == launch.identity,
              let storage = paymentStorage, storage.currentAppUserId == request.appUserId,
              customerAttributesManager.pendingBucket(appUserId: request.appUserId)?.isEmpty ?? true else { return }
        let current = customerAttributesManager.effectiveAttributes(appUserId: request.appUserId)
        guard request.profile.allSatisfy({ current[$0.key] == $0.value }) else { return }
        storage.setAutomaticProfileContextFingerprint(Self.profileContextFingerprint(request.profile),
                                                        appUserId: request.appUserId)
    }

    /// Stable fingerprint of an automatic device-attribute bucket.
    ///
    /// Deterministic across launches (sorted-key JSON + SHA-256), unlike Swift's
    /// per-process `Hashable`. Used to skip the redundant per-launch attribute write
    /// when the device context hasn't changed.
    static func profileContextFingerprint(_ attributes: [String: AppActorAttributeValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(attributes) else { return "" }
        return Data(SHA256.hash(data: data)).lowercaseHexString
    }

    func flushPendingCustomerAttributeWritesForCurrentUser() async throws {
        guard let appUserId = paymentStorage?.currentAppUserId else { return }
        try await customerAttributesManager.flush(appUserId: appUserId)
    }

    func flushPendingCustomerAttributeWritesForAllUsers(excluding deferredUserID: String? = nil) async throws {
        for appUserId in customerAttributesManager.pendingUserIds() where appUserId != deferredUserID {
            do {
                try await customerAttributesManager.flush(appUserId: appUserId)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Log.customer.warn("Customer attribute flush failed for pending user \(String(appUserId.prefix(8)))…; keeping queued mutations")
            }
        }
    }

    private func setReservedAttribute(_ key: String, value: AppActorAttributeValue?) async throws {
        try AppActorAttributeKey.validateReserved(key)
        if let value {
            try AppActorAttributeKey.validateValue(value, key: key)
            try await enqueueAttributes([key: value])
        } else {
            try await enqueueAttributes([:], unsetKeys: [key])
        }
    }

    private func enqueueAttributes(
        _ attributes: [String: AppActorAttributeValue],
        unsetKeys: [String] = []
    ) async throws {
        let appUserId = try attributesAppUserId()
        try customerAttributesManager.enqueueAttributes(
            appUserId: appUserId,
            attributes: attributes,
            unsetKeys: unsetKeys
        )
        try await flushIfConfigured(appUserId: appUserId)
    }

    /// The user attribute writes are queued for. Before the first unlock after a reboot the
    /// stored identity reads as missing, so no anonymous ID is minted then.
    private func attributesAppUserId() throws -> String {
        if customerAttributesManager.currentAppUserId == nil, !AppActorProtectedData.isAvailable() {
            throw AppActorError.notAvailable("The stored identity can't be read until the device is unlocked for the first time after boot")
        }
        return customerAttributesManager.ensureAppUserId()
    }

    private func flushIfConfigured(appUserId: String) async throws {
        guard paymentLifecycle == .configured else { return }
        try await customerAttributesManager.flush(appUserId: appUserId)
    }

    private func validateAttributes(
        _ attributes: [String: AppActorAttributeValue],
        allowReserved: Bool
    ) throws {
        guard !attributes.isEmpty else { return }
        for (key, value) in attributes {
            if allowReserved {
                try AppActorAttributeKey.validateReservedOrCustom(key)
            } else {
                try AppActorAttributeKey.validateCustom(key)
            }
            try AppActorAttributeKey.validateValue(value, key: key)
        }
    }

	private static var platformName: String {
		#if os(iOS)
		return "ios"
		#elseif os(tvOS)
		return "tvos"
		#elseif os(watchOS)
		return "watchos"
		#elseif os(macOS)
		return "macos"
		#else
		return "apple"
		#endif
	}

    private static var osVersion: String {
        #if canImport(UIKit) && !os(watchOS)
        return UIDevice.current.systemVersion
        #else
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        #endif
    }

    static func normalizedLocale(_ identifier: String) -> String {
        let base = identifier.prefix { $0 != "@" }
        if !base.isEmpty, base.utf16.count <= 32 { return String(base) }
        // Keep complete subtags when dropping long extensions.
        let prefix = base.prefix(32)
        if let separator = prefix.lastIndex(where: { $0 == "-" || $0 == "_" }), separator != prefix.startIndex {
            return String(prefix[..<separator])
        }
        return "und"
    }

    static var deviceModelName: String? {
        #if targetEnvironment(simulator) && canImport(UIKit) && !os(watchOS)
        if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !model.isEmpty {
            return model
        }
        return UIDevice.current.model
        #elseif canImport(UIKit) && !os(watchOS)
        return systemString("hw.machine") ?? UIDevice.current.model
        #else
        return systemString("hw.model")
        #endif
    }

    static func systemString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(cString: bytes)
    }

    private static var localeCountryCode: String? {
        normalizedCountryCode(Locale.current.region?.identifier)
    }

    static func currentStorefrontCountryCode() async -> String? {
        if let storefront = await Storefront.current {
            return normalizedCountryCode(storefront.countryCode)
        }
        return nil
    }

    private static func normalizedCountryCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }

        if trimmed.range(of: #"^[A-Z]{2}$"#, options: .regularExpression) != nil {
            return trimmed
        }

        let locale = Locale(identifier: "und_\(trimmed)")
        guard let region = locale.region?.identifier.uppercased(),
              region.range(of: #"^[A-Z]{2}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return region
    }
}
