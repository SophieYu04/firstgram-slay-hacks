import AuthenticationServices
import Foundation
import OSLog
import UIKit

private let socialStorePerformanceLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "app.firstgram.snap",
    category: "social-performance"
)

private enum BookmarkRecommendationRuntime {
    static let enabledKey = "app.firstgram.bookmark-recommendations-enabled"

    static var isEnabled: Bool {
        guard UserDefaults.standard.object(forKey: enabledKey) != nil else {
            return true
        }
        return UserDefaults.standard.bool(forKey: enabledKey)
    }
}

private enum SocialStoreOperationError: Error {
    case timedOut
    case seenUploadFailed
}

@MainActor
final class SocialStore: ObservableObject {
    let isConfigured: Bool
    private let repository: any SocialRepository
    @Published private(set) var authState: SocialAuthState = .unresolved
    @Published private(set) var session: AuthSession?
    @Published private(set) var profileIDState: ProfileIDState = .signedOut
    @Published private(set) var profileIDClaimError: ProfileIDClaimError?
    @Published private(set) var compliancePreferences: CompliancePreferences?
    @Published private(set) var complianceState: ComplianceState = .unresolved
    @Published private(set) var explorePosts: [SocialPost] = []
    @Published private(set) var pendingFeedPosts: [SocialPost] = []
    @Published private(set) var bookmarkReferences: [SocialBookmarkReference]?
    @Published private(set) var profileOverviews: [UUID: SocialProfileOverview] = [:]
    @Published private(set) var profilePostsByUser: [UUID: [SocialPost]] = [:]
    private var profileCursors: [UUID: ProfilePostCursor] = [:]
    private var profileExhausted: Set<UUID> = []
    private var profileFetchedAt: [UUID: Date] = [:]
    private var profileInFlight: Set<UUID> = []
    @Published private(set) var blockedUsers: [BlockedUser] = []
    @Published private(set) var locations: [LocationSummary] = []
    @Published private(set) var locationPosts: [SocialPost] = []
    @Published private(set) var activityFeeds: [ActivityScope: ActivityFeedState] = [:]
    @Published private(set) var locationKitPhotos: [KitMapPhoto] = []
    @Published private(set) var isLoading = false
    @Published private(set) var pendingDrafts: [PostDraft] = []
    @Published private(set) var uploadingDraftIDs: Set<UUID> = []
    @Published private(set) var publishProgress: [UUID: Double] = [:]
    @Published private(set) var failedDraftIDs: Set<UUID> = []
    @Published private(set) var serverAcceptedDraftIDs: Set<UUID> = []
    private let draftStore: PostDraftDiskStore
    private let remoteMediaLoader = BoundedRemoteMediaLoader()
    private var activeDraftUserID: UUID?
    private var acceptedFeedPostsByDraftID: [UUID: AcceptedFeedPostDiskState] = [:]
    private var sessionEpoch: UInt64 = 0
    private var exploreCursor: FeedCursor?
    private var exploreUsesRecommendations = false
    @Published private(set) var feedGeneration = 0
    @Published private(set) var feedPaginationRevision = 0
    private var exploreSessionStartedAt: Date?
    private var pendingExploreReset = false
    private var pendingSeenPostIDs = Set<UUID>()
    private var reportedFeedPostIDs = Set<UUID>()
    private var seenFlushTask: Task<Void, Never>?
    private var seenFlushInFlight: Task<Bool, Never>?
    private var sessionTask: Task<Void, Never>?
    private var publishTasks: [UUID: Task<Void, Never>] = [:]
    private var queuedPublishDrafts: [PostDraft] = []
    private var moderationRefreshTasks: [UUID: Task<Void, Never>] = [:]
    private var imageInFlightTasks: [MediaCacheKey: Task<UIImage?, Never>] = [:]
    private var mediaURLCache: [MediaCacheKey: CachedMediaURL] = [:]
    private var mediaURLInFlightTasks: [MediaCacheKey: Task<URL?, Never>] = [:]
    private var locationLoadGeneration: UInt64 = 0
    private var locationMediaLoadGeneration: UInt64 = 0
    // Account-scoped bookmark authority. Post payloads are only initial hints.
    @Published private var bookmarkStates: [UUID: Bool] = [:]
    @Published private var pendingBookmarkStates: [UUID: Bool] = [:]
    private var hasBookmarkSnapshot = false
    private var bookmarkMutationRevision: UInt64 = 0
    private var bookmarkLoadRequest: UUID?
    private var bookmarkToggleInFlight: Set<UUID> = []
    @Published private(set) var flowerToggleInFlight: Set<UUID> = []
    private var desiredFlowerStates: [UUID: Bool] = [:]
    private var followToggleInFlight: Set<UUID> = []
    private var blockInFlight: Set<UUID> = []
    private var profileLoadRequests: [UUID: UUID] = [:]
    private let maximumConcurrentPublishes = 3

    init() {
        let draftStore = PostDraftDiskStore()
        self.draftStore = draftStore
        if let client = SupabaseClientProvider.bundled {
            isConfigured = true
            repository = SupabaseSocialRepository(client: client)
        } else {
            isConfigured = false
            repository = EmptySocialRepository()
        }
        draftStore.deleteLegacyFiles()
        observeSession()
    }

    init(
        repository: any SocialRepository,
        isConfigured: Bool = true,
        pendingDrafts: [PostDraft] = [],
        serverAcceptedDraftIDs: Set<UUID> = [],
        draftUserID: UUID? = nil,
        draftStore: PostDraftDiskStore = PostDraftDiskStore()
    ) {
        self.repository = repository
        self.isConfigured = isConfigured
        self.pendingDrafts = pendingDrafts
        self.serverAcceptedDraftIDs = serverAcceptedDraftIDs.intersection(
            Set(pendingDrafts.map(\.id))
        )
        self.activeDraftUserID = draftUserID
        self.draftStore = draftStore
        draftStore.deleteLegacyFiles()
        observeSession()
    }

    private func observeSession() {
        sessionTask = Task { [weak self, repository] in
            for await value in repository.observeSession() {
                guard let self else { return }
                await transitionSession(to: value)
            }
        }
    }

    private func transitionSession(
        to value: AuthSession?,
        deletingDraftsFor deletedUserID: UUID? = nil
    ) async {
        authState = value.map { .signedIn($0.userID) } ?? .signedOut
        let previousUserID = session?.userID
        if previousUserID == value?.userID {
            session = value
            if let deletedUserID { draftStore.delete(for: deletedUserID) }
            return
        }

        let seededDraftState = previousUserID == nil
            && activeDraftUserID == value?.userID
            ? PostDraftDiskState(
                drafts: pendingDrafts,
                serverAcceptedDraftIDs: serverAcceptedDraftIDs,
                acceptedFeedPosts: Array(acceptedFeedPostsByDraftID.values)
            )
            : nil
        if let previousUserID, activeDraftUserID == previousUserID {
            saveDraftState(for: previousUserID)
        }
        sessionEpoch &+= 1
        let transitionEpoch = sessionEpoch
        session = nil
        pendingDrafts = []
        activeDraftUserID = nil
        clearSessionState()
        await cancelSessionWork()
        guard sessionEpoch == transitionEpoch else { return }

        if let deletedUserID { draftStore.delete(for: deletedUserID) }
        guard let value else { return }
        activeDraftUserID = value.userID
        let draftState = seededDraftState
            ?? draftStore.loadState(for: value.userID)
        pendingDrafts = draftState.drafts
        serverAcceptedDraftIDs = draftState.serverAcceptedDraftIDs
        // A restored draft has no live upload; keep it retryable and deletable
        // until a retry actually starts, instead of showing an endless spinner.
        failedDraftIDs = Set(draftState.drafts.map(\.id))
            .subtracting(draftState.serverAcceptedDraftIDs)
        acceptedFeedPostsByDraftID = Dictionary(
            uniqueKeysWithValues: draftState.acceptedFeedPosts.map { ($0.draftID, $0) }
        )
        profileIDState = .loading
        await loadProfileIDState(userID: value.userID, epoch: transitionEpoch)
        guard sessionEpoch == transitionEpoch,
              activeDraftUserID == value.userID else { return }
        complianceState = .loading
        await loadCompliancePreferences(
            userID: value.userID,
            epoch: transitionEpoch
        )
        guard sessionEpoch == transitionEpoch,
              activeDraftUserID == value.userID else { return }
        session = value
        BehaviorAnalytics.shared.collectionEnabled = false
        BehaviorAnalytics.shared.bind(userID: value.userID)
        BehaviorAnalytics.shared.applyCombinedConsent(for: value.userID, allowed: compliancePreferences?.hasAnalyticsConsent == true)
        restoreAcceptedFeedPosts()
        await loadBookmarkReferences(
            context: .init(userID: value.userID, epoch: transitionEpoch)
        )
        await loadProfile(userID: value.userID)
        restoreAcceptedFeedPosts()
    }

