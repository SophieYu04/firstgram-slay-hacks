import Foundation
import RevenueCat
import UIKit

#if DEBUG
private func fcoinDebugLog(_ message: String) {
    print("[FCoinStore] \(message)")
}
#else
private func fcoinDebugLog(_ message: String) {}
#endif

// MARK: - Models

struct FCoinPack: Identifiable, Equatable, Sendable {
    let productID: String
    let coinAmount: Int
    let localizedTitle: String
    let localizedPrice: String

    var id: String { productID }
}

enum FCoinPurchaseState: Equatable, Sendable {
    case idle
    case loading
    case purchasing
    case purchased
    case cancelled
    case pending
    case authenticationRequired
    case failed
}

enum CommerceFeatureState: Equatable, Sendable {
    case unknown
    case disabled
    case enabled

    var shouldShowDeletionWarning: Bool {
        self != .disabled
    }
}

enum FCoinError: Error, Equatable {
    case productUnavailable
    case purchaseCancelled
    case purchasePending
    case unavailable
}

// MARK: - Purchasing client

@MainActor
protocol FCoinPurchasingClient: AnyObject {
    func packs(offeringID: String) async throws -> [FCoinPack]
    func purchase(productID: String) async throws
    func virtualCurrencyBalance(code: String) async throws -> Int
}

@MainActor
final class RevenueCatFCoinClient: FCoinPurchasingClient {
    private var packages: [String: Package] = [:]
    private(set) var completedTransactionID: String?

    func packs(offeringID: String) async throws -> [FCoinPack] {
        let offerings = try await Purchases.shared.offerings()
        guard let offering = offerings.offering(identifier: offeringID) else {
            packages = [:]
            return []
        }
        var mapped: [FCoinPack] = []
        var lookup: [String: Package] = [:]
        for package in offering.availablePackages {
            let product = package.storeProduct
            guard let coins = FCoinConfiguration.coinAmount(
                for: product.productIdentifier
            ) else {
                continue
            }
            lookup[product.productIdentifier] = package
            mapped.append(
                FCoinPack(
                    productID: product.productIdentifier,
                    coinAmount: coins,
                    localizedTitle: product.localizedTitle,
                    localizedPrice: product.localizedPriceString
                )
            )
        }
        packages = lookup
        return mapped.sorted { $0.coinAmount < $1.coinAmount }
    }

