import Foundation
import UIKit
import Combine
import Supabase

struct BehaviorEvent: Codable, Identifiable {
    let event_id: UUID
    let event_name: String
    var occurred_at: String
    let target_type: String
    var target_id: String
    let entry_point: String
    var reference_kind: String?
    var reference_use_id: UUID?
    var reference_subtype: String?
    var creative_id: UUID?
    var visitor_id: UUID? = nil
    var template_kind: String? = nil
    var session_id: UUID? = nil
    var app_version: String? = nil
    var schema_version: Int? = nil
    var foreground_seconds: Double? = nil
    var rejected_count: Int? = nil
    var retry_count: Int? = nil
    var overflow_count: Int? = nil
    var transaction_id: String? = nil
    var operation: String? = nil
    var result_code: String? = nil
    var duration_ms: Double? = nil
    var id: UUID { event_id }
    init(_ name: String, type: String, target: String, entry: String = "unknown",
         kind: String? = nil, useID: UUID? = nil, creative: UUID? = nil) {
        event_id = UUID(); event_name = name; occurred_at = ISO8601DateFormatter().string(from: Date())
        target_type = type; target_id = target; entry_point = entry
        reference_kind = kind; reference_use_id = useID; creative_id = creative
    }
    func at(_ date: Date) -> BehaviorEvent {
        var copy = self; copy.occurred_at = ISO8601DateFormatter().string(from: date); return copy
    }
}

struct BrandTemplate: Codable, Identifiable, Equatable, Hashable {
    let template_id: UUID
    let creative_id: UUID
    let campaign_id: UUID
    let revision: Int
    let kind: String
    let tags: [String]
    let image_url: URL
    let destination_url: URL?
    let starts_at: Date
    let ends_at: Date
    var id: UUID { creative_id }
    var isActive: Bool { starts_at <= Date() && Date() < ends_at }
}

