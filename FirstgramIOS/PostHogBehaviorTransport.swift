import Foundation
#if canImport(PostHog)
import PostHog
#endif

enum BehaviorDeliveryResult { case queued, rejected, retry }

/// Explicitly authorized local test builds only; ordinary Debug and Release stay off.
enum StagingAnalyticsTestPolicy {
    static func permits(isDebug: Bool, bundleID: String?, info: [String: Any]) -> Bool {
        isDebug && bundleID == "app.firstgram.snap.dev"
            && info["FIRSTGRAM_ANALYTICS_TEST_COLLECTION"] as? String == "YES"
            && info["SUPABASE_URL"] as? String == "https://ogqstbrygfcluvlgekck.supabase.co"
    }
}

/// Provider boundary: callers continue to use BehaviorAnalytics only.
@MainActor
protocol BehaviorEventTransport: AnyObject {
    func start() -> Bool
    func captureBatch(_ events: [BehaviorEvent], accountID: UUID?) async -> [UUID: BehaviorDeliveryResult]
    func flush()
    func stop()
    func discardPending(identity: String) -> Bool
}

struct PostHogBehaviorPayload {
    let distinctID: String
    let name: String
    let timestamp: Date
    let properties: [String: Any]
    static let allowedProperties: Set<String> = [
        "event_id", "target_type", "target_id", "entry_point", "reference_kind",
        "reference_use_id", "reference_subtype", "creative_id", "template_kind",
        "session_id", "app_version", "schema_version", "foreground_seconds",
        "rejected_count", "retry_count", "overflow_count", "operation", "result_code",
        "duration_ms", "actor_type", "analytics_environment", "$insert_id", "$process_person_profile", "$geoip_disable"
    ]
    static let names: Set<String> = [
        "user_profile_viewed", "reference_used", "capture_completed", "pic_saved", "pic_unsaved",
        "template_library_opened", "template_photo_opened", "template_visit_clicked",
        "template_photo_exposed", "foreground_started", "foreground_increment",
        "queue_health", "purchase_started",
        "operation_result", "ad_impression", "ad_visit_clicked"
    ]
    init?(_ event: BehaviorEvent, accountID: UUID?) {
        guard Self.names.contains(event.event_name),
              let identity = accountID ?? event.visitor_id,
              let date = ISO8601DateFormatter().date(from: event.occurred_at),
              let data = try? JSONEncoder().encode(event),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        distinctID = "\(accountID == nil ? "visitor" : "account"):\(identity.uuidString.lowercased())"
        name = event.event_name
        timestamp = date
        var properties = json.filter { Self.allowedProperties.contains($0.key) }
        properties["actor_type"] = accountID == nil ? "visitor" : "account"
        properties["analytics_environment"] = Bundle.main.bundleIdentifier == "app.firstgram.snap.dev"
            ? "staging_test" : "production"
        properties["$insert_id"] = event.event_id.uuidString.lowercased()
        properties["$process_person_profile"] = false
        properties["$geoip_disable"] = true
        // Our session_id is authoritative. Do not substitute SDK session timing.
        self.properties = properties
    }
}

@MainActor
final class PostHogBehaviorTransport: BehaviorEventTransport {
    static func isExplicitlyConfigured(provider: String, token: String, host: String) -> Bool {
        provider == "posthog" &&
            token.range(of: "^phc_[A-Za-z0-9]+$", options: .regularExpression) != nil &&
            ["https://us.i.posthog.com", "https://eu.i.posthog.com"].contains(host)
    }

