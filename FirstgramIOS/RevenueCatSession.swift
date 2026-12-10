import Foundation
import RevenueCat

#if DEBUG
private func revenueCatDebugLog(_ message: String) {
    print("[RevenueCatSession] \(message)")
}
#else
private func revenueCatDebugLog(_ message: String) {}
#endif

@MainActor
protocol RevenueCatSessionClient: AnyObject {
    func configure(publicAPIKey: String)
    var currentAppUserID: String? { get }
    var isAnonymous: Bool { get }
    func logIn(appUserID: String) async throws
    func logOut() async throws
    func invalidateCustomerInfoCache()
    func invalidateVirtualCurrenciesCache()
}

@MainActor
final class RevenueCatSDKSessionClient: RevenueCatSessionClient {
    func configure(publicAPIKey: String) {
        guard !Purchases.isConfigured else { return }
        Purchases.configure(withAPIKey: publicAPIKey)
    }

    var currentAppUserID: String? {
        guard Purchases.isConfigured else { return nil }
        return Purchases.shared.appUserID
    }

    var isAnonymous: Bool {
        guard Purchases.isConfigured else { return true }
        return Purchases.shared.isAnonymous
    }

    func logIn(appUserID: String) async throws {
        _ = try await Purchases.shared.logIn(appUserID)
    }

    func logOut() async throws {
        _ = try await Purchases.shared.logOut()
    }

    func invalidateCustomerInfoCache() {
        Purchases.shared.invalidateCustomerInfoCache()
    }

    func invalidateVirtualCurrenciesCache() {
        Purchases.shared.invalidateVirtualCurrenciesCache()
    }
}

enum RevenueCatSessionError: Error, Equatable {
    case identityUnavailable
}

struct RevenueCatIdentity: Equatable, Sendable {
    let authUserID: UUID
    let appUserID: UUID
}

@MainActor
final class RevenueCatSessionCoordinator {
    private enum SDKIdentity: Equatable {
        case unavailable
        case anonymous
        case identified(String)
    }

    private enum IdentityTarget: Equatable {
        case signedOut
        case firstgram(RevenueCatIdentity)
    }

    private let client: any RevenueCatSessionClient
    let isConfigured: Bool
    private var currentIdentity: SDKIdentity
    private var desiredTarget: IdentityTarget?
    private var transitionGeneration: UInt64 = 0
    private var transitionTarget: IdentityTarget?
    private var transitionTask: Task<Void, Never>?
    private var activeOperationCount = 0
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []

    var currentUserID: UUID? {
        guard case .firstgram(let identity) = desiredTarget,
              identityMatches(.firstgram(identity)) else { return nil }
        return identity.authUserID
    }

    init(
        publicAPIKey: String?,
        client: (any RevenueCatSessionClient)? = nil
    ) {
        let resolvedClient = client ?? RevenueCatSDKSessionClient()
        self.client = resolvedClient
        if let publicAPIKey,
           !publicAPIKey.isEmpty,
           !publicAPIKey.contains("$") {
            isConfigured = true
            resolvedClient.configure(publicAPIKey: publicAPIKey)
            currentIdentity = Self.readIdentity(from: resolvedClient)
        } else {
            isConfigured = false
            currentIdentity = .unavailable
        }
        revenueCatDebugLog("init configured=\(isConfigured) current=\(currentIdentity)")
    }

    func synchronizeIdentity(_ identity: RevenueCatIdentity?) async -> Bool {
        guard isConfigured else { return identity == nil }
        let target = Self.target(for: identity)
        let task = requestTransition(to: target)
        await task?.value
        return desiredTarget == target && identityMatches(target)
    }

    func isCurrentIdentity(_ identity: RevenueCatIdentity) -> Bool {
        isConfigured
            && desiredTarget == .firstgram(identity)
            && identityMatches(.firstgram(identity))
    }

    func performOperation<T>(
        for identity: RevenueCatIdentity,
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        let target = IdentityTarget.firstgram(identity)
        guard isConfigured,
              desiredTarget == target,
              identityMatches(target) else {
            throw RevenueCatSessionError.identityUnavailable
        }
        try Task.checkCancellation()
        activeOperationCount += 1
        defer { finishOperation() }
        return try await operation()
    }

