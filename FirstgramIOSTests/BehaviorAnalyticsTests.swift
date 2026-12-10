import XCTest
@testable import Firstgram

@MainActor
private final class OfflineBehaviorTransport: BehaviorEventTransport {
    var ready = false
    var result: BehaviorDeliveryResult = .queued
    var attempts: [UUID] = []
    var delivered: [UUID] = []
    var stopped = false
    var erased: [String] = []
    func start() -> Bool { ready }
    func captureBatch(_ events: [BehaviorEvent], accountID: UUID?) async -> [UUID: BehaviorDeliveryResult] {
        Dictionary(uniqueKeysWithValues: events.map { ($0.event_id, capture($0, accountID: accountID)) })
    }
    private func capture(_ event: BehaviorEvent, accountID: UUID?) -> BehaviorDeliveryResult {
        attempts.append(event.event_id)
        if case .queued = result { delivered.append(event.event_id) }
        return result
    }
    func flush() {}
    func stop() { stopped = true }
    func discardPending(identity: String) -> Bool { erased.append(identity); return true }
}

@MainActor
final class BehaviorAnalyticsTests: XCTestCase {
    func testIndependentConsentAndLegacyGrantHaveDifferentMeaning() {
        let moderation = CompliancePreferences(age13OrOver: true, ageConfirmedAt: Date(), moderationConsent: true, moderationConsentUpdatedAt: Date(), analyticsConsent: false)
        XCTAssertTrue(moderation.isModerationEligible)
        XCTAssertFalse(moderation.hasAnalyticsConsent)
        var analytics = moderation
        analytics.analyticsConsent = true
        analytics.privacyNoticeVersion = CompliancePreferences.combinedNoticeVersion
        analytics.analyticsConsentUpdatedAt = Date()
        XCTAssertFalse(analytics.hasAnalyticsConsent)
        analytics.privacyNoticeVersion = CompliancePreferences.analyticsNoticeVersion
        XCTAssertTrue(analytics.hasAnalyticsConsent)
    }

    func testUpgradePromptRequiresAnExplicitChoiceForCurrentNotice() {
        var preferences = CompliancePreferences(age13OrOver: true, ageConfirmedAt: Date(), moderationConsent: true, moderationConsentUpdatedAt: Date())
        XCTAssertFalse(preferences.hasCurrentAnalyticsChoice)
        preferences.analyticsConsent = true
        preferences.privacyNoticeVersion = CompliancePreferences.combinedNoticeVersion
        preferences.analyticsConsentUpdatedAt = Date()
        XCTAssertFalse(preferences.hasCurrentAnalyticsChoice)
        preferences.privacyNoticeVersion = CompliancePreferences.analyticsNoticeVersion
        XCTAssertTrue(preferences.hasCurrentAnalyticsChoice)
        preferences.analyticsConsent = false
        XCTAssertTrue(preferences.hasCurrentAnalyticsChoice, "A prior decline must not trigger another prompt")
        XCTAssertFalse(preferences.hasAnalyticsConsent)
        preferences.analyticsConsentUpdatedAt = nil
        XCTAssertFalse(preferences.hasCurrentAnalyticsChoice)
    }