@MainActor
final class BehaviorAnalytics: ObservableObject {
    static let shared: BehaviorAnalytics = {
        // Even an authorized staging build must wait for a current account grant.
        return BehaviorAnalytics(collectionEnabled: false)
    }()
    @Published private(set) var templates: [BrandTemplate] = []
    @Published private(set) var savedTemplates: [BrandTemplate] = []
    private(set) var savedReferenceIDs: [String] = []
    private(set) var userID: UUID?
    private var queue: [BehaviorEvent] = []
    private var expiryTask: Task<Void, Never>?
    private var sending = false
    private var persistTask: Task<Void, Never>?
    private var generation = UUID()
    private var loaded = false
    private let wallNow: () -> Date
    private let uptimeNow: () -> TimeInterval
    private var sessionID = UUID()
    private var backgroundUptime: TimeInterval?
    private var foregroundUptime: TimeInterval?
    private var foregroundDate: Date?
    private var isForeground = false
    // Enable only after notice/version/legal-basis review; no App copy is added.
    var collectionEnabled: Bool { didSet { if !collectionEnabled { eventTransport?.stop() } } }
    private let eventTransport: BehaviorEventTransport?
    private(set) var rejectedCount = 0
    private(set) var retryCount = 0
    private(set) var overflowCount = 0
    private var exposed = Set<String>()
    private var browseID = UUID()
    private var visitorID: UUID {
        if let stored = UserDefaults.standard.string(forKey: "growth-visitor-id"),
           let value = UUID(uuidString: stored) { return value }
        let value = UUID()
        UserDefaults.standard.set(value.uuidString, forKey: "growth-visitor-id")
        return value
    }
    private let configuration: SocialConfiguration?
    private let storageDirectory: URL
    var queuedEvents: [BehaviorEvent] { queue }
    private lazy var client = configuration?.makeClient()
    private let encoder = JSONEncoder()
    private let decoder = SocialConfiguration.makeDecoder()
    private var timer: Timer?
    private var lastCatalogRefresh = Date.distantPast
    private var activeReference: BehaviorEvent?
    private var activeKey: String?
    private var cameraVisible = false
    private var entryPoint = "unknown"
    private var contextTags: [String] = []
    private var contextPost: UUID?
    private var pendingSaveChanges: [SaveChange] = []
    private var saveRevision = UUID()
    var hasPendingSaves: Bool { !pendingSaveChanges.isEmpty }
    var saveStateRevision: UUID { saveRevision }
    var onCatalogChanged: (() -> Void)?
    private var file: URL {
        storageDirectory.appendingPathComponent("behavior-\(userID?.uuidString ?? "guest").json")
    }
    init(configuration: SocialConfiguration? = .bundled, directory: URL? = nil, startTimer: Bool = true, collectionEnabled: Bool = false, wallNow: @escaping () -> Date = Date.init, uptimeNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, eventTransport: BehaviorEventTransport? = nil) {
        self.eventTransport = eventTransport ?? PostHogBehaviorTransport.bundled
        self.configuration = configuration
        self.collectionEnabled = collectionEnabled
        self.wallNow = wallNow; self.uptimeNow = uptimeNow
        storageDirectory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        if startTimer {
            timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.checkpointForeground()
                    await self?.flush()
                    if let self, Date().timeIntervalSince(self.lastCatalogRefresh) > 300 { await self.refreshCatalog() }
                }
            }
        }
    }
    func bind(userID: UUID?) {
        guard !loaded || self.userID != userID else { return }
        checkpointForeground()
        persistTask?.cancel(); persistTask = nil
        if loaded { persist() }
        eventTransport?.stop() // Invalidate any suspended provider batch before switching identities.
        sessionID = UUID(); exposed = []
        self.userID = userID; generation = UUID(); expiryTask?.cancel(); templates = []; savedTemplates = []; savedReferenceIDs = []
        activeReference = nil; activeKey = nil; contextTags = []; contextPost = nil
        if let data = try? Data(contentsOf: file), let pending = try? JSONDecoder().decode(Pending.self, from: data) {
            queue = Array(pending.events.suffix(2000)); pendingSaveChanges = Array(pending.saves.suffix(200))
            rejectedCount = pending.rejected ?? 0; retryCount = pending.retries ?? 0; overflowCount = pending.overflow ?? 0
        } else { queue = []; pendingSaveChanges = []; rejectedCount = 0; retryCount = 0; overflowCount = 0 }
        loaded = true
        if isForeground { foregroundUptime = uptimeNow(); foregroundDate = wallNow(); recordForegroundStart(at: wallNow()) }
        Task { await refreshCatalog(); await flush() }
    }
    func eraseAccount(_ deletedUserID: UUID?) {
        let providerIdentity = deletedUserID.map { "account:\($0.uuidString.lowercased())" }
            ?? "visitor:\(visitorID.uuidString.lowercased())"
        if eventTransport?.discardPending(identity: providerIdentity) == false { collectionEnabled = false }
        if deletedUserID == userID {
            persistTask?.cancel(); persistTask = nil
            generation = UUID(); sessionID = UUID()
            queue = []; pendingSaveChanges = []; activeReference = nil; activeKey = nil
            rejectedCount = 0; retryCount = 0; overflowCount = 0
            foregroundUptime = nil; foregroundDate = nil
        }
        let identity = deletedUserID?.uuidString ?? "guest"
        try? FileManager.default.removeItem(at: storageDirectory.appendingPathComponent("behavior-\(identity).json"))
        try? FileManager.default.removeItem(at: storageDirectory.appendingPathComponent("BrandReferences/\(identity)"))
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("growth-imported:\(identity):") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
    func eraseCurrentAccount() { eraseAccount(userID) }
    func hasPendingAnalyticsWithdrawal(for accountID: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: "analytics-local-withdrawal:\(accountID.uuidString.lowercased()):pending")
    }

    func confirmAnalyticsWithdrawal(for accountID: UUID) {
        UserDefaults.standard.removeObject(forKey: "analytics-local-withdrawal:\(accountID.uuidString.lowercased()):pending")
    }

    func applyCombinedConsent(for accountID: UUID, allowed: Bool, userInitiatedGrant: Bool = false, userInitiatedWithdrawal: Bool = false) {
        guard userID == accountID else { return }
        let withdrawalKey = "analytics-local-withdrawal:\(accountID.uuidString.lowercased())"
        if !allowed {
            UserDefaults.standard.set(true, forKey: withdrawalKey)
            if userInitiatedWithdrawal { UserDefaults.standard.set(true, forKey: withdrawalKey + ":pending") }
            collectionEnabled = false
            generation = UUID()
            persistTask?.cancel(); persistTask = nil
            queue = []; pendingSaveChanges = pendingSaveChanges.map { $0.withoutAnalytics }
            activeReference = nil; sessionID = UUID(); exposed = []
            foregroundUptime = nil; foregroundDate = nil
            persist()
            _ = eventTransport?.discardPending(identity: "account:\(accountID.uuidString.lowercased())")
            return
        }
        // A cached/server grant cannot undo an offline withdrawal after restart.
        // Only a successful, explicit new grant may clear this barrier.
        if userInitiatedGrant {
            UserDefaults.standard.removeObject(forKey: withdrawalKey)
            confirmAnalyticsWithdrawal(for: accountID)
        }
        guard !UserDefaults.standard.bool(forKey: withdrawalKey) else { return }
        // Legal/provider release review is a separate gate; a checkbox cannot bypass it.
        #if DEBUG
        let testBuild = StagingAnalyticsTestPolicy.permits(isDebug: true, bundleID: Bundle.main.bundleIdentifier, info: Bundle.main.infoDictionary ?? [:])
        #else
        let testBuild = false
        #endif
        let wasEnabled = collectionEnabled
        collectionEnabled = testBuild || Bundle.main.object(forInfoDictionaryKey: "FIRSTGRAM_ANALYTICS_COLLECTION_REVIEWED") as? String == "YES"
        if !wasEnabled && collectionEnabled && isForeground {
            foregroundUptime = uptimeNow(); foregroundDate = wallNow()
            recordForegroundStart(at: wallNow())
        }
    }
    func resetVisitor() async -> Bool {
        guard userID == nil else { return false }
        let old = visitorID
        if configuration != nil {
            do { let _: Bool = try await request(ResetRequest(visitor_id: old)) }
            catch { return false } // Do not claim remote erasure while offline.
        }
        eraseAccount(nil)
        UserDefaults.standard.set(UUID().uuidString, forKey: "growth-visitor-id")
        loaded = false; bind(userID: nil)
        return true
    }
    func beginTemplateBrowse(kind: String) {
        browseID = UUID(); exposed = []
        recordBuiltinTemplate("template_library_opened", kind: kind)
    }
    func markBrandExposure(_ template: BrandTemplate) {
        guard exposed.insert("brand:\(template.creative_id)").inserted else { return }
        adEvent("ad_impression", template: template, entry: "home_template")
    }
    func markTemplateExposure(kind: String, referenceID: String) {
        guard exposed.insert("\(browseID):\(referenceID)").inserted else { return }
        recordTemplateInteraction("template_photo_exposed", kind: kind, referenceID: referenceID)
    }

    static func isOfficialReference(_ referenceID: String) -> Bool {
        referenceID.range(of: "^official-[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}-[0-9a-f]{64}$", options: .regularExpression) != nil
    }

    @discardableResult
    func recordTemplateInteraction(_ name: String, kind: String, referenceID: String) -> Bool {
        if referenceID.hasPrefix("official-") {
            guard ["pose", "table"].contains(kind),
                  ["template_photo_opened", "template_photo_exposed", "template_visit_clicked"].contains(name),
                  Self.isOfficialReference(referenceID) else { return false }
            var event = BehaviorEvent(name, type: "template", target: referenceID, entry: "home_template", kind: "template")
            event.template_kind = kind
            return record(event)
        }
        return recordBuiltinTemplate(name, kind: kind, referenceID: referenceID)
    }
    func foregroundChanged(_ active: Bool) {
        guard active != isForeground else { return }
        if !loaded { bind(userID: userID) }
        let uptime = uptimeNow()
        if active {
            if let backgroundUptime, uptime - backgroundUptime > 1800 { sessionID = UUID() }
            isForeground = true; foregroundUptime = uptime; foregroundDate = wallNow()
            recordForegroundStart(at: wallNow())
        } else {
            checkpointForeground(); isForeground = false; backgroundUptime = uptime
            foregroundUptime = nil; foregroundDate = nil; persist()
        }
    }
    private func recordForegroundStart(at date: Date = Date()) {
        var event = BehaviorEvent("foreground_started", type: "unknown", target: "app")
        event = event.at(date); record(event)
    }
    private func checkpointQuality() {
        guard collectionEnabled, rejectedCount + retryCount + overflowCount > 0 else { return }
        var event = BehaviorEvent("queue_health", type: "unknown", target: "app")
        event.rejected_count = rejectedCount; event.retry_count = retryCount; event.overflow_count = overflowCount
        if record(event) { rejectedCount = 0; retryCount = 0; overflowCount = 0; persist() }
    }
    func checkpointForeground() {
        checkpointQuality()
        guard isForeground, let previous = foregroundUptime, let date = foregroundDate else { return }
        let current = uptimeNow()
        let elapsed = max(0, current - previous)
        // Monotonic duration; wall-clock changes never manufacture duration.
        for slice in ForegroundTimeline.split(start: date, elapsed: elapsed) {
            if slice.beginsDay { recordForegroundStart(at: slice.start) }
            var event = BehaviorEvent("foreground_increment", type: "unknown", target: "app").at(slice.start)
            event.foreground_seconds = slice.seconds; record(event)
        }
        foregroundUptime = current; foregroundDate = wallNow(); persist()
    }
    func prepare(entry: String) { entryPoint = entry }
    func cameraOpened() {
        // Loading the queue rotates the session and clears reference state.
        // Finish it before the first camera reference is recorded.
        if !loaded { bind(userID: userID) }
        cameraVisible = true; activeReference = nil; activeKey = nil
    }
    func cameraClosed() { cameraVisible = false; activeReference = nil; activeKey = nil }
    func referenceLoaded(_ item: ReferenceItem?) {
        guard cameraVisible else { return }
        guard let item else { activeReference = nil; activeKey = nil; return }
        contextTags = item.brandTemplate?.tags ?? []; contextPost = item.sourcePostID
        let creative = item.brandTemplate?.creative_id
        let key = "\(item.id)|\(creative?.uuidString ?? "")"
        guard activeKey != key else { return }
        activeKey = key
        let official = Self.isOfficialReference(item.id)
        let kind = item.sourcePostID != nil ? "post" : (official || item.brandTemplate != nil || item.imageLocation.hasPrefix("bundle:") || item.imageLocation.hasPrefix("kit:") ? "template" :
            (item.source == .local || item.imageLocation.hasPrefix("memory:") || item.imageLocation.hasPrefix("photo:") ? "self_uploaded" : "unknown"))
        let target = item.sourcePostID?.uuidString ?? item.brandTemplate?.template_id.uuidString ?? item.id
        let point = entryPoint == "unknown" && item.source == .saved ? "saved" : entryPoint
        var event = BehaviorEvent("reference_used", type: kind, target: target, entry: point, kind: kind, useID: UUID(), creative: creative)
        event.reference_subtype = item.brandTemplate != nil ? "brand" : (item.imageLocation.hasPrefix("kit:") ? "creator_kit" : (item.imageLocation.hasPrefix("bundle:") ? "builtin" : nil))
        if official {
            event.reference_subtype = "official"
            event.template_kind = item.analysisMode == .noAnalysis ? "table" : "pose"
        }
        if BuiltInTemplateCatalog.poseReferenceIDs.contains(item.id) { event.template_kind = "pose" }
        if BuiltInTemplateCatalog.tableReferenceIDs.contains(item.id) { event.template_kind = "table" }
        event.session_id = sessionID
        activeReference = event; record(event)
    }
    func captureContext() -> BehaviorEvent? {
        if let activeReference { return activeReference }
        var event = BehaviorEvent("reference_used", type: "unknown", target: "none")
        event.session_id = sessionID; return event
    }
    func captured(reference: BehaviorEvent?) {
        guard reference?.session_id == sessionID else { return }
        var event = BehaviorEvent("capture_completed", type: reference?.target_type ?? "unknown", target: reference?.target_id ?? "none",
            entry: reference?.entry_point ?? "unknown", kind: reference?.reference_kind ?? "unknown",
            useID: reference?.reference_use_id, creative: reference?.creative_id)
        event.reference_subtype = reference?.reference_subtype
        event.template_kind = reference?.template_kind
        record(event)
    }
    @discardableResult
    func record(_ input: BehaviorEvent) -> Bool {
        guard collectionEnabled else { return true }
        if !loaded { bind(userID: userID) }
        var event = input
        event.session_id = event.session_id ?? sessionID
        event.app_version = event.app_version ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        event.schema_version = 2
        event.visitor_id = userID == nil ? visitorID : nil
        if event.reference_kind == "self_uploaded" || event.target_type == "self_uploaded" { event.target_id = "none" }
        queue.append(event)
        if queue.count > 2000 { let n = queue.count - 2000; overflowCount += n; queue.removeFirst(n) }
        let saved = persist()
        if queue.count >= 20 { Task { await flush() } }
        return saved
    }
    @discardableResult
    func recordBuiltinTemplate(_ name: String, kind: String, referenceID: String? = nil) -> Bool {
        guard ["pose", "table"].contains(kind) else { return false }
        let allowedIDs = kind == "pose"
            ? BuiltInTemplateCatalog.poseReferenceIDs
            : BuiltInTemplateCatalog.tableReferenceIDs
        if name == "template_library_opened" {
            guard referenceID == nil else { return false }
        } else {
            guard ["template_photo_opened", "template_visit_clicked", "template_photo_exposed"].contains(name),
                  let referenceID, allowedIDs.contains(referenceID) else { return false }
        }
        let target = referenceID ?? kind
        var event = BehaviorEvent(name, type: "template", target: target, entry: "home_template", kind: "template")
        event.template_kind = kind
        if userID == nil { event.visitor_id = visitorID }
        return record(event)
    }
    struct ReceiptContext {
        let owner: UUID; let session: UUID; let version: String
    }
    func receiptContext() -> ReceiptContext? {
        guard collectionEnabled, let userID else { return nil }
        return .init(owner: userID, session: sessionID, version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")
    }
    @discardableResult
    func purchaseStarted(productID: String) -> ReceiptContext? {
        guard productID.hasPrefix("app.firstgram.snap.fcoin."), let context = receiptContext() else { return nil }
        record(.init("purchase_started", type: "unknown", target: productID))
        return context
    }
    func purchaseReceipt(productID: String, transactionID: String?, context: ReceiptContext?) {
        guard let context, userID == context.owner, let transactionID, !transactionID.isEmpty, transactionID.count <= 128 else { return }
        var event = BehaviorEvent("purchase_receipt", type: "unknown", target: productID)
        event.transaction_id = transactionID; event.session_id = context.session; event.app_version = context.version
        record(event)
    }
    func postReceipt(postID: UUID, context: ReceiptContext?) {
        guard let context, userID == context.owner else { return }
        var event = BehaviorEvent("post_receipt", type: "post", target: postID.uuidString)
        event.session_id = context.session; event.app_version = context.version; record(event)
    }
    @discardableResult
    func adEvent(_ name: String, template: BrandTemplate, entry: String) -> Bool {
        record(.init(name, type: "template", target: template.template_id.uuidString, entry: entry, creative: template.creative_id))
    }
    func save(_ item: ReferenceItem, active: Bool, importing: Bool = false, entry: String = "saved") {
        if Self.isOfficialReference(item.id) {
            guard !importing else { return }
            var event = BehaviorEvent(active ? "pic_saved" : "pic_unsaved", type: "template", target: item.id, entry: entry, kind: "template")
            event.reference_subtype = "official"
            event.template_kind = item.analysisMode == .noAnalysis ? "table" : "pose"
            record(event)
            return
        }
        guard userID != nil else {
            if !importing, let brand = item.brandTemplate { adEvent(active ? "pic_saved" : "pic_unsaved", template: brand, entry: entry) }
            if !importing, item.brandTemplate == nil {
                let reference = item.id.replacingOccurrences(of: "saved-", with: "")
                let kind = reference.hasPrefix("hit-pose-") ? "pose" : "table"
                let known = kind == "pose" ? BuiltInTemplateCatalog.poseReferenceIDs : BuiltInTemplateCatalog.tableReferenceIDs
                if known.contains(reference) {
                    var event = BehaviorEvent(active ? "pic_saved" : "pic_unsaved", type: "template", target: reference, entry: entry, kind: "template")
                    event.template_kind = kind; record(event)
                }
            }
            return
        }
        let reference = item.brandTemplate?.template_id.uuidString ?? item.id.replacingOccurrences(of: "saved-", with: "")
        if importing {
            let key = "growth-imported:\(userID!.uuidString):\(reference)"
            guard !UserDefaults.standard.bool(forKey: key), !pendingSaveChanges.contains(where: { $0.reference == reference }) else { return }
        }
        saveRevision = UUID()
        pendingSaveChanges.removeAll { $0.reference == reference }
        // The existing import mode changes bookmark state without emitting analytics.
        let change = SaveChange(reference: reference, creative: item.brandTemplate?.creative_id,
                                active: active, importing: importing, entry: entry,
                                session_id: sessionID,
                                app_version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")
        pendingSaveChanges.append(collectionEnabled ? change : change.withoutAnalytics)
        if pendingSaveChanges.count > 200 { pendingSaveChanges.removeFirst() }
        persist(); Task { await flush() }
    }
    func operationResult(_ operation: String, result: String, startedAt: TimeInterval, context: ReceiptContext? = nil) {
        if let context, context.owner != userID { return }
        var event = BehaviorEvent("operation_result", type: "unknown", target: "app")
        event.operation = operation; event.result_code = result
        event.duration_ms = min(86400000, max(0, (ProcessInfo.processInfo.systemUptime - startedAt) * 1000))
        if let context { event.session_id = context.session; event.app_version = context.version }
        record(event)
    }
    func refreshCatalog() async {
        let epoch = generation
        let startedAt = ProcessInfo.processInfo.systemUptime
        lastCatalogRefresh = Date()
        do {
            let body = CatalogRequest(action: "catalog", saved: false, context_tags: contextTags, context_post: contextPost)
            let result: CatalogResponse = try await request(body)
            guard generation == epoch else { return }
            templates = result.templates.filter { $0.isActive }
            scheduleExpiry()
            if userID != nil {
                let revision = saveRevision
                let saved: CatalogResponse = try await request(CatalogRequest(action: "catalog", saved: true))
                guard revision == saveRevision, pendingSaveChanges.isEmpty else { return }
                guard generation == epoch else { return }; savedTemplates = saved.templates
                savedReferenceIDs = saved.saved_references ?? []
            }
            onCatalogChanged?()
            operationResult("catalog", result: "success", startedAt: startedAt)
        } catch {
            guard generation == epoch else { return }
            operationResult("catalog", result: "failed", startedAt: startedAt)
        }
    }
    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard let next = templates.map(\.ends_at).min() else { return }
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.05, next.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            self.templates.removeAll { !$0.isActive }
            self.scheduleExpiry()
        }
    }
    func flush() async {
        guard loaded, !sending else { return }
        persist()
        sending = true; let epoch = generation
        defer { sending = false }
        do {
            for change in pendingSaveChanges {
                do { let _: Bool = try await request(collectionEnabled ? change : change.withoutAnalytics) }
                catch { guard generation == epoch else { return }; retryCount += 1; continue }
                guard generation == epoch else { return }
                if let userID { UserDefaults.standard.set(true, forKey: "growth-imported:\(userID.uuidString):\(change.reference)") }
                pendingSaveChanges.removeAll { $0 == change }; saveRevision = UUID(); persist()
            }
            guard generation == epoch, collectionEnabled else { return }
            if let eventTransport {
                guard eventTransport.start() else { return }
                // Receipts are evidence requests, not successful client-side conversions.
                let receipts = Array(queue.filter { ["purchase_receipt", "post_receipt"].contains($0.event_name) }.prefix(20))
                if !receipts.isEmpty {
                    do {
                        let response: EventResponse = try await request(EventRequest(events: receipts))
                        guard generation == epoch else { return }
                        let rejected = Set(response.rejected?.compactMap(\.event_id) ?? [])
                        rejectedCount += rejected.count; retryCount += response.retryable?.count ?? 0
                        let completed = Set(response.accepted).union(rejected)
                        queue.removeAll { completed.contains($0.event_id) }; persist()
                    } catch {
                        guard generation == epoch else { return }
                        retryCount += receipts.count; persist()
                    }
                }
                // One unavailable receipt must not block unrelated SDK events.
                let batch = Array(queue.filter { !["purchase_receipt", "post_receipt"].contains($0.event_name) }.prefix(20))
                let results = await eventTransport.captureBatch(batch, accountID: userID)
                guard generation == epoch, collectionEnabled else { return }
                for event in batch {
                    switch results[event.event_id] ?? .retry {
                    case .queued:
                        queue.removeAll { $0.event_id == event.event_id }
                    case .rejected:
                        rejectedCount += 1
                        queue.removeAll { $0.event_id == event.event_id }
                    case .retry:
                        retryCount += 1
                    }
                }
                // No suspension occurs while applying the batch; write one
                // complete queue snapshot rather than re-encoding it per event.
                if !batch.isEmpty { persist() }
                eventTransport.flush()
                return
            }
            guard configuration != nil else { return }
            let batch = Array(queue.prefix(20)); guard !batch.isEmpty else { return }
            let response: EventResponse = try await request(EventRequest(events: batch))
            guard generation == epoch else { return }
            let rejected = Set(response.rejected?.compactMap(\.event_id) ?? [])
            rejectedCount += rejected.count; retryCount += response.retryable?.count ?? 0
            let completed = Set(response.accepted).union(rejected)
            queue.removeAll { completed.contains($0.event_id) }; persist()
        } catch { guard generation == epoch else { return }; retryCount += queue.prefix(20).count; persist() }
    }
    private func request<B: Encodable, R: Decodable>(_ body: B) async throws -> R {
        guard let configuration else { throw URLError(.unsupportedURL) }
        let owner = userID, epoch = generation
        var request = URLRequest(url: configuration.baseURL.appendingPathComponent("functions/v1/growth"))
        request.httpMethod = "POST"; request.timeoutInterval = 15
        request.setValue(configuration.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let owner {
            guard let session = try await client?.auth.session, session.user.id == owner else { throw URLError(.userAuthenticationRequired) }
            request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        }
        guard epoch == generation else { throw CancellationError() }
        request.httpBody = try encoder.encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200, data.count < 256_000 else { throw URLError(.badServerResponse) }
        return try decoder.decode(R.self, from: data)
    }
    private func persistSoon() {
        guard persistTask == nil else { return }
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.persistTask = nil; self?.persist()
        }
    }
    @discardableResult
    private func persist() -> Bool {
        guard loaded else { return false }
        do {
            let data = try encoder.encode(Pending(events: queue, saves: pendingSaveChanges, rejected: rejectedCount, retries: retryCount, overflow: overflowCount))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch { return false }
    }
    private struct Pending: Codable { let events: [BehaviorEvent]; let saves: [SaveChange]; let rejected: Int?; let retries: Int?; let overflow: Int? }
    private struct SaveChange: Codable, Equatable {
        var action = "save"; let reference: String; let creative: UUID?; let active: Bool; let importing: Bool; var entry: String? = nil; var session_id: UUID? = nil; var app_version: String? = nil
        var withoutAnalytics: SaveChange {
            .init(reference: reference, creative: creative, active: active, importing: true)
        }
    }
    private struct EventRequest: Encodable { var action = "events"; let events: [BehaviorEvent] }
    private struct EventResponse: Decodable { let accepted: [UUID]; let rejected: [Rejection]?; let retryable: [UUID]? }
    private struct Rejection: Decodable { let event_id: UUID?; let reason: String }
    private struct ResetRequest: Encodable { var action = "reset_visitor"; let visitor_id: UUID }
    private struct CatalogRequest: Encodable { let action: String; let saved: Bool; var context_tags: [String] = []; var context_post: UUID? = nil }
    private struct CatalogResponse: Decodable { let templates: [BrandTemplate]; let saved_references: [String]? }
}