    // Select PostHog only when its project configuration is complete; otherwise
    // BehaviorAnalytics uses its controlled Supabase ingestion path.
    static var bundled: BehaviorEventTransport? {
        let token = Bundle.main.object(forInfoDictionaryKey: "POSTHOG_PROJECT_TOKEN") as? String ?? ""
        let host = Bundle.main.object(forInfoDictionaryKey: "POSTHOG_HOST") as? String ?? ""
        let provider = Bundle.main.object(forInfoDictionaryKey: "FIRSTGRAM_ANALYTICS_PROVIDER") as? String ?? "first_party"
        // An intentionally unconfigured provider selects BehaviorAnalytics' controlled
        // Supabase path. This keeps provider-disabled staging useful without silently
        // dropping events or pretending that PostHog accepted them.
        guard isExplicitlyConfigured(provider: provider, token: token, host: host) else {
            return nil
        }
        return PostHogBehaviorTransport(token: token, host: host)
    }
    private let token: String
    private let host: String
    private var generation = UUID()
    private var started = false
    private var purgeBlocked = false
    private var storage: PostHogPendingStorage? {
        guard token.range(of: "^phc_[A-Za-z0-9]+$", options: .regularExpression) != nil,
              let bundleID = Bundle.main.bundleIdentifier else { return nil }
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(bundleID).appendingPathComponent(token)
        return PostHogPendingStorage(root: root)
    }
    init(token: String, host: String) { self.token = token; self.host = host }
    func start() -> Bool {
        guard !purgeBlocked, token.range(of: "^phc_[A-Za-z0-9]+$", options: .regularExpression) != nil,
              ["https://us.i.posthog.com", "https://eu.i.posthog.com"].contains(host) else { return false }
        // Complete any interrupted privacy erasure before SDK setup can transmit files.
        do { try storage?.finishErasure() } catch { purgeBlocked = true; return false }
        #if canImport(PostHog)
        if started { PostHogSDK.shared.optIn(); return true }
        let config = PostHogConfig(projectToken: token, host: host)
        config.captureApplicationLifecycleEvents = false
        config.captureScreenViews = false
        config.captureElementInteractions = false
        config.enableSwizzling = false
        config.sessionReplay = false
        config.errorTrackingConfig.autoCapture = false
        config.surveys = false
        config.preloadFeatureFlags = false
        config.sendFeatureFlagEvent = false
        config.personProfiles = .never
        config.setDefaultPersonProperties = false
        config.maxQueueSize = 2000
        config.flushAt = 2000
        config.maxRetries = Int.max
        config.setBeforeSend { event in
            guard PostHogBehaviorPayload.names.contains(event.event),
                  event.properties["event_id"] != nil else { return nil }
            // Strip SDK device/OS/locale/screen/session metadata as well as arbitrary fields.
            event.properties = event.properties.filter { PostHogBehaviorPayload.allowedProperties.contains($0.key) }
            return event
        }
        PostHogSDK.shared.setup(config)
        PostHogSDK.shared.optIn()
        started = true
        return true
        #else
        return false
        #endif
    }
    func captureBatch(_ events: [BehaviorEvent], accountID: UUID?) async -> [UUID: BehaviorDeliveryResult] {
        var results = Dictionary(uniqueKeysWithValues: events.map { ($0.event_id, BehaviorDeliveryResult.retry) })
        guard !events.isEmpty, started, let storage else { return results }
        let epoch = generation
        do {
            // Read each queued file once per batch, away from the UI executor.
            let before = try await Task.detached(priority: .utility) { try storage.snapshot() }.value
            guard started, epoch == generation else { return results }
            var slots = max(0, 1900 - before.fileCount)
            var handedOff: [(UUID, String)] = []
            for event in events {
                guard let payload = PostHogBehaviorPayload(event, accountID: accountID) else {
                    results[event.event_id] = .rejected
                    continue
                }
                if before.contains(eventID: event.event_id, identity: payload.distinctID) {
                    results[event.event_id] = .queued
                    continue
                }
                guard slots > 0 else { continue }
                #if canImport(PostHog)
                PostHogSDK.shared.capture(payload.name, distinctId: payload.distinctID,
                                          properties: payload.properties, timestamp: payload.timestamp)
                slots -= 1
                handedOff.append((event.event_id, payload.distinctID))
                #endif
            }
            if !handedOff.isEmpty {
                let after = try await Task.detached(priority: .utility) { try storage.snapshot() }.value
                guard started, epoch == generation else {
                    return Dictionary(uniqueKeysWithValues: events.map { ($0.event_id, .retry) })
                }
                for (id, identity) in handedOff where after.contains(eventID: id, identity: identity) {
                    results[id] = .queued
                }
            }
        } catch { /* Keep the durable application copy when handoff cannot be proven. */ }
        return results
    }
    func flush() {
        #if canImport(PostHog)
        if started { PostHogSDK.shared.flush() }
        #endif
    }
    func stop() {
        generation = UUID()
        #if canImport(PostHog)
        if started { PostHogSDK.shared.optOut(); PostHogSDK.shared.close(); started = false }
        #endif
    }
    func discardPending(identity: String) -> Bool {
        generation = UUID()
        // SDK reset() does not clear its event queue. Stop it and selectively erase
        // only matching records using the pinned 3.59.0 disk format.
        #if canImport(PostHog)
        if started { PostHogSDK.shared.optOut(); PostHogSDK.shared.close(); started = false }
        #endif
        do {
            try storage?.requestErasure(identity: identity)
            purgeBlocked = false
            return true
        } catch {
            purgeBlocked = true
            return false
        }
    }
}