    private func clearSessionState() {
        BehaviorAnalytics.shared.collectionEnabled = false
        BehaviorAnalytics.shared.bind(userID: nil)
        profileOverviews.removeAll()
        profileIDState = .signedOut
        profileIDClaimError = nil
        compliancePreferences = nil
        complianceState = .unresolved
        profilePostsByUser.removeAll()
        profileCursors.removeAll()
        profileExhausted.removeAll()
        profileFetchedAt.removeAll()
        profileInFlight.removeAll()
        blockedUsers.removeAll()
        explorePosts.removeAll()
        pendingFeedPosts.removeAll()
        acceptedFeedPostsByDraftID.removeAll()
        pendingSeenPostIDs.removeAll()
        reportedFeedPostIDs.removeAll()
        feedGeneration &+= 1
        feedPaginationRevision &+= 1
        seenFlushTask?.cancel()
        seenFlushTask = nil
        seenFlushInFlight?.cancel()
        seenFlushInFlight = nil
        bookmarkReferences = nil
        bookmarkStates.removeAll()
        pendingBookmarkStates.removeAll()
        hasBookmarkSnapshot = false
        bookmarkMutationRevision &+= 1
        bookmarkLoadRequest = nil
        bookmarkToggleInFlight.removeAll()
        flowerToggleInFlight.removeAll()
        desiredFlowerStates.removeAll()
        followToggleInFlight.removeAll()
        blockInFlight.removeAll()
        profileLoadRequests.removeAll()
        exploreCursor = nil
        exploreUsesRecommendations = false
        pendingExploreReset = false
        exploreSessionStartedAt = nil
        locations.removeAll()
        locationPosts.removeAll()
        activityFeeds.removeAll()
        locationKitPhotos.removeAll()
        locationLoadGeneration &+= 1
        locationMediaLoadGeneration &+= 1
        queuedPublishDrafts.removeAll()
        uploadingDraftIDs.removeAll()
        publishProgress.removeAll()
        failedDraftIDs.removeAll()
        serverAcceptedDraftIDs.removeAll()
        imageInFlightTasks.values.forEach { $0.cancel() }
        imageInFlightTasks.removeAll()
        mediaURLCache.removeAll()
        remoteMediaLoader.clearPrivateCache()
        isLoading = false
    }

    private func cancelSessionWork() async {
        let oldPublishTasks = Array(publishTasks.values)
        let oldModerationTasks = Array(moderationRefreshTasks.values)
        let oldMediaTasks = Array(mediaURLInFlightTasks.values)
        oldPublishTasks.forEach { $0.cancel() }
        oldModerationTasks.forEach { $0.cancel() }
        oldMediaTasks.forEach { $0.cancel() }
        publishTasks.removeAll()
        moderationRefreshTasks.removeAll()
        mediaURLInFlightTasks.removeAll()
        for task in oldPublishTasks { await task.value }
        for task in oldModerationTasks { await task.value }
        for task in oldMediaTasks { _ = await task.value }
    }

    deinit {
        sessionTask?.cancel()
        seenFlushTask?.cancel()
        seenFlushInFlight?.cancel()
        publishTasks.values.forEach { $0.cancel() }
        moderationRefreshTasks.values.forEach { $0.cancel() }
    }