    func purchase(productID: String) async throws {
        guard let package = packages[productID] else {
            throw FCoinError.productUnavailable
        }
        completedTransactionID = nil
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            Purchases.shared.purchase(package: package) {
                transaction, _, error, userCancelled in
                if userCancelled ||
                    error?.asErrorCode == ErrorCode.purchaseCancelledError {
                    continuation.resume(throwing: FCoinError.purchaseCancelled)
                } else if error?.asErrorCode == ErrorCode.paymentPendingError {
                    continuation.resume(throwing: FCoinError.purchasePending)
                } else if error != nil {
                    continuation.resume(throwing: FCoinError.unavailable)
                } else {
                    self.completedTransactionID = transaction?.transactionIdentifier
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func virtualCurrencyBalance(code: String) async throws -> Int {
        let currencies = try await Purchases.shared.virtualCurrencies()
        return currencies[code]?.balance ?? 0
    }

}

@MainActor
final class CommerceTransactionGate {
    private(set) var isInFlight = false

    func begin() -> Bool {
        guard !isInFlight else { return false }
        isInFlight = true
        return true
    }

    func end() {
        precondition(isInFlight)
        isInFlight = false
    }
}

// MARK: - Store

@MainActor
final class FCoinStore: ObservableObject {
    @Published private(set) var balance = 0
    @Published private(set) var kits: [KitListing] = []
    @Published private(set) var packs: [FCoinPack] = []
    @Published private(set) var isAvailable = false
    @Published private(set) var isLoading = false
    @Published private(set) var purchaseState: FCoinPurchaseState = .idle
    @Published private(set) var openRefundDebt = 0
    @Published private(set) var fcoinPurchasePresentationEnabled = false
    @Published private(set) var kitSpendingEnabled = false
    @Published private(set) var activeKitCommand: ActiveKitCommandSummary?
    @Published private(set) var commerceFeatureState: CommerceFeatureState = .unknown
    @Published private(set) var ratingKitIDs: Set<UUID> = []

    var commerceFeaturesEnabled: Bool {
        commerceFeatureState == .enabled
    }

    var shouldShowCommerceDeletionWarning: Bool {
        commerceFeatureState.shouldShowDeletionWarning
    }

    private unowned let social: SocialStore
    private let purchasesClient: any FCoinPurchasingClient
    private let sessionCoordinator: RevenueCatSessionCoordinator
    private let transactionGate = CommerceTransactionGate()
    private let isConfigured: Bool
    private var session: AuthSession?
    private var revenueCatIdentity: RevenueCatIdentity?
    private var hasReceivedSession = false
    private var identityTask: Task<Void, Never>?
    private var refreshGeneration: UInt64 = 0
    private var sessionGeneration: UInt64 = 0
    private var refreshTask: Task<Void, Never>?
    private var refreshTaskToken: UUID?

    init(
        social: SocialStore,
        publicAPIKey: String? = RevenueCatConfiguration.bundledPublicAPIKey,
        sessionCoordinator: RevenueCatSessionCoordinator? = nil,
        purchasesClient: (any FCoinPurchasingClient)? = nil
    ) {
        self.social = social
        self.purchasesClient = purchasesClient ?? RevenueCatFCoinClient()
        let coordinator = sessionCoordinator ?? RevenueCatSessionCoordinator(
            publicAPIKey: publicAPIKey
        )
        self.sessionCoordinator = coordinator
        isConfigured = coordinator.isConfigured
        fcoinDebugLog("init configured=\(isConfigured)")
    }

    func updateSession(_ value: AuthSession?) {
        let isInitialSession = !hasReceivedSession
        hasReceivedSession = true
        let previousUserID = session?.userID
        session = value
        fcoinDebugLog("session update present=\(value != nil) changed=\(isInitialSession || previousUserID != value?.userID)")
        guard isInitialSession || previousUserID != value?.userID else { return }
        sessionGeneration &+= 1
        resetForSessionChange()
        let previousIdentityTask = identityTask
        previousIdentityTask?.cancel()
        identityTask = Task { [weak self] in
            await previousIdentityTask?.value
            guard let self, !Task.isCancelled else { return }
            guard await self.sessionCoordinator.synchronizeIdentity(nil),
                  !Task.isCancelled else { return }
            guard let userID = value?.userID else { return }
            do {
                let identity = try await self.social.revenueCatIdentity(
                    authUserID: userID
                )
                fcoinDebugLog("identity fetched")
                guard !Task.isCancelled,
                      self.session?.userID == userID,
                      identity.authUserID == userID,
                      identity.appUserID != userID,
                      await self.sessionCoordinator.synchronizeIdentity(identity),
                      !Task.isCancelled,
                      self.session?.userID == userID else { return }
                self.revenueCatIdentity = identity
            } catch {
                fcoinDebugLog("identity sync failed error=\(error)")
                _ = await self.sessionCoordinator.synchronizeIdentity(nil)
                self.failClosed()
                return
            }
            await self.refresh()
        }
    }

    func refreshForForeground() async {
        let identity = revenueCatIdentity
        await sessionCoordinator.refreshForForeground(identity: identity) {
            await self.refresh()
        }
    }

    func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performRefresh()
        }
        refreshTaskToken = token
        refreshTask = task
        await task.value
        if refreshTaskToken == token {
            refreshTask = nil
            refreshTaskToken = nil
        }
    }

    private func performRefresh() async {
        fcoinDebugLog("refresh start configured=\(isConfigured) session=\(session != nil) identity=\(revenueCatIdentity != nil)")
        guard isConfigured, let userID = session?.userID else {
            fcoinDebugLog("refresh blocked by configuration or session")
            failClosed()
            return
        }
        guard await ensureIdentity(for: userID) else {
            fcoinDebugLog("refresh blocked by identity")
            failClosed()
            return
        }

        refreshGeneration &+= 1
        let generation = refreshGeneration
        isLoading = true
        defer {
            if refreshGeneration == generation {
                isLoading = false
            }
        }

        do {
            let snapshot = try await social.storeSnapshot()
            fcoinDebugLog("store snapshot success kits=\(snapshot.kits.count) fcoin=\(snapshot.fcoinPurchasePresentationEnabled) kitsEnabled=\(snapshot.kitSpendingEnabled)")
            guard isCurrentRequest(userID: userID, generation: generation) else {
                return
            }

            kits = snapshot.kits
            openRefundDebt = snapshot.openRefundDebt
            fcoinPurchasePresentationEnabled =
                snapshot.fcoinPurchasePresentationEnabled
            kitSpendingEnabled = snapshot.kitSpendingEnabled
            activeKitCommand = snapshot.activeKitCommand
            isAvailable = true

            guard snapshot.fcoinPurchasePresentationEnabled ||
                    snapshot.kitSpendingEnabled else {
                balance = 0
                packs = []
                commerceFeatureState = .disabled
                return
            }

            do {
                let currentBalance = try await purchasesClient
                    .virtualCurrencyBalance(code: FCoinConfiguration.currencyCode)
                guard isCurrentRequest(userID: userID, generation: generation) else {
                    return
                }
                balance = currentBalance
                commerceFeatureState = .enabled
            } catch {
                guard isCurrentRequest(userID: userID, generation: generation) else {
                    return
                }
                commerceFeatureState = .enabled
            }

            if snapshot.fcoinPurchasePresentationEnabled {
                do {
                    let loadedPacks = try await purchasesClient.packs(
                        offeringID: FCoinConfiguration.offeringID
                    )
                    guard isCurrentRequest(
                        userID: userID,
                        generation: generation
                    ) else { return }
                    packs = loadedPacks
                    fcoinDebugLog("offerings loaded coinAmounts=\(loadedPacks.map(\.coinAmount))")
                } catch {
                    fcoinDebugLog("offerings load failed error=\(error)")
                    // Keep the last known offerings during a transient refresh error.
                }
            } else {
                packs = []
            }
        } catch {
            fcoinDebugLog("store snapshot failed error=\(error)")
            guard isCurrentRequest(userID: userID, generation: generation) else {
                return
            }
            // Keep the last confirmed catalog for this account, but mark it
            // unverified so purchases cannot use a stale server snapshot.
            isAvailable = false
            commerceFeatureState = .unknown
        }
    }

    func purchase(pack: FCoinPack) async {
        guard let userID = session?.userID else {
            purchaseState = .authenticationRequired
            return
        }
        let generation = sessionGeneration
        guard isConfigured,
              isAvailable,
              commerceFeatureState == .enabled,
              fcoinPurchasePresentationEnabled else {
            if isCurrentSession(userID: userID, generation: generation) {
                purchaseState = .failed
            }
            return
        }
        guard transactionGate.begin() else { return }
        defer { transactionGate.end() }
        guard await ensureIdentity(for: userID),
              isCurrentSession(userID: userID, generation: generation) else {
            if isCurrentSession(userID: userID, generation: generation) {
                purchaseState = .failed
            }
            return
        }

        let analyticsStartedAt = ProcessInfo.processInfo.systemUptime
        let analyticsContext = BehaviorAnalytics.shared.purchaseStarted(productID: pack.productID)
        purchaseState = .purchasing
        do {
            let previousBalance = balance
            guard let identity = currentIdentity(for: userID) else {
                purchaseState = .failed
                return
            }
            try await sessionCoordinator.performOperation(for: identity) {
                [purchasesClient] in
                try await purchasesClient.purchase(productID: pack.productID)
            }
            guard isCurrentSession(
                userID: userID,
                generation: generation
            ) else { return }
            BehaviorAnalytics.shared.purchaseReceipt(productID: pack.productID,
                transactionID: (purchasesClient as? RevenueCatFCoinClient)?.completedTransactionID, context: analyticsContext)
            BehaviorAnalytics.shared.operationResult("purchase", result: "success", startedAt: analyticsStartedAt, context: analyticsContext)
            purchaseState = .purchased
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            sessionCoordinator.invalidateVirtualCurrenciesCache(for: identity)
            await refreshBalanceUntilCredited(
                from: previousBalance,
                userID: userID,
                sessionGeneration: generation
            )
        } catch {
            guard isCurrentSession(
                userID: userID,
                generation: generation
            ) else { return }
            switch error {
            case FCoinError.purchaseCancelled:
                BehaviorAnalytics.shared.operationResult("purchase", result: "cancelled", startedAt: analyticsStartedAt, context: analyticsContext)
                purchaseState = .cancelled
            case FCoinError.purchasePending:
                BehaviorAnalytics.shared.operationResult("purchase", result: "pending", startedAt: analyticsStartedAt, context: analyticsContext)
                purchaseState = .pending
            default:
                BehaviorAnalytics.shared.operationResult("purchase", result: "failed", startedAt: analyticsStartedAt, context: analyticsContext)
                purchaseState = .failed
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    func purchaseKit(_ kit: KitListing) async -> Bool {
        guard let userID = session?.userID, !kit.owned else { return kit.owned }
        let generation = sessionGeneration
        guard isConfigured,
              commerceFeatureState == .enabled,
              isAvailable,
              kitSpendingEnabled,
              openRefundDebt == 0,
              activeKitCommand == nil else {
            return false
        }
        guard transactionGate.begin() else { return false }
        defer { transactionGate.end() }
        guard await ensureIdentity(for: userID),
              isCurrentSession(userID: userID, generation: generation) else {
            return false
        }
        do {
            let result = try await social.purchaseKit(kitID: kit.id)
            guard isCurrentSession(
                userID: userID,
                generation: generation
            ), let identity = currentIdentity(for: userID),
               sessionCoordinator.isCurrentIdentity(identity) else {
                return false
            }

            if result.state == .pending {
                activeKitCommand = .init(
                    commandID: result.commandID,
                    orderID: result.orderID,
                    state: result.state.rawValue
                )
                return false
            }

            guard result.grantsOwnership else { return false }
            activeKitCommand = nil
            sessionCoordinator.invalidateVirtualCurrenciesCache(for: identity)
            await refresh()
            guard isCurrentSession(
                userID: userID,
                generation: generation
            ) else { return false }
            let isOwned = kits.first(where: { $0.id == kit.id })?.owned == true
            if isOwned {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
            return isOwned
        } catch {
            guard isCurrentSession(
                userID: userID,
                generation: generation
            ) else { return false }
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    func rateKit(_ kit: KitListing, rating: Int) async -> Bool {
        guard let userID = session?.userID,
              kit.owned,
              (1...5).contains(rating),
              !ratingKitIDs.contains(kit.id) else { return false }
        let generation = sessionGeneration
        ratingKitIDs.insert(kit.id)
        defer {
            if isCurrentSession(userID: userID, generation: generation) {
                ratingKitIDs.remove(kit.id)
            }
        }
        do {
            let summary = try await social.rateKit(kitID: kit.id, rating: rating)
            guard isCurrentSession(userID: userID, generation: generation),
                  summary.kitID == kit.id else { return false }
            if let index = kits.firstIndex(where: { $0.id == kit.id }) {
                kits[index] = kits[index].applying(summary)
            }
            UISelectionFeedbackGenerator().selectionChanged()
            return true
        } catch {
            guard isCurrentSession(userID: userID, generation: generation) else {
                return false
            }
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    private func ensureIdentity(for userID: UUID) async -> Bool {
        guard isConfigured, session?.userID == userID else {
            fcoinDebugLog("ensure identity blocked by configuration or session")
            return false
        }
        guard let identity = currentIdentity(for: userID) else {
            fcoinDebugLog("ensure identity blocked: no current identity")
            return false
        }
        let synchronized = await sessionCoordinator.synchronizeIdentity(identity)
        fcoinDebugLog("ensure identity synchronized=\(synchronized)")
        return synchronized
            && session?.userID == userID
            && revenueCatIdentity == identity
    }

    // The webhook credits RevenueCat asynchronously; bypass its VC cache while polling.
    private func refreshBalanceUntilCredited(
        from previous: Int,
        userID: UUID,
        sessionGeneration: UInt64
    ) async {
        for delay in [UInt64(0), 1_500_000_000, 3_000_000_000, 5_000_000_000] {
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return
                }
            }
            guard isCurrentSession(
                userID: userID,
                generation: sessionGeneration
            ),
                  let identity = currentIdentity(for: userID),
                  sessionCoordinator.isCurrentIdentity(identity) else { return }
            sessionCoordinator.invalidateVirtualCurrenciesCache(for: identity)
            guard let currentBalance = try? await purchasesClient
                .virtualCurrencyBalance(code: FCoinConfiguration.currencyCode),
                  isCurrentSession(
                      userID: userID,
                      generation: sessionGeneration
                  ),
                  let currentIdentity = currentIdentity(for: userID),
                  currentIdentity == identity,
                  sessionCoordinator.isCurrentIdentity(identity) else { continue }
            balance = currentBalance
            if currentBalance > previous { return }
        }
    }

    private func isCurrentRequest(userID: UUID, generation: UInt64) -> Bool {
        refreshGeneration == generation
            && session?.userID == userID
            && currentIdentity(for: userID).map(
                sessionCoordinator.isCurrentIdentity
            ) == true
    }

    private func isCurrentSession(
        userID: UUID,
        generation: UInt64
    ) -> Bool {
        sessionGeneration == generation && session?.userID == userID
    }

    private func resetForSessionChange() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskToken = nil
        refreshGeneration &+= 1
        revenueCatIdentity = nil
        balance = 0
        kits = []
        packs = []
        isAvailable = false
        isLoading = false
        purchaseState = .idle
        openRefundDebt = 0
        fcoinPurchasePresentationEnabled = false
        kitSpendingEnabled = false
        activeKitCommand = nil
        commerceFeatureState = .unknown
        ratingKitIDs = []
    }

    private func failClosed() {
        balance = 0
        kits = []
        packs = []
        isAvailable = false
        openRefundDebt = 0
        fcoinPurchasePresentationEnabled = false
        kitSpendingEnabled = false
        activeKitCommand = nil
        commerceFeatureState = .unknown
        ratingKitIDs = []
    }

    private func currentIdentity(for userID: UUID) -> RevenueCatIdentity? {
        guard let identity = revenueCatIdentity,
              identity.authUserID == userID,
              identity.appUserID != userID else { return nil }
        return identity
    }
}

enum RevenueCatConfiguration {
    static var bundledPublicAPIKey: String? {
        Bundle.main.object(
            forInfoDictionaryKey: "REVENUECAT_PUBLIC_SDK_KEY"
        ) as? String
    }
}
