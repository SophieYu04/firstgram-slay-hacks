import XCTest
@testable import Firstgram

@MainActor
final class RevenueCatSessionTests: XCTestCase {
    func testFCoinProductIDsMapToExplicitCoinAmounts() {
        XCTAssertEqual(
            FCoinConfiguration.coinAmount(
                for: "app.firstgram.snap.fcoin.30"
            ),
            30
        )
        XCTAssertEqual(
            FCoinConfiguration.coinAmount(
                for: "app.firstgram.snap.fcoin.160"
            ),
            160
        )
        XCTAssertEqual(
            FCoinConfiguration.coinAmount(
                for: "app.firstgram.snap.fcoin.330_"
            ),
            330
        )
    }

    func testFCoinProductIDMappingRejectsLegacyAndUnknownProducts() {
        XCTAssertNil(
            FCoinConfiguration.coinAmount(
                for: "app.firstgram.snap.fcoin.330"
            )
        )
        XCTAssertNil(
            FCoinConfiguration.coinAmount(
                for: "app.firstgram.snap.fcoin.999"
            )
        )
    }

    func testMissingKeyDoesNotConfigureRevenueCat() {
        let client = MockRevenueCatSessionClient()

        let coordinator = RevenueCatSessionCoordinator(
            publicAPIKey: nil,
            client: client
        )

        XCTAssertFalse(coordinator.isConfigured)
        XCTAssertTrue(client.configuredKeys.isEmpty)
    }

    func testColdStartLogsOutPersistedIdentityWhenSignedOut() async {
        let persistedAppUserID = UUID()
        let client = MockRevenueCatSessionClient(
            currentAppUserID: persistedAppUserID.uuidString.lowercased(),
            isAnonymous: false
        )
        let coordinator = makeCoordinator(client: client)

        XCTAssertNil(coordinator.currentUserID)
        let synchronized = await coordinator.synchronizeIdentity(nil)
        XCTAssertTrue(synchronized)
        XCTAssertEqual(client.logOutCalls, 1)
        XCTAssertTrue(client.isAnonymous)
        XCTAssertNil(coordinator.currentUserID)
    }

    func testColdStartKeepsOnlyExactPrivateIdentity() async {
        let identity = RevenueCatIdentity(authUserID: UUID(), appUserID: UUID())
        let client = MockRevenueCatSessionClient(
            currentAppUserID: identity.appUserID.uuidString.lowercased(),
            isAnonymous: false
        )
        let coordinator = makeCoordinator(client: client)

        let synchronized = await coordinator.synchronizeIdentity(identity)
        XCTAssertTrue(synchronized)
        XCTAssertEqual(client.logOutCalls, 0)
        XCTAssertTrue(client.loginIDs.isEmpty)
        XCTAssertEqual(coordinator.currentUserID, identity.authUserID)
    }

    func testColdStartLegacyAuthUUIDIsReplacedByPrivateIdentity() async {
        let identity = RevenueCatIdentity(authUserID: UUID(), appUserID: UUID())
        let client = MockRevenueCatSessionClient(
            currentAppUserID: identity.authUserID.uuidString.lowercased(),
            isAnonymous: false
        )
        let coordinator = makeCoordinator(client: client)

        let synchronized = await coordinator.synchronizeIdentity(identity)
        XCTAssertTrue(synchronized)
        XCTAssertEqual(client.logOutCalls, 1)
        XCTAssertEqual(
            client.loginIDs,
            [identity.appUserID.uuidString.lowercased()]
        )
    }

    func testConcurrentSameTargetRequestsCoalesce() async {
        let identity = RevenueCatIdentity(authUserID: UUID(), appUserID: UUID())
        let client = MockRevenueCatSessionClient()
        client.logInDelay = .milliseconds(80)
        let coordinator = makeCoordinator(client: client)

        async let first = coordinator.synchronizeIdentity(identity)
        async let second = coordinator.synchronizeIdentity(identity)
        let results = await (first, second)

        XCTAssertTrue(results.0)
        XCTAssertTrue(results.1)
        XCTAssertEqual(client.loginIDs, [identity.appUserID.uuidString.lowercased()])
    }

    func testActiveOperationDelaysIdentitySwitch() async {
        let firstIdentity = RevenueCatIdentity(authUserID: UUID(), appUserID: UUID())
        let secondIdentity = RevenueCatIdentity(authUserID: UUID(), appUserID: UUID())
        let client = MockRevenueCatSessionClient()
        let coordinator = makeCoordinator(client: client)
        let synchronized = await coordinator.synchronizeIdentity(firstIdentity)
        XCTAssertTrue(synchronized)

        let operation = Task {
            try? await coordinator.performOperation(for: firstIdentity) {
                await client.suspendOperation()
            }
        }
        await waitUntil { client.events.contains("operation-start") }
        let switchTask = Task {
            await coordinator.synchronizeIdentity(secondIdentity)
        }
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertFalse(client.events.contains("logout-start"))
        client.finishOperation()
        _ = await operation.value
        _ = await switchTask.value
        await waitUntil { client.loginIDs.count == 2 }
        XCTAssertLessThan(
            client.events.firstIndex(of: "operation-end")!,
            client.events.firstIndex(of: "logout-start")!
        )
    }