/// Compatibility boundary for PostHog 3.59.0, which lacks a public selective queue purge.
/// Erasure requires the SDK to be stopped. Handoff inspection is read-only.
/// Keep the exact package pin when changing this code.
struct PostHogPendingStorage: Sendable {
    let root: URL
    private var journal: URL { root.appendingPathComponent("firstgram.pending-erasure.json") }
    private var queue: URL { root.appendingPathComponent("posthog.queueFolder.uuid") }
    private func queueFiles() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: queue.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: queue, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    }
    struct Snapshot: Sendable {
        let fileCount: Int
        let identities: [String: Set<UUID>]
        func contains(eventID: UUID, identity: String) -> Bool {
            identities[identity]?.contains(eventID) == true
        }
    }
    func snapshot() throws -> Snapshot {
        let files = try queueFiles()
        var identities: [String: Set<UUID>] = [:]
        for file in files {
            do {
                let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true,
                      let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if let identity = object["distinct_id"] as? String,
                   let properties = object["properties"] as? [String: Any],
                   let rawID = properties["event_id"] as? String, let id = UUID(uuidString: rawID) {
                    identities[identity, default: []].insert(id)
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                // A concurrent SDK flush removed this record; do not acknowledge it.
                continue
            }
        }
        return Snapshot(fileCount: files.count, identities: identities)
    }
    var hasCapacity: Bool { get throws { try queueFiles().count < 1900 } }
    func contains(eventID: UUID, identity: String) throws -> Bool {
        for file in try queueFiles() {
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
            // A concurrent SDK flush can remove a file; a failed read leaves our copy queued.
            guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let properties = object["properties"] as? [String: Any]
            if object["distinct_id"] as? String == identity,
               let storedID = properties?["event_id"] as? String,
               UUID(uuidString: storedID) == eventID { return true }
        }
        return false
    }
    func requestErasure(identity: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var pending = try pendingIdentities()
        pending.insert(identity)
        try JSONEncoder().encode(Array(pending)).write(to: journal, options: .atomic)
        try finishErasure()
    }
    private func pendingIdentities() throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: journal.path) else { return [] }
        return Set(try JSONDecoder().decode([String].self, from: Data(contentsOf: journal)))
    }
    func finishErasure() throws {
        let pending = try pendingIdentities()
        guard !pending.isEmpty else { return }
        let queue = root.appendingPathComponent("posthog.queueFolder.uuid")
        if FileManager.default.fileExists(atPath: queue.path) {
            for file in try FileManager.default.contentsOfDirectory(at: queue, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
                let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true,
                      let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
                      let identity = object["distinct_id"] as? String else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if pending.contains(identity) { try FileManager.default.removeItem(at: file) }
            }
        }
        try FileManager.default.removeItem(at: journal)
    }
}
