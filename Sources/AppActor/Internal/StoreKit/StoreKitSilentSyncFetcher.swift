import Foundation
import StoreKit

/// Minimal SK2 transaction snapshot used by quiet `syncPurchases()`.
struct AppActorSilentSyncTransaction: Sendable, Equatable {
	let transactionId: String
	let originalTransactionId: String?
	let productId: String
	let bundleId: String
	let environment: String
	let storefront: String?
	let jwsRepresentation: String
}

/// Minimal AppTransaction snapshot used by quiet `syncPurchases()`.
struct AppActorSilentSyncAppTransaction: Sendable, Equatable {
	let bundleId: String
	let environment: String
	let jwsRepresentation: String
}

/// What quiet sync reads from a candidate transaction; a seam so tests can feed it entries.
protocol AppActorRevocableTransaction {
	var revocationDate: Date? { get }
}

extension Transaction: AppActorRevocableTransaction {}

/// Abstraction for quiet StoreKit 2 sync candidate lookup.
protocol AppActorStoreKitSilentSyncFetcherProtocol: Sendable {
	func firstVerifiedTransaction() async -> AppActorSilentSyncTransaction?
	func appTransaction() async -> AppActorSilentSyncAppTransaction?
	func revokedTransactions() async -> [AppActorSilentSyncTransaction]
	func revokedTransactions(expectedAppAccountToken: UUID?) async -> [AppActorSilentSyncTransaction]
	func revokedTransactions(
		expectedAppAccountToken: UUID?,
		previousTokens: Set<UUID>
	) async -> [AppActorSilentSyncTransaction]
}

extension AppActorStoreKitSilentSyncFetcherProtocol {
	func revokedTransactions() async -> [AppActorSilentSyncTransaction] { [] }
	func revokedTransactions(expectedAppAccountToken _: UUID?) async -> [AppActorSilentSyncTransaction] {
		await revokedTransactions()
	}
	func revokedTransactions(
		expectedAppAccountToken: UUID?,
		previousTokens _: Set<UUID>
	) async -> [AppActorSilentSyncTransaction] {
		await revokedTransactions(expectedAppAccountToken: expectedAppAccountToken)
	}
}

/// Default StoreKit-backed implementation used by `syncPurchases()`.
struct AppActorStoreKitSilentSyncFetcher: AppActorStoreKitSilentSyncFetcherProtocol {
	/// `AppTransaction.shared` is one StoreKit round trip plus a JWS verification, and its
	/// value does not change for the life of the install; every enqueued receipt asks for it,
	/// so the first successful answer is kept and concurrent callers share one in-flight fetch.
	/// A `nil` answer is not kept: the next caller retries.
	private actor AppTransactionMemo {
		private var cached: AppActorSilentSyncAppTransaction?
		private var inFlight: Task<AppActorSilentSyncAppTransaction?, Never>?

		func value() async -> AppActorSilentSyncAppTransaction? {
			if let cached { return cached }
			let task = inFlight ?? Task { await AppActorStoreKitSilentSyncFetcher.fetchAppTransaction() }
			inFlight = task
			let value = await task.value
			cached = value
			if inFlight == task { inFlight = nil }
			return value
		}
	}

	private let appTransactionMemo = AppTransactionMemo()

	func firstVerifiedTransaction() async -> AppActorSilentSyncTransaction? {
		guard let result = await Self.firstSyncCandidate(in: Transaction.all),
			  case .verified(let transaction) = result else { return nil }
		return Self.makeSilentSyncTransaction(from: transaction, jws: result.jwsRepresentation)
	}

	/// Collects verified transactions in `Transaction.all` that carry a `revocationDate`
	/// and belong to `expectedAppAccountToken` (when both transaction & expected tokens exist)
	/// so sync/restore paths can surface refunds/revocations without cross-user leakage.
	func revokedTransactions() async -> [AppActorSilentSyncTransaction] {
		await revokedTransactions(expectedAppAccountToken: nil)
	}

	func revokedTransactions(expectedAppAccountToken: UUID?) async -> [AppActorSilentSyncTransaction] {
		await revokedTransactions(expectedAppAccountToken: expectedAppAccountToken, previousTokens: [])
	}

	func revokedTransactions(
		expectedAppAccountToken: UUID?,
		previousTokens: Set<UUID>
	) async -> [AppActorSilentSyncTransaction] {
		let results = await Self.revokedCandidates(
			in: Transaction.all,
			expectedAppAccountToken: expectedAppAccountToken,
			previousTokens: previousTokens
		)
		return results.compactMap { result in
			guard case .verified(let transaction) = result else { return nil }
			return Self.makeSilentSyncTransaction(from: transaction, jws: result.jwsRepresentation)
		}
	}