    func testLogoutFailureCannotAuthorizeTheNextIdentity() async throws {
        let firstIdentity = RevenueCatIdentity(authUserID: UUID(), appUserID: UUID())
        let secondIdentity = RevenueCatIdentity(authUserID: UUID(), appUserID: UUID())
        let client = MockRevenueCatSessionClient()
        let coordinator = makeCoordinator(client: client)
        let initial = await coordinator.synchronizeIdentity(firstIdentity)
        XCTAssertTrue(initial)
        client.logOutShouldFail = true

        let switched = await coordinator.synchronizeIdentity(secondIdentity)

        XCTAssertFalse(switched)
        XCTAssertFalse(coordinator.isCurrentIdentity(firstIdentity))
        XCTAssertFalse(coordinator.isCurrentIdentity(secondIdentity))
        do {
            _ = try await coordinator.performOperation(for: secondIdentity) { true }
            XCTFail("operation unexpectedly authorized")
        } catch {
            XCTAssertEqual(error as? RevenueCatSessionError, .identityUnavailable)
        }
    }

    func testForegroundRefreshInvalidatesCachesBeforeRefreshing() async {
        let identity = RevenueCatIdentity(authUserID: UUID(), appUserID: UUID())
        let client = MockRevenueCatSessionClient()
        let coordinator = makeCoordinator(client: client)

        await coordinator.refreshForForeground(identity: identity) {
            client.events.append("refresh")
        }

        XCTAssertEqual(
            client.events,
            [
                "login:\(identity.appUserID.uuidString.lowercased())",
                "invalidate-customer-info",
                "invalidate-virtual-currencies",
                "refresh",
            ]
        )
    }

    func testStoreSnapshotDecodesDurableStateWithoutBackendBalance() throws {
        let commandID = UUID()
        let orderID = UUID()
        let json = """
        {
          "kits": [],
          "openRefundDebt": 12,
          "fcoinPurchasePresentationEnabled": true,
          "kitSpendingEnabled": false,
          "activeKitCommand": {
            "commandID": "\(commandID.uuidString)",
            "orderID": "\(orderID.uuidString)",
            "state": "debited"
          }
        }
        """

        let snapshot = try JSONDecoder().decode(
            StoreSnapshot.self,
            from: Data(json.utf8)
        )

        XCTAssertEqual(snapshot.kits, [])
        XCTAssertEqual(snapshot.openRefundDebt, 12)
        XCTAssertTrue(snapshot.fcoinPurchasePresentationEnabled)
        XCTAssertFalse(snapshot.kitSpendingEnabled)
        XCTAssertEqual(snapshot.activeKitCommand?.commandID, commandID)
        XCTAssertEqual(snapshot.activeKitCommand?.orderID, orderID)
    }

    func testMissingRuntimeSwitchesRemainUnknown() {
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                StoreSnapshot.self,
                from: Data(#"{"kits":[],"openRefundDebt":0}"#.utf8)
            )
        )
    }

    func testKitPurchaseCommandStatesDecode() throws {
        for state in KitPurchaseCommandState.allTestValues {
            let commandID = UUID()
            let orderID = UUID()
            let json = """
            {
              "commandID": "\(commandID.uuidString)",
              "orderID": "\(orderID.uuidString)",
              "state": "\(state.rawValue)"
            }
            """
            let result = try JSONDecoder().decode(
                KitPurchaseCommandResult.self,
                from: Data(json.utf8)
            )

            XCTAssertEqual(result.commandID, commandID)
            XCTAssertEqual(result.orderID, orderID)
            XCTAssertEqual(result.state, state)
            XCTAssertEqual(result.grantsOwnership, state != .pending)
        }
    }

    func testCommerceTransactionGateRejectsOverlappingPurchases() {
        let gate = CommerceTransactionGate()

        XCTAssertTrue(gate.begin())
        XCTAssertFalse(gate.begin())
        XCTAssertTrue(gate.isInFlight)

        gate.end()

        XCTAssertFalse(gate.isInFlight)
        XCTAssertTrue(gate.begin())
        gate.end()
    }

    private func makeCoordinator(
        client: MockRevenueCatSessionClient
    ) -> RevenueCatSessionCoordinator {
        RevenueCatSessionCoordinator(
            publicAPIKey: "appl_test_key",
            client: client
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @escaping @MainActor () -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

}

@MainActor
private final class MockRevenueCatSessionClient: RevenueCatSessionClient {
    private(set) var currentAppUserID: String?
    private(set) var isAnonymous: Bool
    var logInDelay: Duration?
    var logOutShouldFail = false
    private(set) var configuredKeys: [String] = []
    private(set) var loginIDs: [String] = []
    private(set) var logOutCalls = 0
    var events: [String] = []
    private var operationContinuation: CheckedContinuation<Void, Never>?

    init(
        currentAppUserID: String? = nil,
        isAnonymous: Bool = true
    ) {
        self.currentAppUserID = currentAppUserID
        self.isAnonymous = isAnonymous
    }

    func configure(publicAPIKey: String) {
        configuredKeys.append(publicAPIKey)
    }

    func logIn(appUserID: String) async throws {
        if let logInDelay {
            try? await Task.sleep(for: logInDelay)
        }
        loginIDs.append(appUserID)
        currentAppUserID = appUserID
        isAnonymous = false
        events.append("login:\(appUserID)")
    }

    func logOut() async throws {
        logOutCalls += 1
        events.append("logout-start")
        if logOutShouldFail {
            throw URLError(.cannotConnectToHost)
        }
        currentAppUserID = nil
        isAnonymous = true
        events.append("logout-end")
    }

    func invalidateCustomerInfoCache() {
        events.append("invalidate-customer-info")
    }

    func invalidateVirtualCurrenciesCache() {
        events.append("invalidate-virtual-currencies")
    }

    func suspendOperation() async {
        events.append("operation-start")
        await withCheckedContinuation { continuation in
            operationContinuation = continuation
        }
        events.append("operation-end")
    }

    func finishOperation() {
        operationContinuation?.resume()
        operationContinuation = nil
    }
}

private extension KitPurchaseCommandState {
    static let allTestValues: [Self] = [
        .committed,
        .pending,
        .alreadyOwned,
    ]
}