    func testOfflineWithdrawalSurvivesRestartAndStaleServerGrant() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = UUID(), transport = OfflineBehaviorTransport()
        let first = BehaviorAnalytics(configuration: nil, directory: directory, startTimer: false, collectionEnabled: true, eventTransport: transport)
        first.bind(userID: owner)
        first.recordBuiltinTemplate("template_photo_opened", kind: "pose", referenceID: "hit-pose-01")
        first.applyCombinedConsent(for: owner, allowed: false)
        let restarted = BehaviorAnalytics(configuration: nil, directory: directory, startTimer: false, eventTransport: transport)
        restarted.bind(userID: owner)
        restarted.applyCombinedConsent(for: owner, allowed: true)
        transport.ready = true
        await restarted.flush()
        XCTAssertFalse(restarted.collectionEnabled)
        XCTAssertTrue(restarted.queuedEvents.isEmpty)
        XCTAssertTrue(transport.attempts.isEmpty)
    }

    func testOfficialTemplateInteractionDoesNotMasqueradeAsBundledPhoto() {
        let a = makeAnalytics()
        let id = "official-\(UUID().uuidString)-" + String(repeating: "a", count: 64)
        XCTAssertTrue(a.recordTemplateInteraction("template_photo_opened", kind: "pose", referenceID: id))
        XCTAssertEqual(a.queuedEvents.last?.target_id, id)
        XCTAssertEqual(a.queuedEvents.last?.template_kind, "pose")
        XCTAssertFalse(a.recordTemplateInteraction("template_photo_opened", kind: "pose", referenceID: "official-private-path"))
        let item = ReferenceItem(id: id, source: .hit, displayName: "", imageLocation: "/private/official-image.jpg", isSaved: false, createdAt: Date(), analysisMode: .noAnalysis)
        a.cameraOpened()
        a.referenceLoaded(item)
        XCTAssertEqual(a.captureContext()?.reference_subtype, "official")
        XCTAssertEqual(a.captureContext()?.template_kind, "table")
        a.save(item, active: true)
        XCTAssertEqual(a.queuedEvents.last?.event_name, "pic_saved")
        XCTAssertEqual(a.queuedEvents.last?.target_id, id)
    }
    private func makeAnalytics() -> BehaviorAnalytics {
        BehaviorAnalytics(configuration: nil, directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), startTimer: false, collectionEnabled: true, eventTransport: OfflineBehaviorTransport())
    }
    private func reference(_ id: String = "pose-1") -> ReferenceItem {
        ReferenceItem(id: id, source: .hit, displayName: "", imageLocation: "bundle:pose-template-01.jpg", isSaved: false, createdAt: Date())
    }
    func testReferenceOnlyRecordsAfterCameraAndDeduplicatesReapplication() {
        let a = makeAnalytics(), item = reference()
        a.referenceLoaded(item); XCTAssertTrue(a.queuedEvents.isEmpty)
        a.prepare(entry: "map"); a.cameraOpened(); a.referenceLoaded(item); a.referenceLoaded(item)
        XCTAssertEqual(a.queuedEvents.count, 1)
        XCTAssertEqual(a.queuedEvents[0].entry_point, "map")
        XCTAssertEqual(a.queuedEvents[0].reference_kind, "template")
        let context = a.captureContext()
        a.captured(reference: context); a.captured(reference: context)
        XCTAssertEqual(a.queuedEvents.filter { $0.event_name == "reference_used" }.count, 1)
        XCTAssertEqual(a.queuedEvents.filter { $0.event_name == "capture_completed" }.count, 2)
        XCTAssertEqual(a.queuedEvents.last?.reference_use_id, context?.reference_use_id)
        a.referenceLoaded(reference("pose-2")); XCTAssertEqual(a.queuedEvents.count, 4)
    }
    func testReopeningCameraCreatesNewUseAndCaptureSnapshotSurvivesSwitch() {
        let a = makeAnalytics(); a.cameraOpened(); a.referenceLoaded(reference())
        let original = a.captureContext(); a.referenceLoaded(reference("pose-2"))
        a.captured(reference: original)
        XCTAssertEqual(a.queuedEvents.last?.target_id, "pose-1")
        a.cameraClosed(); a.cameraOpened(); a.referenceLoaded(reference())
        XCTAssertNotEqual(a.queuedEvents.last?.reference_use_id, original?.reference_use_id)
    }
    func testAccountQueuesNeverReattributeOldEvents() {
        let a = makeAnalytics(), one = UUID(), two = UUID()
        a.bind(userID: one); a.record(.init("user_profile_viewed", type: "profile", target: UUID().uuidString))
        a.bind(userID: two); XCTAssertTrue(a.queuedEvents.isEmpty)
        a.bind(userID: one); XCTAssertEqual(a.queuedEvents.count, 1)
        a.eraseCurrentAccount(); XCTAssertTrue(a.queuedEvents.isEmpty)
    }
    func testPendingSavesRemainBoundToTheirOriginalAccount() {
        let a = makeAnalytics(), one = UUID(), two = UUID()
        a.bind(userID: one); a.save(reference(), active: true)
        XCTAssertTrue(a.hasPendingSaves)
        a.bind(userID: two); XCTAssertFalse(a.hasPendingSaves)
        a.bind(userID: one); XCTAssertTrue(a.hasPendingSaves)
        a.eraseAccount(one); XCTAssertFalse(a.hasPendingSaves)
    }
    func testMapEntryIsPreservedForPreviouslySavedReference() {
        let a = makeAnalytics(); var item = reference(); item.source = .saved
        a.prepare(entry: "map"); a.cameraOpened(); a.referenceLoaded(item)
        XCTAssertEqual(a.queuedEvents.first?.entry_point, "map")
    }
    func testEventPayloadHasNoImagePathOrArbitraryPersonalProperties() throws {
        let a = makeAnalytics(); a.cameraOpened()
        a.referenceLoaded(ReferenceItem(id: UUID().uuidString, source: .local, displayName: "private filename", imageLocation: "/private/photo.jpg", isSaved: false, createdAt: Date(), photoAssetLocalIdentifier: "private-asset-id"))
        let data = try JSONEncoder().encode(a.queuedEvents[0]), text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("private")); XCTAssertEqual(a.queuedEvents[0].reference_kind, "self_uploaded")
    }
    func testBuiltinTemplateEventsCountEveryExplicitActionAndKeepVisitorIdentity() throws {
        let a = makeAnalytics()
        a.recordBuiltinTemplate("template_library_opened", kind: "pose")
        a.recordBuiltinTemplate("template_photo_opened", kind: "pose", referenceID: "hit-pose-01")
        a.recordBuiltinTemplate("template_visit_clicked", kind: "pose", referenceID: "hit-pose-01")
        XCTAssertEqual(a.queuedEvents.map(\.event_name), [
            "template_library_opened", "template_photo_opened", "template_visit_clicked"
        ])
        XCTAssertEqual(a.queuedEvents.map(\.target_id), ["pose", "hit-pose-01", "hit-pose-01"])
        XCTAssertTrue(a.queuedEvents.allSatisfy { $0.visitor_id != nil && $0.template_kind == "pose" })
        XCTAssertEqual(Set(a.queuedEvents.map(\.event_id)).count, 3)
        a.recordBuiltinTemplate("template_photo_opened", kind: "table", referenceID: "hit-pose-01")
        a.recordBuiltinTemplate("template_library_opened", kind: "invalid")
        XCTAssertEqual(a.queuedEvents.count, 3)
    }
    func testBuiltinTemplateEventsUseAuthenticatedIdentityWithoutVisitorID() {
        let a = makeAnalytics()
        a.bind(userID: UUID())
        a.recordBuiltinTemplate("template_visit_clicked", kind: "table", referenceID: "hit-table-06")
        XCTAssertNil(a.queuedEvents.last?.visitor_id)
        XCTAssertEqual(a.queuedEvents.last?.target_id, "hit-table-06")
    }

    func testOfflineRestartRetriesOriginalEventAndDoesNotResendAfterHandoff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = UUID(), firstTransport = OfflineBehaviorTransport()
        let first = BehaviorAnalytics(configuration: nil, directory: directory, startTimer: false, collectionEnabled: true, eventTransport: firstTransport)
        first.bind(userID: owner)
        first.recordBuiltinTemplate("template_visit_clicked", kind: "pose", referenceID: "hit-pose-01")
        let event = try XCTUnwrap(first.queuedEvents.first)
        await first.flush()
        XCTAssertEqual(first.queuedEvents.map(\.event_id), [event.event_id])
        XCTAssertTrue(firstTransport.attempts.isEmpty)

        let transport = OfflineBehaviorTransport()
        let restarted = BehaviorAnalytics(configuration: nil, directory: directory, startTimer: false, collectionEnabled: true, eventTransport: transport)
        restarted.bind(userID: owner)
        XCTAssertEqual(restarted.queuedEvents.map(\.event_id), [event.event_id])
        XCTAssertEqual(restarted.queuedEvents.first?.occurred_at, event.occurred_at)
        transport.ready = true; transport.result = .retry
        await restarted.flush()
        XCTAssertEqual(restarted.queuedEvents.map(\.event_id), [event.event_id])
        transport.result = .queued
        await restarted.flush(); await restarted.flush()
        XCTAssertEqual(transport.attempts, [event.event_id, event.event_id])
        XCTAssertEqual(transport.delivered, [event.event_id])
        XCTAssertTrue(restarted.queuedEvents.isEmpty)

        let afterHandoff = BehaviorAnalytics(configuration: nil, directory: directory, startTimer: false, collectionEnabled: true, eventTransport: OfflineBehaviorTransport())
        afterHandoff.bind(userID: owner)
        XCTAssertTrue(afterHandoff.queuedEvents.isEmpty)
    }

    func testOfflineWithdrawalPersistsEmptyQueueAndCannotBypassReleaseGate() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = UUID(), transport = OfflineBehaviorTransport()
        let a = BehaviorAnalytics(configuration: nil, directory: directory, startTimer: false, collectionEnabled: true, eventTransport: transport)
        a.bind(userID: owner)
        a.recordBuiltinTemplate("template_visit_clicked", kind: "pose", referenceID: "hit-pose-01")
        a.applyCombinedConsent(for: UUID(), allowed: false)
        XCTAssertEqual(a.queuedEvents.count, 1)
        a.applyCombinedConsent(for: owner, allowed: false)
        XCTAssertFalse(a.collectionEnabled)
        XCTAssertTrue(a.queuedEvents.isEmpty)
        XCTAssertTrue(transport.stopped)
        XCTAssertEqual(transport.erased, ["account:\(owner.uuidString.lowercased())"])
        transport.ready = true
        await a.flush()
        XCTAssertTrue(transport.attempts.isEmpty)

        let restarted = BehaviorAnalytics(configuration: nil, directory: directory, startTimer: false, eventTransport: transport)
        restarted.bind(userID: owner)
        restarted.applyCombinedConsent(for: owner, allowed: true)
        XCTAssertFalse(restarted.collectionEnabled)
        restarted.recordBuiltinTemplate("template_visit_clicked", kind: "pose", referenceID: "hit-pose-01")
        await restarted.flush()
        XCTAssertTrue(restarted.queuedEvents.isEmpty)
        XCTAssertTrue(transport.attempts.isEmpty)
    }
}