    func loadExplore(reset: Bool = false) async {
        guard isConfigured else { return }
        if isLoading {
            if reset { pendingExploreReset = true }
            return
        }
        let startedAt = Date()
        let mode = reset ? "reset" : "append"
        let usingBookmarkRecommendations = reset || explorePosts.isEmpty
            ? BookmarkRecommendationRuntime.isEnabled && session != nil
            : exploreUsesRecommendations
        if !reset,
           usingBookmarkRecommendations,
           let exploreSessionStartedAt,
           exploreSessionStartedAt.addingTimeInterval(24 * 60 * 60) <= Date() {
            await loadExplore(reset: true)
            return
        }
        if !reset, !explorePosts.isEmpty, exploreCursor == nil { return }
        let epoch = sessionEpoch
        let cursor = reset ? nil : exploreCursor
        socialStorePerformanceLog.info(
            "feed_load_start mode=\(mode, privacy: .public) source=\(usingBookmarkRecommendations ? "bookmark_recommendation" : "explore", privacy: .public) existing_posts=\(self.explorePosts.count, privacy: .public)"
        )
        isLoading = true
        defer {
            if sessionEpoch == epoch {
                isLoading = false
                if pendingExploreReset {
                    pendingExploreReset = false
                    Task { [weak self] in await self?.loadExplore(reset: true) }
                }
            }
        }
        do {
            if reset {
                guard await flushSeenPosts() else { throw SocialStoreOperationError.seenUploadFailed }
            }
            guard sessionEpoch == epoch, !Task.isCancelled else { return }
            // A refresh starts a new ranking session with only its first page.
            let result = try await withTimeout(nanoseconds: reset ? 30_000_000_000 : 12_000_000_000) {
                try await self.loadExplorePage(
                    cursor: cursor,
                    usingBookmarkRecommendations: usingBookmarkRecommendations
                )
            }
            guard sessionEpoch == epoch, !Task.isCancelled else { return }
            let page = result.page
            seedBookmarkStates(from: page.posts)
            removeAcceptedFeedPosts(matching: Set(page.posts.map(\.id)))
            explorePosts = Self.deduplicatedPosts(
                reset ? page.posts : explorePosts + page.posts
            )
            exploreCursor = page.nextCursor
            exploreUsesRecommendations = result.usesRecommendations
            feedPaginationRevision &+= 1
            if reset {
                exploreSessionStartedAt = result.usesRecommendations ? Date() : nil
                reportedFeedPostIDs.removeAll()
                feedGeneration &+= 1
            }
            socialStorePerformanceLog.info(
                "feed_load_end mode=\(mode, privacy: .public) duration_ms=\(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public) page_posts=\(page.posts.count, privacy: .public) total_posts=\(self.explorePosts.count, privacy: .public)"
            )
        } catch {
            guard sessionEpoch == epoch, !Task.isCancelled else { return }
            socialStorePerformanceLog.error(
                "feed_load_failed mode=\(mode, privacy: .public) duration_ms=\(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public) error=\(String(describing: error), privacy: .public)"
            )
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    var feedPosts: [SocialPost] {
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        let pending = pendingFeedPosts
            .filter { $0.isPublic && $0.publishedAt >= cutoff }
            .sorted { $0.publishedAt > $1.publishedAt }
        return Self.deduplicatedPosts(
            pending + explorePosts
        ).map(applyingBookmarkState)
    }

    func recordFeedSeen(postID: UUID, generation: Int? = nil) {
        guard session != nil,
              !isLoading,
              generation == nil || generation == feedGeneration,
              !pendingFeedPosts.contains(where: { $0.id == postID }) else { return }
        guard reportedFeedPostIDs.insert(postID).inserted else { return }
        pendingSeenPostIDs.insert(postID)
        scheduleSeenFlush(after: .milliseconds(250))
    }

    private func scheduleSeenFlush(after delay: Duration) {
        if seenFlushTask == nil {
            seenFlushTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                await self.flushSeenPosts()
            }
        }
    }

    @discardableResult
    private func flushSeenPosts() async -> Bool {
        let epoch = sessionEpoch
        if let inFlight = seenFlushInFlight {
            guard await inFlight.value else { return false }
        }
        guard sessionEpoch == epoch else { return false }
        guard !pendingSeenPostIDs.isEmpty else { return true }
        let ids = Array(pendingSeenPostIDs)
        let task = Task { [weak self, repository] in
            guard let self else { return false }
            defer {
                if self.sessionEpoch == epoch {
                    self.seenFlushInFlight = nil
                    self.seenFlushTask = nil
                    if !self.pendingSeenPostIDs.isEmpty {
                        self.scheduleSeenFlush(after: .seconds(5))
                    }
                }
            }
            do {
                try await self.withTimeout(nanoseconds: 12_000_000_000) {
                    try await repository.recordFeedSeen(postIDs: ids)
                }
                guard self.sessionEpoch == epoch, !Task.isCancelled else { return false }
                self.pendingSeenPostIDs.subtract(ids)
                return true
            } catch {
                if self.sessionEpoch == epoch {
                    socialStorePerformanceLog.error("feed_seen_failed error=\(String(describing: error), privacy: .public)")
                }
                return false
            }
        }
        seenFlushInFlight = task
        return await task.value
    }

    func shouldPrefetchExplore(after postID: UUID) -> Bool {
        guard exploreCursor != nil,
              let index = feedPosts.firstIndex(where: { $0.id == postID }) else { return false }
        return index >= max(0, feedPosts.count - 3)
    }

    func activityState(for scope: ActivityScope) -> ActivityFeedState {
        var state = activityFeeds[scope] ?? ActivityFeedState()
        state.events = state.events.map { event in
            var current = event
            current.post = applyingBookmarkState(event.post)
            return current
        }
        return state
    }

    func loadActivity(scope: ActivityScope, reset: Bool = false) async {
        guard isConfigured, let context = currentSessionContext else { return }
        var state = activityState(for: scope)
        guard !state.isLoading, reset || state.hasMore else { return }
        state.isLoading = true
        state.failed = false
        activityFeeds[scope] = state

        do {
            let page = try await withTimeout(nanoseconds: 12_000_000_000) {
                try await self.repository.fetchActivity(
                    scope: scope,
                    cursor: reset ? nil : state.cursor
                )
            }
            guard isCurrent(context) else { return }
            seedBookmarkStates(from: page.events.map(\.post))
            var seen = Set<String>()
            let existing = reset ? [] : activityState(for: scope).events
            let events = (existing + page.events).filter {
                seen.insert($0.id).inserted
            }
            activityFeeds[scope] = ActivityFeedState(
                events: events,
                cursor: page.nextCursor,
                isLoading: false,
                hasMore: page.nextCursor != nil,
                failed: false
            )
        } catch {
            guard isCurrent(context) else { return }
            var failedState = activityState(for: scope)
            failedState.isLoading = false
            failedState.failed = true
            activityFeeds[scope] = failedState
        }
    }

    private func loadExplorePage(
        cursor: FeedCursor?,
        usingBookmarkRecommendations: Bool
    ) async throws -> (page: FeedPage, usesRecommendations: Bool) {
        guard usingBookmarkRecommendations else {
            return (try await repository.fetchExplore(cursor: cursor), false)
        }
        // A cursor belongs to one ranking source. An empty later page is the
        // end of that source, not permission to restart a different feed.
        if cursor != nil {
            return (try await repository.fetchBookmarkRecommendations(cursor: cursor), true)
        }
        do {
            let page = try await repository.fetchBookmarkRecommendations(
                cursor: cursor
            )
            if !page.posts.isEmpty {
                return (page, true)
            }
            socialStorePerformanceLog.info(
                "feed_recommendation_empty fallback=explore"
            )
        } catch {
            socialStorePerformanceLog.error(
                "feed_recommendation_failed error=\(String(describing: error), privacy: .public)"
            )
        }
        return (try await repository.fetchExplore(cursor: nil), false)
    }

    func loadLocations(minLatitude: Double, minLongitude: Double, maxLatitude: Double, maxLongitude: Double) async {
        guard isConfigured else { return }
        locationLoadGeneration &+= 1
        let generation = locationLoadGeneration
        do {
            let loaded = try await repository.fetchLocations(
                minLatitude: minLatitude,
                minLongitude: minLongitude,
                maxLatitude: maxLatitude,
                maxLongitude: maxLongitude
            )
            guard !Task.isCancelled,
                  generation == locationLoadGeneration else { return }
            locations = loaded
        } catch {
            guard !Task.isCancelled,
                  generation == locationLoadGeneration else { return }
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    func loadLocationPosts(locationID: UUID, sort: LocationFeedSort) async {
        let epoch = sessionEpoch
        do {
            let page = try await repository.fetchLocationPosts(
                locationID: locationID, sort: sort, cursor: nil
            )
            guard sessionEpoch == epoch, !Task.isCancelled else { return }
            seedBookmarkStates(from: page.posts)
            locationPosts = Self.deduplicatedPosts(page.posts)
        } catch {
            guard sessionEpoch == epoch, !Task.isCancelled else { return }
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    func loadLocationMedia(locationID: UUID) async {
        locationMediaLoadGeneration &+= 1
        let generation = locationMediaLoadGeneration
        async let posts = locationPostsResult(locationID: locationID)
        async let kits = locationKitPhotosResult(locationID: locationID)
        let (loadedPosts, loadedKits) = await (posts, kits)
        guard !Task.isCancelled,
              generation == locationMediaLoadGeneration else { return }
        seedBookmarkStates(from: loadedPosts ?? [])
        locationPosts = Self.deduplicatedPosts(loadedPosts ?? [])
        locationKitPhotos = loadedKits ?? []
        if loadedPosts == nil || loadedKits == nil {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    private func locationPostsResult(locationID: UUID) async -> [SocialPost]? {
        try? await repository.fetchLocationPosts(
            locationID: locationID,
            sort: .popular,
            cursor: nil
        ).posts
    }

    private func locationKitPhotosResult(locationID: UUID) async -> [KitMapPhoto]? {
        try? await repository.fetchKitMapPhotos(locationID: locationID)
    }

    func loadProfile(userID: UUID, force: Bool = false) async {
        if !force, let fetchedAt = profileFetchedAt[userID],
           Date().timeIntervalSince(fetchedAt) < 60 { return }
        let ownsInFlight = profileInFlight.insert(userID).inserted
        guard ownsInFlight || force else { return }
        defer { if ownsInFlight { profileInFlight.remove(userID) } }
        let epoch = sessionEpoch
        let requestID = UUID()
        profileLoadRequests[userID] = requestID
        defer {
            if profileLoadRequests[userID] == requestID {
                profileLoadRequests.removeValue(forKey: userID)
            }
        }
        do {
            async let loadedProfile = repository.fetchProfileOverview(userID: userID)
            async let loadedPosts = repository.fetchProfilePostPage(userID: userID, cursor: nil)
            let (profile, page) = try await (loadedProfile, loadedPosts)
            guard !Task.isCancelled, sessionEpoch == epoch,
                  profileLoadRequests[userID] == requestID else { return }
            seedBookmarkStates(from: page.posts)
            profileOverviews[userID] = profile
            profilePostsByUser[userID] = Self.deduplicatedPosts(page.posts)
            profileCursors[userID] = page.nextCursor
            if page.nextCursor == nil { profileExhausted.insert(userID) }
            else { profileExhausted.remove(userID) }
            profileFetchedAt[userID] = Date()
        } catch {
            guard !Task.isCancelled, sessionEpoch == epoch,
                  profileLoadRequests[userID] == requestID else { return }
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    func loadMoreProfilePosts(userID: UUID) async {
        guard !profileExhausted.contains(userID),
              let cursor = profileCursors[userID],
              profileInFlight.insert(userID).inserted else { return }
        defer { profileInFlight.remove(userID) }
        let epoch = sessionEpoch
        do {
            let page = try await repository.fetchProfilePostPage(userID: userID, cursor: cursor)
            guard !Task.isCancelled, sessionEpoch == epoch,
                  profileCursors[userID] == cursor else { return }
            seedBookmarkStates(from: page.posts)
            profilePostsByUser[userID] = Self.deduplicatedPosts(
                (profilePostsByUser[userID] ?? []) + page.posts
            )
            profileCursors[userID] = page.nextCursor
            if page.nextCursor == nil { profileExhausted.insert(userID) }
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    /// Resolve every preview entry point against the store's live state.
    func currentPost(_ fallback: SocialPost) -> SocialPost {
        var post = applyingBookmarkState(cachedPost(fallback))
        if let desired = desiredFlowerStates[post.id], post.viewerFlowered != desired {
            post.flowerCount = max(0, post.flowerCount + (desired ? 1 : -1))
            post.viewerFlowered = desired
        }
        return post
    }

    private func cachedPost(_ fallback: SocialPost) -> SocialPost {
        if let post = feedPosts.first(where: { $0.id == fallback.id }) { return post }
        if let post = profilePosts(userID: fallback.authorID).first(where: { $0.id == fallback.id }) {
            return post
        }
        if let post = locationPosts.first(where: { $0.id == fallback.id }) { return post }
        for scope in ActivityScope.allCases {
            if let post = activityFeeds[scope]?.events.first(where: { $0.post.id == fallback.id })?.post {
                return post
            }
        }
        return fallback
    }

    func profileOverview(userID: UUID) -> SocialProfileOverview? {
        profileOverviews[userID]
    }

    func profilePosts(userID: UUID) -> [SocialPost] {
        (profilePostsByUser[userID] ?? []).map(applyingBookmarkState)
    }

    var profilePendingDrafts: [PostDraft] {
        pendingDrafts.filter { !serverAcceptedDraftIDs.contains($0.id) }
    }

    var hasClaimedProfileID: Bool {
        profileIDState.isClaimed
    }

    var canUseSocialFeatures: Bool {
        session != nil && hasClaimedProfileID
    }

    var hasConfirmedAge: Bool {
        complianceState.hasConfirmedAge
    }

    var isModerationEligible: Bool {
        compliancePreferences?.isModerationEligible == true
    }

    var needsComplianceConsent: Bool {
        session != nil && compliancePreferences?.isModerationEligible != true
    }

    var needsAgeConfirmation: Bool {
        complianceState.needsAgeConfirmation
    }

    @discardableResult
    func updateCompliancePreferences(
        age13OrOver: Bool,
        moderationConsent: Bool
    ) async -> Bool {
        guard let context = currentSessionContext else { return false }
        do {
            let value = try await repository.updateCompliancePreferences(
                age13OrOver: age13OrOver,
                moderationConsent: moderationConsent
            )
            guard isCurrent(context) else { return false }
            compliancePreferences = value
            complianceState = .loaded(value)
            // Safety changes do not grant or withdraw independent analytics consent.
            // Refresh the server's analytics choice without creating a local withdrawal.
            if !value.isModerationEligible {
                queuedPublishDrafts.removeAll()
            }
            await refreshCompliancePreferences()
            return true
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    @discardableResult
    func updateAnalyticsPreferences(allowed: Bool) async -> Bool {
        guard let context = currentSessionContext else { return false }
        // Stop locally before awaiting the network, including an offline failure.
        if !allowed { BehaviorAnalytics.shared.applyCombinedConsent(for: context.userID, allowed: false, userInitiatedWithdrawal: true) }
        do {
            let value = try await repository.updateAnalyticsPreferences(
                allowed: allowed, noticeVersion: CompliancePreferences.analyticsNoticeVersion
            )
            guard isCurrent(context) else { return false }
            compliancePreferences = value
            complianceState = .loaded(value)
            BehaviorAnalytics.shared.applyCombinedConsent(for: context.userID, allowed: value.hasAnalyticsConsent, userInitiatedGrant: allowed)
            if !allowed && !value.hasAnalyticsConsent { BehaviorAnalytics.shared.confirmAnalyticsWithdrawal(for: context.userID) }
            return true
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    func retryProfileIDStatus() async {
        guard let userID = session?.userID else { return }
        profileIDState = .loading
        await loadProfileIDState(userID: userID, epoch: sessionEpoch)
    }

    @discardableResult
    func claimProfileID(_ value: String) async -> Bool {
        guard let context = currentSessionContext else { return false }
        let normalizedID = ProfileIDPolicy.normalized(value)
        guard ProfileIDPolicy.isValid(normalizedID) else { return false }
        // The server rejects every claim until the account confirms its age.
        guard !needsAgeConfirmation else {
            profileIDClaimError = .ageRequired
            return false
        }
        profileIDClaimError = nil
        do {
            let claimedID = try await repository.claimProfileID(normalizedID)
            guard isCurrent(context) else { return false }
            profileIDState = .claimed(claimedID)
            await loadProfile(userID: context.userID, force: true)
            await loadExplore(reset: true)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            return true
        } catch {
            guard isCurrent(context) else { return false }
            await loadProfileIDState(
                userID: context.userID,
                epoch: context.epoch
            )
            guard isCurrent(context) else { return false }
            // A stale age answer is the usual cause; reload it so the caller
            // can show age confirmation instead of a bare error.
            await loadCompliancePreferences(
                userID: context.userID,
                epoch: context.epoch
            )
            guard isCurrent(context) else { return false }
            if needsAgeConfirmation {
                profileIDClaimError = .ageRequired
                return false
            }
            profileIDClaimError = error as? ProfileIDClaimError ?? .unknown
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    @discardableResult
    func sendMagicLink(email: String) async -> Bool {
        do {
            try await repository.sendMagicLink(email: email)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            return true
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    @discardableResult
    func signIn(email: String, password: String) async -> Bool {
        let normalizedEmail = email
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalizedEmail.isEmpty, !password.isEmpty else { return false }

        do {
            try await repository.signIn(
                email: normalizedEmail,
                password: password
            )
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            return true
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    @discardableResult
    func signInWithApple(
        identityToken: String,
        nonce: String?,
        fullName: String?
    ) async -> Bool {
        do {
            try await repository.signInWithApple(
                identityToken: identityToken,
                nonce: nonce,
                fullName: fullName
            )
            return true
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    func handleAuthCallback(_ url: URL) {
        Task {
            do { try await repository.handleAuthCallback(url) }
            catch { UINotificationFeedbackGenerator().notificationOccurred(.error) }
        }
    }

    func refreshCompliancePreferences() async {
        guard let context = currentSessionContext else { return }
        complianceState = .loading
        await loadCompliancePreferences(userID: context.userID, epoch: context.epoch)
    }

    func publish(_ draft: PostDraft) async -> PostStatus? {
        guard hasClaimedProfileID,
              isModerationEligible,
              let context = currentSessionContext else { return nil }
        persist(draft, context: context)
        return await performPublish(draft, context: context)
    }

    @discardableResult
    func enqueuePublish(_ draft: PostDraft) -> PublishEnqueueResult {
        guard currentSessionContext != nil else { return .unavailable }
        guard hasClaimedProfileID else { return .requiresProfileID }
        guard compliancePreferences != nil else {
            return complianceState == .unavailable
                ? .complianceUnavailable
                : .requiresCompliance
        }
        guard isModerationEligible else { return .requiresCompliance }
        guard let context = currentSessionContext else { return .unavailable }
        persist(draft, context: context)
        guard publishTasks[draft.id] == nil,
              !queuedPublishDrafts.contains(where: { $0.id == draft.id })
        else { return .alreadyQueued }
        queuedPublishDrafts.append(draft)
        drainPublishQueue()
        return .queued
    }

    @discardableResult
    func retryPendingDraft(_ id: UUID) -> PublishEnqueueResult {
        guard let draft = pendingDrafts.first(where: { $0.id == id }) else {
            return .unavailable
        }
        return enqueuePublish(draft)
    }

    func discardFailedDraft(_ id: UUID) {
        guard let context = currentSessionContext,
              failedDraftIDs.contains(id),
              !uploadingDraftIDs.contains(id),
              publishTasks[id] == nil else { return }
        queuedPublishDrafts.removeAll { $0.id == id }
        moderationRefreshTasks[id]?.cancel()
        moderationRefreshTasks[id] = nil
        pendingDrafts.removeAll { $0.id == id }
        failedDraftIDs.remove(id)
        serverAcceptedDraftIDs.remove(id)
        saveDraftState(for: context.userID)
    }

    private func performPublish(
        _ draft: PostDraft,
        context: SessionContext
    ) async -> PostStatus? {
        guard isCurrent(context) else { return nil }
        uploadingDraftIDs.insert(draft.id)
        publishProgress[draft.id] = 0
        failedDraftIDs.remove(draft.id)
        defer {
            if isCurrent(context) {
                uploadingDraftIDs.remove(draft.id)
                publishProgress[draft.id] = nil
            }
        }
        let analyticsContext = BehaviorAnalytics.shared.receiptContext()
        do {
            let submission = try await repository.createPostResult(draft: draft) { [weak self] progress in
                await self?.updatePublishProgress(progress, draftID: draft.id, context: context)
            }
            guard isCurrent(context) else { return nil }
            if let postID = submission.postID, submission.status == .pending || submission.status == .published {
                BehaviorAnalytics.shared.postReceipt(postID: postID, context: analyticsContext)
            }
            let status = submission.status
            // Upload progress ends when the server accepts the request, not
            // after unrelated feed/profile refreshes or moderation completes.
            publishProgress[draft.id] = nil
            if status == .failed {
                rotateFailedDraft(draft, context: context)
            } else if status.releasesLocalDraft {
                pendingDrafts.removeAll { $0.id == draft.id }
                serverAcceptedDraftIDs.remove(draft.id)
                saveDraftState(for: context.userID)
            } else if status == .pending {
                serverAcceptedDraftIDs.insert(draft.id)
                saveDraftState(for: context.userID)
            }
            if (status == .pending || status == .published),
               draft.isPublic,
               let postID = submission.postID {
                upsertPendingFeedPost(
                    draft: draft,
                    postID: postID,
                    acceptedAt: Date()
                )
                saveDraftState(for: context.userID)
            } else if status == .rejected || status == .deleted {
                removeAcceptedFeedPost(draftID: draft.id, postID: submission.postID)
                saveDraftState(for: context.userID)
            }
            await loadExplore(reset: true)
            guard isCurrent(context) else { return nil }
            await loadProfile(userID: context.userID, force: true)
            if status == .pending || status == .published {
                scheduleModerationRefresh(for: draft.id, context: context)
            }
            return status
        } catch {
            guard isCurrent(context), !Task.isCancelled else { return nil }
            failedDraftIDs.insert(draft.id)
            saveDraftState(for: context.userID)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return nil
        }
    }

    func retryPendingDrafts() async {
        guard hasClaimedProfileID, isModerationEligible else { return }
        for draft in pendingDrafts { enqueuePublish(draft) }
        while !queuedPublishDrafts.isEmpty || !publishTasks.isEmpty {
            let tasks = Array(publishTasks.values)
            if tasks.isEmpty {
                drainPublishQueue()
                await Task.yield()
                continue
            }
            for task in tasks { await task.value }
        }
    }

    func toggleFlower(_ post: SocialPost) async {
        guard canUseSocialFeatures else { return }
        guard let context = currentSessionContext, context.userID != post.authorID else { return }
        let current = currentPost(post)
        let desired = !(desiredFlowerStates[post.id] ?? current.viewerFlowered)
        desiredFlowerStates[post.id] = desired
        UIImpactFeedbackGenerator(style: desired ? .light : .soft).impactOccurred()
        updatePost(id: post.id) {
            $0.viewerFlowered = desired
            $0.flowerCount = max(0, current.flowerCount + (desired ? 1 : -1))
        }
        // One writer per post; later taps replace its target, rather than disappearing.
        guard flowerToggleInFlight.insert(post.id).inserted else { return }
        defer {
            if isCurrent(context) {
                flowerToggleInFlight.remove(post.id)
                desiredFlowerStates[post.id] = nil
            }
        }
        var failures = 0
        while isCurrent(context), !Task.isCancelled, let target = desiredFlowerStates[post.id] {
            do {
                let result = try await repository.setFlower(postID: post.id, active: target)
                guard isCurrent(context) else { return }
                failures = 0
                let latest = desiredFlowerStates[post.id] ?? result.active
                updatePost(id: post.id) {
                    $0.viewerFlowered = latest
                    $0.flowerCount = max(0, result.count + (latest == result.active ? 0 : (latest ? 1 : -1)))
                }
                profileFetchedAt[post.authorID] = nil
                if latest == result.active { return }
            } catch {
                guard isCurrent(context), !Task.isCancelled else { return }
                // A lost response may already have committed. Keep the pending
                // indicator and retry the explicit target instead of claiming rollback.
                failures += 1
                if failures == 1 { UINotificationFeedbackGenerator().notificationOccurred(.error) }
                let seconds = min(30, 1 << min(failures - 1, 5))
                do { try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000) }
                catch { return }
            }
        }
    }

    func isBookmarked(postID: UUID) -> Bool {
        pendingBookmarkStates[postID] ?? bookmarkStates[postID] ?? false
    }

    private func applyingBookmarkState(_ post: SocialPost) -> SocialPost {
        var current = post
        current.viewerBookmarked = isBookmarked(postID: post.id)
        return current
    }

    private func seedBookmarkStates(from posts: [SocialPost]) {
        guard !hasBookmarkSnapshot else { return }
        for post in posts where bookmarkStates[post.id] == nil {
            bookmarkStates[post.id] = post.viewerBookmarked
        }
    }

    func toggleBookmark(_ post: SocialPost) async {
        _ = await toggleBookmark(postID: post.id, templateRevision: post.templateRevision)
    }

    @discardableResult
    func toggleBookmark(postID: UUID, templateRevision: Int?) async -> Bool? {
        guard canUseSocialFeatures else { return nil }
        guard let context = currentSessionContext,
              bookmarkToggleInFlight.insert(postID).inserted else { return nil }
        // Any new command invalidates snapshots taken before it.
        bookmarkMutationRevision &+= 1
        pendingBookmarkStates[postID] = !isBookmarked(postID: postID)
        defer {
            if isCurrent(context) {
                bookmarkToggleInFlight.remove(postID)
                pendingBookmarkStates.removeValue(forKey: postID)
            }
        }
        do {
            let active = try await repository.toggleBookmark(postID: postID)
            guard isCurrent(context) else { return nil }
            // A snapshot started while this command was pending is stale too.
            bookmarkMutationRevision &+= 1
            updateBookmarkReferences(
                postID: postID,
                templateRevision: templateRevision ?? 1,
                active: active
            )
            pendingBookmarkStates.removeValue(forKey: postID)
            await loadBookmarkReferences(context: context)
            return active
        } catch {
            guard isCurrent(context) else { return nil }
            bookmarkMutationRevision &+= 1
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return nil
        }
    }

    private func loadBookmarkReferences(context: SessionContext) async {
        let requestID = UUID()
        let revision = bookmarkMutationRevision
        bookmarkLoadRequest = requestID
        do {
            let references = try await repository.fetchBookmarkReferences()
            guard isCurrent(context),
                  bookmarkLoadRequest == requestID,
                  bookmarkMutationRevision == revision else { return }
            bookmarkStates = Dictionary(references.map { ($0.postID, true) }, uniquingKeysWith: { _, latest in latest })
            hasBookmarkSnapshot = true
            bookmarkReferences = references
        } catch {
            // Keep confirmed per-post results on transient failures.
        }
    }

    private func updateBookmarkReferences(
        postID: UUID,
        templateRevision: Int,
        active: Bool
    ) {
        bookmarkStates[postID] = active
        var references = bookmarkReferences ?? []
        references.removeAll { $0.postID == postID }
        if active {
            references.insert(
                .init(
                    postID: postID,
                    templateRevision: templateRevision,
                    createdAt: Date()
                ),
                at: 0
            )
        }
        bookmarkReferences = references
    }

    func report(_ post: SocialPost, reason: ReportReason) async -> Bool {
        guard let viewerID = session?.userID,
              viewerID != post.authorID else { return false }
        do {
            _ = try await repository.report(postID: post.id, reason: reason)
            removePost(id: post.id)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            return true
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    @discardableResult
    func block(_ post: SocialPost) async -> Bool {
        guard let context = currentSessionContext,
              context.userID != post.authorID,
              blockInFlight.insert(post.authorID).inserted else { return false }
        defer {
            if isCurrent(context) { blockInFlight.remove(post.authorID) }
        }
        do {
            try await repository.block(userID: post.authorID)
            guard isCurrent(context) else { return false }
            // Keep all surfaces intact on failure; remove only after confirmation.
            removeAuthor(userID: post.authorID)
            profileLoadRequests.removeValue(forKey: post.authorID)
            profileOverviews.removeValue(forKey: post.authorID)
            profilePostsByUser.removeValue(forKey: post.authorID)
            await loadBlockedUsers()
            return isCurrent(context)
        } catch {
            guard isCurrent(context) else { return false }
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    func loadBlockedUsers() async {
        guard let context = currentSessionContext else {
            blockedUsers = []
            return
        }
        do {
            let loaded = try await repository.fetchBlockedUsers()
            guard isCurrent(context) else { return }
            blockedUsers = loaded
        } catch {
            guard isCurrent(context) else { return }
            socialStorePerformanceLog.error(
                "blocked_users_load_failed error=\(String(describing: error), privacy: .public)"
            )
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    func unblock(_ user: BlockedUser) async {
        do {
            try await repository.unblock(userID: user.id)
            blockedUsers.removeAll { $0.id == user.id }
            await loadExplore(reset: true)
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    @discardableResult
    func deletePost(_ post: SocialPost) async -> Bool {
        let startedAt = Date()
        socialStorePerformanceLog.info(
            "delete_post_start post_id=\(post.id.uuidString, privacy: .public)"
        )
        do {
            try await withTimeout(nanoseconds: 8_000_000_000) {
                try await self.repository.deletePost(postID: post.id)
            }
            removePost(id: post.id)
            socialStorePerformanceLog.info(
                "delete_post_response post_id=\(post.id.uuidString, privacy: .public) duration_ms=\(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public)"
            )
            Task { [weak self] in
                await self?.loadProfile(userID: post.authorID, force: true)
            }
            return true
        } catch {
            socialStorePerformanceLog.error(
                "delete_post_timeout_or_failed post_id=\(post.id.uuidString, privacy: .public) duration_ms=\(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public) error=\(String(describing: error), privacy: .public)"
            )
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    func templateStatuses(postIDs: [UUID]) async -> [SocialTemplateStatus]? {
        do { return try await repository.fetchTemplateStatuses(postIDs: postIDs) }
        catch { return nil }
    }

    @discardableResult
    func setPostTemplatePermission(
        postID: UUID,
        allowsTemplateUse: Bool
    ) async -> Bool {
        do {
            let status = try await repository.setPostTemplatePermission(
                postID: postID,
                allowsTemplateUse: allowsTemplateUse
            )
            mediaURLCache = mediaURLCache.filter { $0.key.postID != postID }
            updatePost(id: postID) { post in
                post.isPublic = status.available
                post.templateRevision = status.templateRevision
                post.templateRevokedAt = status.available ? nil : Date()
            }
            return true
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    // MARK: - Creator Kit store + F coin (backend pass-throughs)

    func revenueCatIdentity(authUserID: UUID) async throws -> RevenueCatIdentity {
        guard session?.userID == authUserID else {
            throw RevenueCatSessionError.identityUnavailable
        }
        let appUserID = try await repository.fetchRevenueCatAppUserID()
        guard session?.userID == authUserID,
              appUserID != authUserID else {
            throw RevenueCatSessionError.identityUnavailable
        }
        return RevenueCatIdentity(
            authUserID: authUserID,
            appUserID: appUserID
        )
    }

    func storeSnapshot() async throws -> StoreSnapshot {
        try await repository.fetchStore()
    }

    func kitMapPhotos(locationID: UUID) async throws -> [KitMapPhoto] {
        let values = try await repository.fetchKitMapPhotos(locationID: locationID)
        socialStorePerformanceLog.info("map_kits_result result=success count=\(values.count, privacy: .public)")
        return values
    }

    func purchaseKit(kitID: UUID) async throws -> KitPurchaseCommandResult {
        try await repository.purchaseKit(kitID: kitID)
    }

    func kitPhotos(kitID: UUID) async throws -> [KitPhotoAsset] {
        try await repository.kitPhotos(kitID: kitID)
    }

    func rateKit(kitID: UUID, rating: Int) async throws -> KitRatingSummary {
        try await repository.rateKit(kitID: kitID, rating: rating)
    }

    func membershipStatus() async throws -> MembershipStatus {
        try await repository.fetchMembershipStatus()
    }

    func redeemInvite(code: String) async throws -> String {
        try await repository.redeemInvite(code: code)
    }

    func createCreatorInvite() async throws -> CreatorInviteCreated {
        try await repository.createCreatorInvite()
    }

    func listCreatorInvites() async throws -> [CreatorInviteSummary] {
        try await repository.listCreatorInvites()
    }

    func revokeCreatorInvite(id: UUID) async throws {
        try await repository.revokeCreatorInvite(id: id)
    }

    func requestCreatorReview() async throws -> String? {
        try await repository.requestCreatorReview()
    }

    func listCreatorApplications() async throws -> [CreatorApplicationSummary] {
        try await repository.listCreatorApplications()
    }

    func reviewCreatorApplication(
        applicantID: UUID,
        approve: Bool,
        note: String?
    ) async throws -> String? {
        try await repository.reviewCreatorApplication(
            applicantID: applicantID,
            approve: approve,
            note: note
        )
    }

    func creatorKitUploadSlots(count: Int) async throws -> [KitUploadSlot] {
        try await repository.creatorKitUploadSlots(count: count)
    }

    func uploadKitPhoto(_ data: Data, target: KitUploadTarget) async throws {
        try await repository.uploadKitPhoto(data, target: target)
    }

    func saveCreatorKit(_ input: CreatorKitInput) async throws -> UUID {
        try await repository.saveCreatorKit(input)
    }

    func publishCreatorKit(kitID: UUID) async throws {
        try await repository.publishCreatorKit(kitID: kitID)
    }

    func creatorEarnings() async throws -> CreatorEarningsOverview {
        try await repository.fetchCreatorEarnings()
    }

    func saveCreatorPayoutAccount(_ input: CreatorPayoutAccountInput) async throws {
        try await repository.setCreatorPayoutAccount(input)
    }

    func requestCreatorPayout(amountTWD: Int) async throws -> CreatorPayoutReceipt {
        try await repository.requestCreatorPayout(amountTWD: amountTWD)
    }

    func toggleFollow(userID: UUID) async {
        guard let context = currentSessionContext,
              context.userID != userID,
              let original = profileOverviews[userID],
              followToggleInFlight.insert(userID).inserted else { return }
        defer {
            if isCurrent(context) { followToggleInFlight.remove(userID) }
        }
        profileOverviews[userID]?.viewerFollowing.toggle()
        profileOverviews[userID]?.followerCount = max(
            0,
            original.followerCount + (original.viewerFollowing ? -1 : 1)
        )
        do {
            let result = try await repository.toggleFollow(userID: userID)
            guard isCurrent(context) else { return }
            profileOverviews[userID]?.viewerFollowing = result.active
            profileOverviews[userID]?.followerCount = result.count
            profileFetchedAt[userID] = nil
        } catch {
            guard isCurrent(context) else { return }
            profileOverviews[userID] = original
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    func updateProfile(
        bio: String?,
        link: ProfileLinkUpdate? = nil,
        avatarJPEG: Data?
    ) async -> Bool {
        guard isModerationEligible,
              let userID = session?.userID else { return false }
        let original = profileOverviews[userID]
        profileOverviews[userID]?.bio = bio
        if let link {
            profileOverviews[userID]?.linkTitle = link.url == nil ? nil : link.title
            profileOverviews[userID]?.linkURL = link.url
        }
        do {
            let accepted = try await repository.updateProfile(
                userID: userID,
                bio: bio,
                link: link,
                avatarJPEG: avatarJPEG
            )
            if accepted {
                await loadProfile(userID: userID, force: true)
                return true
            }
            profileOverviews[userID] = original
            return false
        } catch {
            profileOverviews[userID] = original
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    func updateBio(_ bio: String?) async -> Bool {
        await updateProfile(bio: bio, avatarJPEG: nil)
    }

    func signOut() async {
        let userID = session?.userID
        await transitionSession(to: nil, deletingDraftsFor: userID)
        try? await repository.signOut()
    }

    func deleteAccount() async -> Bool {
        guard let userID = session?.userID else { return false }
        do {
            try? await OfficialTemplateInstallation.shared.remove()
            try await repository.deleteAccount()
            BehaviorAnalytics.shared.eraseAccount(userID)
            await transitionSession(to: nil, deletingDraftsFor: userID)
            return true
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }
    func avatarURL(path: String) -> URL? { repository.publicAvatarURL(path: path) }

    func mediaURL(
        for post: SocialPost,
        thumbnail: Bool,
        purpose: PostMediaPurpose = .view
    ) async -> URL? {
        let path = thumbnail ? post.thumbnailPath : post.fullPath
        if post.storageBucket == "post-media-public",
           let url = repository.publicPostMediaURL(path: path) {
            return url
        }
        return await mediaURL(
            postID: post.id,
            thumbnail: thumbnail,
            purpose: purpose
        )
    }

    func postImage(for post: SocialPost, thumbnail: Bool) async -> UIImage? {
        let key = MediaCacheKey(postID: post.id, variant: "\(thumbnail ? "thumbnail" : "full")-\(post.templateRevision)", purpose: .view)
        let epoch = sessionEpoch
        let ownsTask = imageInFlightTasks[key] == nil
        let task: Task<UIImage?, Never>
        if let existing = imageInFlightTasks[key] { task = existing }
        else {
            task = Task { await self.loadPostImage(for: post, thumbnail: thumbnail) }
            imageInFlightTasks[key] = task
        }
        let image = await task.value
        guard sessionEpoch == epoch else { return nil }
        if ownsTask { imageInFlightTasks[key] = nil }
        return Task.isCancelled ? nil : image
    }

    private func loadPostImage(for post: SocialPost, thumbnail: Bool) async -> UIImage? {
        let requestEpoch = sessionEpoch
        if let localImageData = post.localImageData {
            return UIImage(data: localImageData)
        }
        let isPublicMedia = post.storageBucket == "post-media-public"
        if let directURL = await mediaURL(for: post, thumbnail: thumbnail) {
            do {
                let image = try await remoteMediaLoader.loadImage(
                    from: directURL,
                    cacheScope: isPublicMedia ? .public : .private
                )
                return sessionEpoch == requestEpoch ? image : nil
            } catch {
                guard !Task.isCancelled else { return nil }
                socialStorePerformanceLog.error("post_image_load_failed variant=\(thumbnail ? "thumbnail" : "full", privacy: .public) error=\(String(describing: type(of: error)), privacy: .public)")
                // A revoked/expired signed URL must not leave the thumbnail on
                // screen forever. Obtain a fresh authorization before retrying.
                mediaURLCache[MediaCacheKey(postID: post.id, variant: thumbnail ? "thumbnail" : "full", purpose: .view)] = nil
            }
        }
        guard sessionEpoch == requestEpoch,
              let fallbackURL = await mediaURL(
                postID: post.id,
                thumbnail: thumbnail
              ) else { return nil }
        let image = try? await remoteMediaLoader.loadImage(
            from: fallbackURL,
            cacheScope: isPublicMedia ? .public : .private
        )
        return sessionEpoch == requestEpoch ? image : nil
    }

    func mediaURL(
        postID: UUID,
        thumbnail: Bool,
        purpose: PostMediaPurpose = .view
    ) async -> URL? {
        let requestEpoch = sessionEpoch
        let key = MediaCacheKey(
            postID: postID,
            variant: thumbnail ? "thumbnail" : "full",
            purpose: purpose
        )
        if let cached = mediaURLCache[key], cached.expiresAt > Date() {
            return cached.url
        }
        if let task = mediaURLInFlightTasks[key] {
            return await task.value
        }
        let startedAt = Date()
        socialStorePerformanceLog.info("media_url_start post=\(postID.uuidString, privacy: .public) variant=\(key.variant, privacy: .public) purpose=\(purpose.rawValue, privacy: .public)")
        let task = Task { [repository, variant = key.variant] in
            try? await repository.authorizedMediaURL(
                postID: postID,
                variant: variant,
                purpose: purpose
            )
        }
        mediaURLInFlightTasks[key] = task
        guard let url = await task.value else {
            if sessionEpoch == requestEpoch {
                mediaURLInFlightTasks[key] = nil
            }
            socialStorePerformanceLog.error("media_url_end post=\(postID.uuidString, privacy: .public) variant=\(key.variant, privacy: .public) purpose=\(purpose.rawValue, privacy: .public) ok=false duration_ms=\(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public)")
            return nil
        }
        guard sessionEpoch == requestEpoch else { return nil }
        mediaURLInFlightTasks[key] = nil
        mediaURLCache[key] = .init(
            url: url,
            expiresAt: Date().addingTimeInterval(240)
        )
        socialStorePerformanceLog.info("media_url_end post=\(postID.uuidString, privacy: .public) variant=\(key.variant, privacy: .public) purpose=\(purpose.rawValue, privacy: .public) ok=true duration_ms=\(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public)")
        return url
    }

    func referenceImage(for post: SocialPost) async -> UIImage? {
        let requestEpoch = sessionEpoch
        guard post.isPublic,
              let url = await mediaURL(
                for: post,
                thumbnail: false,
                purpose: .template
        ) else { return nil }
        do {
            guard sessionEpoch == requestEpoch else { return nil }
            return try await remoteMediaLoader.loadImage(from: url)
        } catch { return nil }
    }

    func referenceImage(
        postID: UUID,
        templateRevision _: Int?
    ) async -> ReferenceImageLoadResult {
        let requestEpoch = sessionEpoch
        guard isConfigured,
              let statuses = await templateStatuses(postIDs: [postID]) else {
            return .failed
        }
        guard let status = statuses.first, status.available else {
            return .unavailable
        }
        guard let url = await mediaURL(
            postID: postID,
            thumbnail: false,
            purpose: .template
        ) else {
            return .failed
        }
        do {
            guard sessionEpoch == requestEpoch else { return .failed }
            let image = try await remoteMediaLoader.loadImage(from: url)
            return .image(image, templateRevision: status.templateRevision)
        } catch {
            return .failed
        }
    }

    private func updatePost(id: UUID, mutation: (inout SocialPost) -> Void) {
        if let index = explorePosts.firstIndex(where: { $0.id == id }) { mutation(&explorePosts[index]) }
        if let index = pendingFeedPosts.firstIndex(where: { $0.id == id }) { mutation(&pendingFeedPosts[index]) }
        for userID in Array(profilePostsByUser.keys) {
            guard var posts = profilePostsByUser[userID],
                  let index = posts.firstIndex(where: { $0.id == id }) else { continue }
            mutation(&posts[index])
            profilePostsByUser[userID] = posts
        }
        if let index = locationPosts.firstIndex(where: { $0.id == id }) { mutation(&locationPosts[index]) }
        for scope in ActivityScope.allCases {
            guard var state = activityFeeds[scope] else { continue }
            for index in state.events.indices where state.events[index].post.id == id {
                mutation(&state.events[index].post)
            }
            activityFeeds[scope] = state
        }
    }

    private func removePost(id: UUID) {
        mediaURLCache = mediaURLCache.filter { $0.key.postID != id }
        mediaURLInFlightTasks = mediaURLInFlightTasks.filter {
            $0.key.postID != id
        }
        explorePosts.removeAll { $0.id == id }
        pendingFeedPosts.removeAll { $0.id == id }
        removeAcceptedFeedPost(draftID: nil, postID: id)
        if let userID = session?.userID {
            saveDraftState(for: userID)
        }
        for userID in Array(profilePostsByUser.keys) {
            profilePostsByUser[userID]?.removeAll { $0.id == id }
        }
        locationPosts.removeAll { $0.id == id }
        for scope in ActivityScope.allCases {
            activityFeeds[scope]?.events.removeAll { $0.post.id == id }
        }
    }

    private func persist(_ draft: PostDraft, context: SessionContext) {
        guard isCurrent(context) else { return }
        if let index = pendingDrafts.firstIndex(where: { $0.id == draft.id }) {
            pendingDrafts[index] = draft
        } else {
            pendingDrafts.append(draft)
        }
        saveDraftState(for: context.userID)
    }

    private func drainPublishQueue() {
        guard let context = currentSessionContext else { return }
        while publishTasks.count < maximumConcurrentPublishes,
              !queuedPublishDrafts.isEmpty {
            let draft = queuedPublishDrafts.removeFirst()
            guard publishTasks[draft.id] == nil else { continue }
            publishTasks[draft.id] = Task { [weak self] in
                guard let self else { return }
                _ = await self.performPublish(draft, context: context)
                guard self.isCurrent(context) else { return }
                self.publishTasks[draft.id] = nil
                self.drainPublishQueue()
            }
        }
    }

    private func withTimeout<T>(
        nanoseconds: UInt64,
        operation: @escaping () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: nanoseconds)
                throw SocialStoreOperationError.timedOut
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw SocialStoreOperationError.timedOut
            }
            return result
        }
    }

    private func scheduleModerationRefresh(
        for draftID: UUID,
        context: SessionContext
    ) {
        moderationRefreshTasks[draftID]?.cancel()
        moderationRefreshTasks[draftID] = Task { [weak self] in
            guard let self else { return }
            for delay in [2, 8, 22] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, self.isCurrent(context) else { return }
                let resolved = await self.refreshPendingDraftStatus(
                    draftID,
                    context: context
                )
                guard !Task.isCancelled, self.isCurrent(context) else { return }
                await self.loadExplore(reset: true)
                guard self.isCurrent(context) else { return }
                await self.loadProfile(userID: context.userID, force: true)
                if resolved {
                    self.moderationRefreshTasks[draftID] = nil
                    return
                }
            }
            if self.isCurrent(context) {
                self.moderationRefreshTasks[draftID] = nil
            }
        }
    }

    private func refreshPendingDraftStatus(
        _ draftID: UUID,
        context: SessionContext
    ) async -> Bool {
        guard isCurrent(context),
              let draft = pendingDrafts.first(where: { $0.id == draftID })
        else { return true }
        do {
            let submission = try await repository.createPostResult(
                draft: draft,
                onProgress: { _ in }
            )
            guard isCurrent(context) else { return true }
            let status = submission.status
            if (status == .pending || status == .published),
               draft.isPublic,
               let postID = submission.postID,
               !pendingFeedPosts.contains(where: { $0.id == postID }) {
                upsertPendingFeedPost(draft: draft, postID: postID, acceptedAt: Date())
                saveDraftState(for: context.userID)
            } else if status == .rejected || status == .deleted {
                removeAcceptedFeedPost(draftID: draftID, postID: submission.postID)
                saveDraftState(for: context.userID)
            }
            if status == .failed {
                rotateFailedDraft(draft, context: context)
                return true
            }
            guard status.releasesLocalDraft else {
                if status == .pending {
                    serverAcceptedDraftIDs.insert(draftID)
                    saveDraftState(for: context.userID)
                }
                return false
            }
            pendingDrafts.removeAll { $0.id == draftID }
            failedDraftIDs.remove(draftID)
            serverAcceptedDraftIDs.remove(draftID)
            saveDraftState(for: context.userID)
            return true
        } catch {
            return false
        }
    }

    private func updatePublishProgress(_ progress: Double, draftID: UUID, context: SessionContext) {
        guard isCurrent(context), uploadingDraftIDs.contains(draftID) else { return }
        publishProgress[draftID] = max(publishProgress[draftID, default: 0], min(1, max(0, progress)))
    }

    private func upsertPendingFeedPost(
        draft: PostDraft,
        postID: UUID,
        acceptedAt: Date
    ) {
        guard draft.isPublic else { return }
        if let existing = acceptedFeedPostsByDraftID[draft.id] {
            pendingFeedPosts.removeAll { $0.id == existing.postID }
        }
        let profile = session.flatMap { profileOverviews[$0.userID] }
        let post = SocialPost(
            id: postID,
            authorID: session?.userID ?? UUID(),
            handle: profile?.handle ?? "",
            displayName: profile?.displayName,
            avatarPath: profile?.avatarPath,
            locationID: draft.location?.id,
            locationName: draft.location?.name,
            latitude: draft.location?.latitude,
            longitude: draft.location?.longitude,
            caption: draft.caption,
            fullPath: "local://draft/\(draft.id.uuidString)",
            thumbnailPath: "local://draft/\(draft.id.uuidString)",
            storageBucket: "local-draft",
            pixelWidth: draft.pixelWidth,
            pixelHeight: draft.pixelHeight,
            flowerCount: 0,
            publishedAt: acceptedAt,
            score: 1_000_000_000,
            viewerFlowered: false,
            viewerBookmarked: false,
            isPublic: true,
            templateRevision: 1,
            templateRevokedAt: nil,
            localImageData: draft.fullJPEG
        )
        acceptedFeedPostsByDraftID[draft.id] = AcceptedFeedPostDiskState(
            draftID: draft.id,
            postID: postID,
            acceptedAt: acceptedAt,
            draft: draft
        )
        pendingFeedPosts.removeAll { $0.id == postID }
        pendingFeedPosts.append(post)
        pendingFeedPosts.sort { $0.publishedAt > $1.publishedAt }
        if pendingFeedPosts.count > 3 {
            pendingFeedPosts.removeLast(pendingFeedPosts.count - 3)
        }
    }

    private func restoreAcceptedFeedPosts() {
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for state in Array(acceptedFeedPostsByDraftID.values)
        where state.acceptedAt >= cutoff && state.draft.isPublic {
            upsertPendingFeedPost(
                draft: state.draft,
                postID: state.postID,
                acceptedAt: state.acceptedAt
            )
        }
        let expired = acceptedFeedPostsByDraftID.values
            .filter { $0.acceptedAt < cutoff }
            .map(\.draftID)
        for draftID in expired {
            acceptedFeedPostsByDraftID.removeValue(forKey: draftID)
        }
        if let userID = session?.userID {
            saveDraftState(for: userID)
        }
    }

    private func removeAcceptedFeedPost(draftID: UUID?, postID: UUID?) {
        if let draftID {
            if let state = acceptedFeedPostsByDraftID.removeValue(forKey: draftID) {
                pendingFeedPosts.removeAll { $0.id == state.postID }
            }
        }
        if let postID {
            pendingFeedPosts.removeAll { $0.id == postID }
            let matchingDraftIDs = acceptedFeedPostsByDraftID.values
                .filter { $0.postID == postID }
                .map(\.draftID)
            for matchingDraftID in matchingDraftIDs {
                acceptedFeedPostsByDraftID.removeValue(forKey: matchingDraftID)
            }
        }
    }

    private func removeAcceptedFeedPosts(matching postIDs: Set<UUID>) {
        guard !postIDs.isEmpty else { return }
        pendingFeedPosts.removeAll { postIDs.contains($0.id) }
        let matchingDraftIDs = acceptedFeedPostsByDraftID.values
            .filter { postIDs.contains($0.postID) }
            .map(\.draftID)
        guard !matchingDraftIDs.isEmpty else { return }
        for draftID in matchingDraftIDs {
            acceptedFeedPostsByDraftID.removeValue(forKey: draftID)
        }
        if let userID = session?.userID {
            saveDraftState(for: userID)
        }
    }

    private func rotateFailedDraft(
        _ draft: PostDraft,
        context: SessionContext
    ) {
        guard let index = pendingDrafts.firstIndex(where: { $0.id == draft.id })
        else { return }
        let retryDraft = PostDraft(
            id: UUID(),
            fullJPEG: draft.fullJPEG,
            thumbnailJPEG: draft.thumbnailJPEG,
            pixelWidth: draft.pixelWidth,
            pixelHeight: draft.pixelHeight,
            caption: draft.caption,
            location: draft.location,
            preciseCoordinate: draft.preciseCoordinate,
            isPublic: draft.isPublic,
            allowsTemplateUse: draft.allowsTemplateUse,
            recommendationTags: draft.recommendationTags
        )
        pendingDrafts[index] = retryDraft
        failedDraftIDs.remove(draft.id)
        failedDraftIDs.insert(retryDraft.id)
        serverAcceptedDraftIDs.remove(draft.id)
        removeAcceptedFeedPost(draftID: draft.id, postID: nil)
        saveDraftState(for: context.userID)
    }

    private func saveDraftState(for userID: UUID) {
        let draftIDs = Set(pendingDrafts.map(\.id))
        serverAcceptedDraftIDs.formIntersection(draftIDs)
        draftStore.save(
            PostDraftDiskState(
                drafts: pendingDrafts,
                serverAcceptedDraftIDs: serverAcceptedDraftIDs,
                acceptedFeedPosts: Array(acceptedFeedPostsByDraftID.values)
            ),
            for: userID
        )
    }

    static func deduplicatedPosts(_ posts: [SocialPost]) -> [SocialPost] {
        var seen = Set<UUID>()
        return posts.filter { seen.insert($0.id).inserted }
    }

    private var currentSessionContext: SessionContext? {
        guard let userID = session?.userID,
              activeDraftUserID == userID else { return nil }
        return SessionContext(userID: userID, epoch: sessionEpoch)
    }

    private func isCurrent(_ context: SessionContext) -> Bool {
        sessionEpoch == context.epoch
            && session?.userID == context.userID
            && activeDraftUserID == context.userID
    }

    private func loadProfileIDState(userID: UUID, epoch: UInt64) async {
        do {
            let status = try await repository.fetchProfileIDStatus()
            guard sessionEpoch == epoch,
                  activeDraftUserID == userID else { return }
            profileIDState = status.isClaimed
                ? .claimed(status.profileID)
                : .unclaimed
        } catch {
            guard sessionEpoch == epoch,
                  activeDraftUserID == userID else { return }
            profileIDState = .unavailable
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    private func loadCompliancePreferences(userID: UUID, epoch: UInt64) async {
        do {
            var value = try await repository.fetchCombinedPrivacyPreferences()
            guard sessionEpoch == epoch,
                  activeDraftUserID == userID else { return }
            if BehaviorAnalytics.shared.hasPendingAnalyticsWithdrawal(for: userID) {
                // Reconcile only an explicit pending withdrawal, never an implicit
                // lack of consent. Failure must not remove known moderation access.
                if let revoked = try? await repository.updateAnalyticsPreferences(allowed: false, noticeVersion: CompliancePreferences.analyticsNoticeVersion) {
                    guard sessionEpoch == epoch, activeDraftUserID == userID else { return }
                    value = revoked
                    if !revoked.hasAnalyticsConsent { BehaviorAnalytics.shared.confirmAnalyticsWithdrawal(for: userID) }
                }
            }
            guard sessionEpoch == epoch, activeDraftUserID == userID else { return }
            compliancePreferences = value
            complianceState = .loaded(value)
            BehaviorAnalytics.shared.applyCombinedConsent(for: userID, allowed: value.hasAnalyticsConsent)
        } catch {
            guard sessionEpoch == epoch,
                  activeDraftUserID == userID else { return }
            compliancePreferences = nil
            complianceState = .unavailable
            BehaviorAnalytics.shared.collectionEnabled = false
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    private func removeAuthor(userID: UUID) {
        explorePosts.removeAll { $0.authorID == userID }
        pendingFeedPosts.removeAll { $0.authorID == userID }
        locationPosts.removeAll { $0.authorID == userID }
        for scope in ActivityScope.allCases {
            activityFeeds[scope]?.events.removeAll {
                $0.actor.id == userID || $0.post.authorID == userID
            }
        }
    }
}

private struct SessionContext: Equatable, Sendable {
    let userID: UUID
    let epoch: UInt64
}

private struct MediaCacheKey: Hashable {
    let postID: UUID
    let variant: String
    let purpose: PostMediaPurpose
}

private struct CachedMediaURL {
    let url: URL
    let expiresAt: Date
}

private actor EmptySocialRepository: SocialRepository {
    nonisolated func observeSession() -> AsyncStream<AuthSession?> { AsyncStream { $0.yield(nil); $0.finish() } }
    func fetchRevenueCatAppUserID() async throws -> UUID { throw URLError(.unsupportedURL) }
    func fetchProfileIDStatus() async throws -> ProfileIDStatus { throw URLError(.resourceUnavailable) }
    func claimProfileID(_ value: String) async throws -> String { throw URLError(.unsupportedURL) }
    func fetchCompliancePreferences() async throws -> CompliancePreferences { throw URLError(.resourceUnavailable) }
    func updateCompliancePreferences(age13OrOver: Bool, moderationConsent: Bool) async throws -> CompliancePreferences { throw URLError(.unsupportedURL) }
    func signInWithApple(identityToken: String, nonce: String?, fullName: String?) async throws { throw URLError(.unsupportedURL) }
    func signIn(email: String, password: String) async throws { throw URLError(.unsupportedURL) }
    func sendMagicLink(email: String) async throws { throw URLError(.unsupportedURL) }
    func handleAuthCallback(_ url: URL) async throws {}
    func signOut() async throws {}
    func fetchExplore(cursor: FeedCursor?) async throws -> FeedPage { .init(posts: [], nextCursor: nil) }
    func fetchBookmarkRecommendations(cursor: FeedCursor?) async throws -> FeedPage { .init(posts: [], nextCursor: nil) }
    func fetchBookmarkReferences() async throws -> [SocialBookmarkReference] { [] }
    func fetchActivity(scope: ActivityScope, cursor: ActivityCursor?) async throws -> ActivityPage {
        .init(events: [], nextCursor: nil)
    }
    func fetchLocationPosts(locationID: UUID, sort: LocationFeedSort, cursor: FeedCursor?) async throws -> FeedPage { .init(posts: [], nextCursor: nil) }
    func fetchLocations(minLatitude: Double, minLongitude: Double, maxLatitude: Double, maxLongitude: Double) async throws -> [LocationSummary] { [] }
    func fetchProfileOverview(userID: UUID) async throws -> SocialProfileOverview { throw URLError(.resourceUnavailable) }
    func fetchProfilePosts(userID: UUID) async throws -> [SocialPost] { [] }
    func createPost(draft: PostDraft) async throws -> PostStatus { throw URLError(.unsupportedURL) }
    func toggleFlower(postID: UUID) async throws -> (active: Bool, count: Int) { (false, 0) }
    func toggleBookmark(postID: UUID) async throws -> Bool { false }
    func toggleFollow(userID: UUID) async throws -> FollowResult { .init(active: false, count: 0) }
    func updateProfile(
        userID: UUID,
        bio: String?,
        link: ProfileLinkUpdate?,
        avatarJPEG: Data?
    ) async throws -> Bool { false }
    func report(postID: UUID, reason: ReportReason) async throws -> ReportSubmission {
        .init(reportID: UUID(), status: "submitted")
    }
    func block(userID: UUID) async throws {}
    func fetchBlockedUsers() async throws -> [BlockedUser] { [] }
    func unblock(userID: UUID) async throws {}
    func deletePost(postID: UUID) async throws {}
    func fetchTemplateStatuses(postIDs: [UUID]) async throws -> [SocialTemplateStatus] { [] }
    func setPostTemplatePermission(postID: UUID, allowsTemplateUse: Bool) async throws -> SocialTemplateStatus { throw URLError(.unsupportedURL) }
    func deleteAccount() async throws {}
    func authorizedMediaURL(
        postID: UUID,
        variant: String,
        purpose: PostMediaPurpose
    ) async throws -> URL {
        throw URLError(.unsupportedURL)
    }
    nonisolated func publicPostMediaURL(path: String) -> URL? { nil }
    nonisolated func publicAvatarURL(path: String) -> URL? { nil }
    func fetchStore() async throws -> StoreSnapshot { throw URLError(.unsupportedURL) }
    func fetchKitMapPhotos(locationID: UUID) async throws -> [KitMapPhoto] { [] }
    func purchaseKit(kitID: UUID) async throws -> KitPurchaseCommandResult { throw URLError(.unsupportedURL) }
    func kitPhotos(kitID: UUID) async throws -> [KitPhotoAsset] { [] }
    func rateKit(kitID: UUID, rating: Int) async throws -> KitRatingSummary { throw URLError(.unsupportedURL) }
    func fetchMembershipStatus() async throws -> MembershipStatus {
        .init(isPro: false, applicationStatus: nil, isCreator: false, isAdmin: false)
    }
    func redeemInvite(code: String) async throws -> String { throw URLError(.unsupportedURL) }
    func createCreatorInvite() async throws -> CreatorInviteCreated { throw URLError(.unsupportedURL) }
    func listCreatorInvites() async throws -> [CreatorInviteSummary] { [] }
    func revokeCreatorInvite(id: UUID) async throws { throw URLError(.unsupportedURL) }
    func requestCreatorReview() async throws -> String? { throw URLError(.unsupportedURL) }
    func listCreatorApplications() async throws -> [CreatorApplicationSummary] { [] }
    func reviewCreatorApplication(applicantID: UUID, approve: Bool, note: String?) async throws -> String? {
        throw URLError(.unsupportedURL)
    }
    func creatorKitUploadSlots(count: Int) async throws -> [KitUploadSlot] { throw URLError(.unsupportedURL) }
    func uploadKitPhoto(_ data: Data, target: KitUploadTarget) async throws { throw URLError(.unsupportedURL) }
    func saveCreatorKit(_ input: CreatorKitInput) async throws -> UUID { throw URLError(.unsupportedURL) }
    func publishCreatorKit(kitID: UUID) async throws { throw URLError(.unsupportedURL) }
    func fetchCreatorEarnings() async throws -> CreatorEarningsOverview { throw URLError(.unsupportedURL) }
    func setCreatorPayoutAccount(_ input: CreatorPayoutAccountInput) async throws { throw URLError(.unsupportedURL) }
    func requestCreatorPayout(amountTWD: Int) async throws -> CreatorPayoutReceipt { throw URLError(.unsupportedURL) }
}