// Saved brand templates retain all three authorized actions after campaign expiry.
final class BrandReferenceActionsViewController: UIViewController {
    private let photo: UIImage
    private let template: BrandTemplate
    private let referenceAction: () -> Void
    private let saveAction: () -> Void
    init(image: UIImage, template: BrandTemplate, reference: @escaping () -> Void, save: @escaping () -> Void) {
        photo = image; self.template = template; referenceAction = reference; saveAction = save
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .black
        let image = UIImageView(image: photo); image.contentMode = .scaleAspectFit; image.translatesAutoresizingMaskIntoConstraints = false
        let controls = UIStackView(); controls.axis = .horizontal; controls.distribution = .fillEqually; controls.translatesAutoresizingMaskIntoConstraints = false
        for (title, selector) in [("reference", #selector(useReference)), ("visit", #selector(visit)), ("save", #selector(save))] {
            let button = UIButton(type: .system); button.setTitle(title, for: .normal); button.addTarget(self, action: selector, for: .touchUpInside)
            if title == "visit" { button.isEnabled = template.destination_url != nil }
            controls.addArrangedSubview(button)
        }
        view.addSubview(image); view.addSubview(controls)
        NSLayoutConstraint.activate([
            image.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), image.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            image.trailingAnchor.constraint(equalTo: view.trailingAnchor), image.bottomAnchor.constraint(equalTo: controls.topAnchor),
            controls.leadingAnchor.constraint(equalTo: view.leadingAnchor), controls.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controls.heightAnchor.constraint(equalToConstant: 64), controls.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        ])
    }
    @objc private func useReference() { referenceAction() }
    @objc private func save() { saveAction() }
    @objc private func visit() {
        guard let url = template.destination_url, url.scheme == "https" else { return }
        guard BehaviorAnalytics.shared.adEvent("ad_visit_clicked", template: template, entry: "saved") else { return }
        UIApplication.shared.open(url)
    }
}