	/// Returns whether a transaction may sync under `expectedAppAccountToken`:
	/// when both the transaction and current user have an `appAccountToken`, the transaction
	/// must match either the current token or a folded anonymous token in `previousTokens`.
	static func belongsToExpectedAccount(
		transactionAppAccountToken: UUID?,
		expectedAppAccountToken: UUID?,
		previousTokens: Set<UUID> = []
	) -> Bool {
		guard let expectedAppAccountToken, let transactionAppAccountToken else {
			return true
		}
		return transactionAppAccountToken == expectedAppAccountToken
			|| previousTokens.contains(transactionAppAccountToken)
	}

	private static func makeSilentSyncTransaction(
		from transaction: Transaction,
		jws: String
	) -> AppActorSilentSyncTransaction {
		let jwsPayload = AppActorASATransactionSupport.decodeJWSPayload(jws)
		let environment = AppActorASATransactionSupport.resolveEnvironment(
			for: transaction,
			jwsPayload: jwsPayload
		).rawValue

		var storefront: String? = nil
		if #available(iOS 17.0, macOS 14.0, *) {
			storefront = transaction.storefrontCountryCode
		}

		return AppActorSilentSyncTransaction(
			transactionId: String(transaction.id),
			originalTransactionId: String(transaction.originalID),
			productId: transaction.productID,
			bundleId: Bundle.main.bundleIdentifier ?? "unknown",
			environment: environment,
			storefront: storefront,
			jwsRepresentation: jws
		)
	}

	/// The first verified entry that isn't refunded or revoked. A revoked one is no candidate:
	/// the server answers its post with REVOKED_TRANSACTION and links no owner, and while it came
	/// first the AppTransaction post, the one that links a reinstall to its owner, never ran.
	/// `Transaction.all` includes refunded consumables even when finished.
	static func firstSyncCandidate<Entries: AsyncSequence, Candidate: AppActorRevocableTransaction>(
		in entries: Entries
	) async rethrows -> Entries.Element? where Entries.Element == VerificationResult<Candidate> {
		for try await entry in entries {
			guard case .verified(let candidate) = entry, candidate.revocationDate == nil else { continue }
			return entry
		}
		return nil
	}

	/// Collects verified entries that carry a `revocationDate` (and belong to `expectedAppAccountToken`
	/// when token-tagged) so sync and restore can ensure the backend records refunds/revocations.
	static func revokedCandidates<Entries: AsyncSequence, Candidate: AppActorRevocableTransaction>(
		in entries: Entries
	) async rethrows -> [Entries.Element] where Entries.Element == VerificationResult<Candidate> {
		var revoked: [Entries.Element] = []
		for try await entry in entries {
			guard case .verified(let candidate) = entry, candidate.revocationDate != nil else { continue }
			revoked.append(entry)
		}
		return revoked
	}

	static func revokedCandidates(
		in entries: Transaction.Transactions,
		expectedAppAccountToken: UUID?,
		previousTokens: Set<UUID> = []
	) async -> [VerificationResult<Transaction>] {
		var revoked: [VerificationResult<Transaction>] = []
		for await entry in entries {
			guard case .verified(let candidate) = entry,
				  candidate.revocationDate != nil,
				  belongsToExpectedAccount(
					transactionAppAccountToken: candidate.appAccountToken,
					expectedAppAccountToken: expectedAppAccountToken,
					previousTokens: previousTokens
				  ) else {
				continue
			}
			revoked.append(entry)
		}
		return revoked
	}

	func appTransaction() async -> AppActorSilentSyncAppTransaction? {
		await appTransactionMemo.value()
	}

	private static func fetchAppTransaction() async -> AppActorSilentSyncAppTransaction? {
		do {
			let result = try await AppTransaction.shared
			guard case let .verified(appTransaction) = result else {
				return nil
			}

			let jws = result.jwsRepresentation
			let jwsPayload = AppActorASATransactionSupport.decodeJWSPayload(jws)
			let environment = AppActorASATransactionSupport.resolveEnvironment(
				storeKitEnvironmentRaw: appTransaction.environment.rawValue,
				jwsPayload: jwsPayload,
				receiptFileName: Bundle.main.appStoreReceiptURL?.lastPathComponent
			).rawValue

			return AppActorSilentSyncAppTransaction(
				bundleId: appTransaction.bundleID,
				environment: environment,
				jwsRepresentation: jws
			)
		} catch {
			return nil
		}
	}
}