    func invalidateVirtualCurrenciesCache(for identity: RevenueCatIdentity) {
        guard isCurrentIdentity(identity) else { return }
        client.invalidateVirtualCurrenciesCache()
    }

    func refreshForForeground(
        identity: RevenueCatIdentity?,
        refresh: @escaping @MainActor () async -> Void
    ) async {
        let synchronized = await synchronizeIdentity(identity)
        let target = Self.target(for: identity)
        guard desiredTarget == target else { return }
        if isConfigured, identity != nil {
            guard synchronized else { return }
            client.invalidateCustomerInfoCache()
            client.invalidateVirtualCurrenciesCache()
        }
        await refresh()
    }

    @discardableResult
    private func requestTransition(
        to target: IdentityTarget
    ) -> Task<Void, Never>? {
        desiredTarget = target

        if let transitionTask {
            if transitionTarget == target {
                return transitionTask
            }
        } else if identityMatches(target) {
            return nil
        }

        transitionGeneration &+= 1
        let generation = transitionGeneration
        let previousTask = transitionTask
        transitionTarget = target
        transitionTask = Task { [weak self] in
            await previousTask?.value
            guard let self else { return }
            guard self.desiredTarget == target,
                  self.transitionGeneration == generation else {
                self.finishTransition(generation: generation)
                return
            }
            await self.waitForOperationsToFinish()
            guard self.desiredTarget == target,
                  self.transitionGeneration == generation else {
                self.finishTransition(generation: generation)
                return
            }
            await self.transitionIdentity(to: target, generation: generation)
            self.finishTransition(generation: generation)
        }
        return transitionTask
    }

    private func transitionIdentity(
        to target: IdentityTarget,
        generation: UInt64
    ) async {
        guard isConfigured, !identityMatches(target) else { return }

        if currentIdentity != .anonymous {
            do {
                try await client.logOut()
            } catch {
                revenueCatDebugLog("logOut failed error=\(error)")
                reconcileIdentityFromClient()
                return
            }
            reconcileIdentityFromClient()
            guard desiredTarget == target,
                  transitionGeneration == generation else { return }
        }

        guard case .firstgram(let identity) = target else { return }
        do {
            try await client.logIn(
                appUserID: identity.appUserID.uuidString.lowercased()
            )
        } catch {
            revenueCatDebugLog("logIn failed error=\(error)")
            reconcileIdentityFromClient()
            return
        }
        reconcileIdentityFromClient()
        revenueCatDebugLog("logIn completed current=\(currentIdentity)")
    }

    private func waitForOperationsToFinish() async {
        guard activeOperationCount > 0 else { return }
        await withCheckedContinuation { continuation in
            operationWaiters.append(continuation)
        }
    }

    private func finishOperation() {
        precondition(activeOperationCount > 0)
        activeOperationCount -= 1
        guard activeOperationCount == 0 else { return }
        let waiters = operationWaiters
        operationWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func finishTransition(generation: UInt64) {
        guard transitionGeneration == generation else { return }
        transitionTask = nil
        transitionTarget = nil
    }

    private func reconcileIdentityFromClient() {
        currentIdentity = Self.readIdentity(from: client)
    }

    private func identityMatches(_ target: IdentityTarget) -> Bool {
        switch (currentIdentity, target) {
        case (.anonymous, .signedOut):
            return true
        case let (.identified(current), .firstgram(requested)):
            return current.lowercased() == requested.appUserID.uuidString.lowercased()
        default:
            return false
        }
    }

    private static func target(for identity: RevenueCatIdentity?) -> IdentityTarget {
        identity.map(IdentityTarget.firstgram) ?? .signedOut
    }

    private static func readIdentity(
        from client: any RevenueCatSessionClient
    ) -> SDKIdentity {
        if client.isAnonymous {
            return .anonymous
        }
        guard let appUserID = client.currentAppUserID else {
            return .identified("<missing>")
        }
        return .identified(appUserID)
    }
}
