import Foundation
import OSLog
import Supabase
import AuthenticationServices
import UIKit

private let socialPerformanceLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "app.firstgram.snap",
    category: "social-performance"
)

struct SocialConfiguration: Sendable {
    let baseURL: URL
    let publishableKey: String

    init?(rawURL: String, publishableKey: String) {
        guard !rawURL.isEmpty,
              !rawURL.contains("$"),
              let url = URL(string: rawURL),
              url.scheme?.lowercased() == "https",
              url.host != nil,
              !publishableKey.isEmpty,
              !publishableKey.contains("$") else {
            return nil
        }
        baseURL = url
        self.publishableKey = publishableKey
    }

    static var bundled: SocialConfiguration? {
        guard let rawURL = Bundle.main.object(
            forInfoDictionaryKey: "SUPABASE_URL"
        ) as? String,
        let key = Bundle.main.object(
            forInfoDictionaryKey: "SUPABASE_PUBLISHABLE_KEY"
        ) as? String else {
            return nil
        }
        return .init(rawURL: rawURL, publishableKey: key)
    }

    func makeClient() -> SupabaseClient {
        let decoder = Self.makeDecoder()
        return SupabaseClient(
            supabaseURL: baseURL,
            supabaseKey: publishableKey,
            options: .init(
                db: .init(schema: "public", decoder: decoder),
                auth: .init(
                    redirectToURL: SupabaseAuthCallback.redirectURL,
                    emitLocalSessionAsInitialSession: true
                ),
                functions: .init(decoder: decoder)
            )
        )
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if let date = dateFormatter.date(from: value)
                ?? dateFormatterWithoutFractions.date(from: value) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date"
            )
        }
        return decoder
    }

    static let dateFormatter: ISO8601DateFormatter = {
        let value = ISO8601DateFormatter()
        value.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return value
    }()

    static let dateFormatterWithoutFractions: ISO8601DateFormatter = {
        let value = ISO8601DateFormatter()
        value.formatOptions = [.withInternetDateTime]
        return value
    }()
}

enum SupabaseAuthCallback {
    static let redirectURL = URL(string: "firstgram://auth-callback")!

    static func accepts(_ url: URL) -> Bool {
        url.scheme?.lowercased() == redirectURL.scheme &&
            url.host?.lowercased() == redirectURL.host &&
            (url.path.isEmpty || url.path == "/") &&
            url.user == nil &&
            url.password == nil &&
            url.port == nil
    }
}

enum SupabasePostIdentifier {
    static func storageComponent(_ id: UUID) -> String {
        id.uuidString.lowercased()
    }
}

enum SupabaseClientProvider {
    static let bundled: SupabaseClient? = SocialConfiguration.bundled?.makeClient()
}

actor SupabaseSocialRepository: SocialRepository {
    private static let homePageSize = 12
    private var supportsFeedV2 = true
    private var supportsFeedSeen = true
    nonisolated private let client: SupabaseClient
    nonisolated private let appAttest: AppAttestCoordinator

    init(client: SupabaseClient) {
        self.client = client
        appAttest = AppAttestCoordinator(client: client)
    }

    nonisolated func observeSession() -> AsyncStream<AuthSession?> {
        AsyncStream { continuation in
            let task = Task {
                for await state in client.auth.authStateChanges {
                    continuation.yield(
                        state.session.map { AuthSession(userID: $0.user.id) }
                    )
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func fetchRevenueCatAppUserID() async throws -> UUID {
        try await client
            .rpc("revenuecat_identity")
            .execute()
            .value
    }

    func fetchProfileIDStatus() async throws -> ProfileIDStatus {
        let values: [ProfileIDStatus] = try await client
            .rpc("current_profile_id_status")
            .execute()
            .value
        guard let value = values.first else {
            throw URLError(.resourceUnavailable)
        }
        return value
    }

    func claimProfileID(_ value: String) async throws -> String {
        do {
            return try await client
                .rpc(
                    "claim_profile_id",
                    params: ProfileIDClaimParams(requestedID: value)
                )
                .execute()
                .value
        } catch let error as PostgrestError {
            throw ProfileIDClaimError(serverMessage: error.message)
        } catch is URLError {
            throw ProfileIDClaimError.network
        }
    }

    func fetchCompliancePreferences() async throws -> CompliancePreferences {
        let values: [CompliancePreferences] = try await client
            .rpc("current_compliance_preferences")
            .execute()
            .value
        guard let value = values.first else {
            throw URLError(.resourceUnavailable)
        }
        return value
    }

    func fetchCombinedPrivacyPreferences() async throws -> CompliancePreferences {
        do {
            let values: [CompliancePreferences] = try await client.rpc("current_combined_privacy_preferences").execute().value
            guard let value = values.first else { throw URLError(.resourceUnavailable) }
            return value
        } catch let error as PostgrestError where Self.isMissingRPC(error) {
            // Read-only compatibility: show the new notice; never infer analytics consent.
            return try await fetchCompliancePreferences()
        }
    }

    func updateAnalyticsPreferences(allowed: Bool, noticeVersion: String) async throws -> CompliancePreferences {
        let values: [CompliancePreferences] = try await client.rpc(
            "update_analytics_preferences",
            params: AnalyticsPreferenceParams(requested_consent: allowed, requested_notice_version: noticeVersion)
        ).execute().value
        guard let value = values.first else { throw URLError(.badServerResponse) }
        return value
    }

    func updateCombinedPrivacyPreferences(age13OrOver: Bool, allowed: Bool, noticeVersion: String) async throws -> CompliancePreferences {
        let values: [CompliancePreferences] = try await client.rpc(
            "update_combined_privacy_preferences",
            params: CombinedPrivacyParams(requested_age_13_or_over: age13OrOver,
                                          requested_consent: allowed,
                                          requested_notice_version: noticeVersion)).execute().value
        guard let value = values.first else { throw URLError(.badServerResponse) }
        return value
    }

    func updateCompliancePreferences(
        age13OrOver: Bool,
        moderationConsent: Bool
    ) async throws -> CompliancePreferences {
        let values: [CompliancePreferences] = try await client
            .rpc(
                "update_compliance_preferences",
                params: CompliancePreferenceParams(
                    age13OrOver: age13OrOver,
                    moderationConsent: moderationConsent
                )
            )
            .execute()
            .value
        guard let value = values.first else {
            throw URLError(.badServerResponse)
        }
        return value
    }

    func signInWithApple(
        identityToken: String,
        nonce: String?,
        fullName: String?
    ) async throws {
        _ = try await client.auth.signInWithIdToken(
            credentials: .init(
                provider: .apple,
                idToken: identityToken,
                nonce: nonce
            )
        )

        guard let fullName,
              !fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return
        }
        let normalizedName = fullName.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        _ = try? await client.auth.update(
            user: .init(data: ["full_name": .string(normalizedName)])
        )
    }

    func signIn(email: String, password: String) async throws {
        _ = try await client.auth.signIn(email: email, password: password)
    }

    func sendMagicLink(email: String) async throws {
        try await client.auth.signInWithOTP(
            email: email,
            redirectTo: SupabaseAuthCallback.redirectURL,
            shouldCreateUser: true
        )
    }

    func handleAuthCallback(_ url: URL) async throws {
        guard SupabaseAuthCallback.accepts(url) else {
            throw URLError(.unsupportedURL)
        }
        client.auth.handle(url)
    }

    func signOut() async throws {
        try await client.auth.signOut()
    }

    func fetchExplore(cursor: FeedCursor?) async throws -> FeedPage {
        let startedAt = Date()
        let params = ExploreParams(
            cursorScore: cursor?.score,
            cursorPublishedAt: cursor?.publishedAt,
            cursorID: cursor?.id,
            pageSize: Self.homePageSize
        )
        let posts: [SocialPost] = try await client
            .rpc("explore_feed", params: params)
            .execute()
            .value
        socialPerformanceLog.info(
            "feed_rpc=explore_feed duration_ms=\(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public) posts=\(posts.count, privacy: .public)"
        )
        return Self.page(posts, requestedCount: Self.homePageSize)
    }

    func fetchBookmarkRecommendations(cursor: FeedCursor?) async throws -> FeedPage {
        if !supportsFeedV2 || (cursor != nil && cursor?.sessionID == nil) {
            return try await fetchLegacyBookmarkRecommendations(cursor: cursor)
        }
        let startedAt = Date()
        let params = BookmarkRecommendationV2Params(
            requestedSessionID: cursor?.sessionID,
            cursorOrdinal: cursor?.ordinal,
            pageSize: Self.homePageSize
        )
        let posts: [SocialPost]
        do {
            posts = try await client
                .rpc("bookmark_recommendation_feed_v2", params: params)
                .execute()
                .value
        } catch let error as PostgrestError where Self.isMissingRPC(error) {
            supportsFeedV2 = false
            return try await fetchLegacyBookmarkRecommendations(cursor: nil)
        }
        socialPerformanceLog.info(
            "feed_rpc=bookmark_recommendation_feed duration_ms=\(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public) posts=\(posts.count, privacy: .public)"
        )
        var next: FeedCursor?
        if posts.count == Self.homePageSize,
           let post = posts.last,
           let sessionID = post.feedSessionID,
           let ordinal = post.feedOrdinal {
            next = FeedCursor(
                score: post.score,
                flowerCount: post.flowerCount,
                publishedAt: post.publishedAt,
                id: post.id,
                sessionID: sessionID,
                ordinal: ordinal
            )
        }
        return .init(posts: posts, nextCursor: next)
    }

    func recordFeedSeen(postIDs: [UUID]) async throws {
        guard supportsFeedSeen, !postIDs.isEmpty else { return }
        do {
            _ = try await client
                .rpc("record_feed_seen", params: FeedSeenParams(postIDs: postIDs))
                .execute()
        } catch let error as PostgrestError where Self.isMissingRPC(error) {
            supportsFeedSeen = false
        }
    }

    private static func isMissingRPC(_ error: PostgrestError) -> Bool {
        error.code == "PGRST202" || error.code == "42883"
    }

    private func fetchLegacyBookmarkRecommendations(cursor: FeedCursor?) async throws -> FeedPage {
        let posts: [SocialPost] = try await client
            .rpc("bookmark_recommendation_feed", params: ExploreParams(
                cursorScore: cursor?.score,
                cursorPublishedAt: cursor?.publishedAt,
                cursorID: cursor?.id,
                pageSize: Self.homePageSize
            ))
            .execute()
            .value
        return Self.page(posts, requestedCount: Self.homePageSize)
    }

    func fetchActivity(
        scope: ActivityScope,
        cursor: ActivityCursor?
    ) async throws -> ActivityPage {
        let events: [ActivityEvent] = try await client
            .rpc(
                "activity_feed",
                params: ActivityFeedParams(
                    scope: scope.rawValue,
                    cursorOccurredAt: cursor?.occurredAt,
                    cursorEventID: cursor?.eventID,
                    pageSize: 20
                )
            )
            .execute()
            .value
        return .init(
            events: events,
            nextCursor: events.count == 20
                ? events.last.map {
                    ActivityCursor(occurredAt: $0.occurredAt, eventID: $0.id)
                }
                : nil
        )
    }

    func fetchLocationPosts(
        locationID: UUID,
        sort: LocationFeedSort,
        cursor: FeedCursor?
    ) async throws -> FeedPage {
        let posts: [SocialPost] = try await client
            .rpc(
                "location_feed",
                params: LocationFeedParams(
                    locationID: locationID,
                    sortMode: sort.rawValue,
                    cursorFlowerCount: cursor?.flowerCount,
                    cursorPublishedAt: cursor?.publishedAt,
                    cursorID: cursor?.id,
                    pageSize: 20
                )
            )
            .execute()
            .value
        return Self.page(posts)
    }

    func fetchLocations(
        minLatitude: Double,
        minLongitude: Double,
        maxLatitude: Double,
        maxLongitude: Double
    ) async throws -> [LocationSummary] {
        try await client
            .rpc(
                "locations_in_view",
                params: LocationsInViewParams(
                    minLatitude: minLatitude,
                    minLongitude: minLongitude,
                    maxLatitude: maxLatitude,
                    maxLongitude: maxLongitude,
                    resultLimit: 100
                )
            )
            .execute()
            .value
    }

    func fetchProfileOverview(userID: UUID) async throws -> SocialProfileOverview {
        let profiles: [SocialProfileOverview] = try await client
            .rpc(
                "profile_overview",
                params: UserIDParams(userID: userID)
            )
            .execute()
            .value
        guard let profile = profiles.first else {
            throw URLError(.resourceUnavailable)
        }
        return profile
    }

    func fetchProfilePosts(userID: UUID) async throws -> [SocialPost] {
        try await client
            .rpc(
                "profile_feed",
                params: ProfileFeedParams(userID: userID, pageSize: 60)
            )
            .execute()
            .value
    }

    func fetchProfilePostPage(userID: UUID, cursor: ProfilePostCursor?) async throws -> ProfilePostPage {
        let posts: [SocialPost]
        do {
            posts = try await client.rpc("profile_feed_v2", params: ProfileFeedV2Params(
                userID: userID, cursorPublishedAt: cursor?.publishedAt,
                cursorID: cursor?.id, pageSize: 12
            )).execute().value
        } catch let error as PostgrestError where Self.isMissingRPC(error) {
            let legacy = try await fetchProfilePosts(userID: userID)
            let remaining = legacy.filter { post in
                guard let cursor else { return true }
                return post.publishedAt < cursor.publishedAt
                    || (post.publishedAt == cursor.publishedAt && post.id.uuidString < cursor.id.uuidString)
            }
            let page = Array(remaining.prefix(12))
            return ProfilePostPage(posts: page, nextCursor: remaining.count > page.count
                ? page.last.map { ProfilePostCursor(publishedAt: $0.publishedAt, id: $0.id) } : nil)
        }
        return ProfilePostPage(posts: posts, nextCursor: posts.count == 12
            ? posts.last.map { ProfilePostCursor(publishedAt: $0.publishedAt, id: $0.id) } : nil)
    }

    func createPost(draft: PostDraft) async throws -> PostStatus {
        try await createPostResult(draft: draft, onProgress: { _ in }).status
    }

    func createPostResult(draft: PostDraft, onProgress: @escaping @Sendable (Double) async -> Void) async throws -> PostSubmission {
        let progress = PostUploadProgress(totalBytes: draft.fullJPEG.count + draft.thumbnailJPEG.count, report: onProgress)
        let ticket: UploadTicketResponse = try await client.functions.invoke(
            "request-upload-ticket",
            options: .init(
                body: UploadTicketBody(
                    draftID: SupabasePostIdentifier.storageComponent(draft.id)
                )
            )
        )
        async let fullUpload: Void = upload(
            draft.fullJPEG,
            target: ticket.slots.first { $0.kind == "full" },
            progress: progress,
            kind: "full"
        )
        async let thumbnailUpload: Void = upload(
            draft.thumbnailJPEG,
            target: ticket.slots.first { $0.kind == "thumbnail" },
            progress: progress,
            kind: "thumbnail"
        )
        _ = try await (fullUpload, thumbnailUpload)

        let response: PublishResponse = try await client.functions.invoke(
            "publish-post",
            options: .init(
                body: PublishBody(
                    ticketID: ticket.ticketID,
                    caption: draft.caption?.isEmpty == false ? draft.caption : nil,
                    location: draft.location.map(PublishLocation.init),
                    preciseCoordinate: draft.location == nil ? nil : draft.preciseCoordinate,
                    pixelWidth: draft.pixelWidth,
                    pixelHeight: draft.pixelHeight,
                    isPublic: draft.isPublic,
                    allowsTemplateUse: draft.allowsTemplateUse,
                    recommendationTags: draft.recommendationTags
                )
            )
        )
        await onProgress(1)
        return PostSubmission(
            status: response.status,
            postID: response.id,
            moderationStatus: response.moderationStatus
        )
    }

    func setFlower(postID: UUID, active: Bool) async throws -> (active: Bool, count: Int) {
        let values: [FlowerResponse] = try await client
            .rpc("set_flower", params: FlowerStateParams(postID: postID, active: active))
            .execute().value
        guard let value = values.first else { throw URLError(.badServerResponse) }
        return (value.active, value.count)
    }

    func toggleFlower(postID: UUID) async throws -> (active: Bool, count: Int) {
        let values: [FlowerResponse] = try await client
            .rpc("toggle_flower", params: PostIDParams(postID: postID))
            .execute()
            .value
        guard let value = values.first else {
            throw URLError(.badServerResponse)
        }
        return (value.active, value.count)
    }

    func toggleBookmark(postID: UUID) async throws -> Bool {
        try await client
            .rpc("toggle_bookmark", params: PostIDParams(postID: postID))
            .execute()
            .value
    }

    func fetchBookmarkReferences() async throws -> [SocialBookmarkReference] {
        try await client
            .rpc("bookmark_references")
            .execute()
            .value
    }

    func toggleFollow(userID: UUID) async throws -> FollowResult {
        let values: [FollowResult] = try await client
            .rpc("toggle_follow", params: UserIDParams(userID: userID))
            .execute()
            .value
        guard let value = values.first else {
            throw URLError(.badServerResponse)
        }
        return value
    }

    func updateProfile(
        userID: UUID,
        bio: String?,
        link: ProfileLinkUpdate?,
        avatarJPEG: Data?
    ) async throws -> Bool {
        var body = ["bio": bio.map(AnyJSON.string) ?? .null]
        if let link {
            body["linkTitle"] = link.url == nil ? .null : link.title.map(AnyJSON.string) ?? .null
            body["linkUrl"] = link.url.map(AnyJSON.string) ?? .null
        }
        if let avatarJPEG {
            let ticket: AvatarUploadTicket = try await client.functions.invoke(
                "request-profile-avatar-upload",
                options: .init(body: [String: String]())
            )
            try await client.storage.from("avatar-staging").uploadToSignedURL(
                ticket.path, token: ticket.token, data: avatarJPEG,
                options: .init(contentType: "image/jpeg", upsert: false)
            )
            body["avatarPath"] = .string(ticket.path)
        }
        let response: ProfileModerationResponse = try await client.functions.invoke(
            "moderate-profile", options: .init(body: body)
        )
        return response.accepted
    }

    func report(postID: UUID, reason: ReportReason) async throws -> ReportSubmission {
        try await client.functions.invoke(
            "report-post",
            options: .init(body: ReportPostBody(postID: postID, reasonCode: reason.rawValue))
        )
    }

    func block(userID: UUID) async throws {
        let _: Void = try await client
            .rpc("block_user", params: UserIDParams(userID: userID))
            .execute()
            .value
    }

    func fetchBlockedUsers() async throws -> [BlockedUser] {
        try await client
            .rpc("blocked_users")
            .execute()
            .value
    }

    func unblock(userID: UUID) async throws {
        let _: Void = try await client
            .rpc("unblock_user", params: UserIDParams(userID: userID))
            .execute()
            .value
    }

    func deletePost(postID: UUID) async throws {
        let startedAt = Date()
        socialPerformanceLog.info("delete_post_start post_id=\(postID.uuidString, privacy: .public)")
        try await client.functions.invoke(
            "delete-post",
            options: .init(body: PostBody(postID: postID))
        )
        socialPerformanceLog.info(
            "delete_post_response post_id=\(postID.uuidString, privacy: .public) duration_ms=\(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public)"
        )
    }

    func fetchTemplateStatuses(
        postIDs: [UUID]
    ) async throws -> [SocialTemplateStatus] {
        guard !postIDs.isEmpty else { return [] }
        return try await client
            .rpc("template_status", params: TemplateStatusParams(postIDs: postIDs))
            .execute()
            .value
    }

    func setPostTemplatePermission(
        postID: UUID,
        allowsTemplateUse: Bool
    ) async throws -> SocialTemplateStatus {
        try await client.functions.invoke(
            "set-post-template-permission",
            options: .init(
                body: PostTemplatePermissionParams(
                    postID: postID,
                    allowsTemplateUse: allowsTemplateUse
                )
            )
        )
    }

    func deleteAccount() async throws {
        let user = try await client.auth.user()
        if user.identities?.contains(where: { $0.provider == "apple" }) == true {
            let appleCode = try await AppleAccountDeletionAuthorization.requestCode()
            try await client.functions.invoke(
                "revoke-apple-authorization",
                options: .init(body: AccountDeletionBody(appleAuthorizationCode: appleCode))
            )
        }
        try await client.functions.invoke("delete-account")
        // Server deletion has succeeded; a local sign-out error must not turn it into a failed deletion.
        try? await client.auth.signOut(scope: .local)
    }

    func authorizedMediaURL(
        postID: UUID,
        variant: String,
        purpose: PostMediaPurpose
    ) async throws -> URL {
        let value: MediaURLResponse = try await client.functions.invoke(
            "post-media-url",
            options: .init(
                body: MediaURLBody(
                    postID: postID,
                    variant: variant,
                    purpose: purpose
                )
            )
        )
        return value.url
    }

    nonisolated func publicAvatarURL(path: String) -> URL? {
        try? client.storage.from("avatars").getPublicURL(path: path)
    }

    nonisolated func publicPostMediaURL(path: String) -> URL? {
        try? client.storage.from("post-media-public").getPublicURL(path: path)
    }

    // MARK: - Creator Kit store + F coin

    func fetchStore() async throws -> StoreSnapshot {
        let proof: AppAttestProof?
        do {
            proof = try await appAttest.proof(for: .storeKits)
        } catch {
            #if DEBUG
            print("[AppAttest] store proof failed error=\(error)")
            #endif
            proof = nil
        }
        return try await client.functions.invoke(
            "store-kits",
            options: .init(body: StoreKitsBody(appAttest: proof))
        )
    }

    func fetchKitMapPhotos(locationID: UUID) async throws -> [KitMapPhoto] {
        let response: KitMapPhotosResponse = try await client.functions.invoke(
            "map-kits",
            options: .init(
                body: KitMapLocationBody(locationID: locationID)
            )
        )
        return response.photos
    }

    func purchaseKit(kitID: UUID) async throws -> KitPurchaseCommandResult {
        let proof = try await appAttest.proof(for: .purchaseKit, kitID: kitID)
        return try await client.functions.invoke(
            "purchase-kit",
            options: .init(
                body: PurchaseKitBody(
                    kitID: kitID.uuidString.lowercased(),
                    appAttest: proof
                )
            )
        )
    }

    func kitPhotos(kitID: UUID) async throws -> [KitPhotoAsset] {
        let response: KitPhotosResponse = try await client.functions.invoke(
            "kit-photos",
            options: .init(body: KitIDBody(kitID: kitID.uuidString.lowercased()))
        )
        return response.photos
    }

    func rateKit(kitID: UUID, rating: Int) async throws -> KitRatingSummary {
        try await client.functions.invoke(
            "rate-kit",
            options: .init(
                body: RateKitBody(
                    kitID: kitID.uuidString.lowercased(),
                    rating: rating
                )
            )
        )
    }

    // MARK: - Membership

    func fetchMembershipStatus() async throws -> MembershipStatus {
        try await client.functions.invoke("membership-status")
    }

    func redeemInvite(code: String) async throws -> String {
        let response: TierResponse = try await client.functions.invoke(
            "redeem-invite",
            options: .init(body: InviteBody(code: code))
        )
        return response.tier
    }

    func createCreatorInvite() async throws -> CreatorInviteCreated {
        try await client.functions.invoke(
            "admin-creator-invites",
            options: .init(method: .post)
        )
    }

    func listCreatorInvites() async throws -> [CreatorInviteSummary] {
        let response: CreatorInvitesResponse = try await client.functions.invoke(
            "admin-creator-invites",
            options: .init(method: .get)
        )
        return response.invites
    }

    func revokeCreatorInvite(id: UUID) async throws {
        try await client.functions.invoke(
            "admin-creator-invites",
            options: .init(
                method: .delete,
                body: CreatorInviteIDBody(inviteID: id.uuidString.lowercased())
            )
        )
    }

    func requestCreatorReview() async throws -> String? {
        let response: StatusResponse = try await client.functions.invoke(
            "request-creator-review"
        )
        return response.status
    }

    func listCreatorApplications() async throws -> [CreatorApplicationSummary] {
        let response: ApplicationsResponse = try await client.functions.invoke(
            "admin-creator-applications",
            options: .init(method: .get)
        )
        return response.applications
    }

    func reviewCreatorApplication(
        applicantID: UUID,
        approve: Bool,
        note: String?
    ) async throws -> String? {
        let response: StatusResponse = try await client.functions.invoke(
            "admin-creator-applications",
            options: .init(
                body: ReviewApplicationBody(
                    applicantID: applicantID.uuidString.lowercased(),
                    approve: approve,
                    note: note
                )
            )
        )
        return response.status
    }

    // MARK: - Creator earnings + payout

    func fetchCreatorEarnings() async throws -> CreatorEarningsOverview {
        try await client.functions.invoke(
            "creator-earnings",
            options: .init(method: .get)
        )
    }

    func setCreatorPayoutAccount(_ input: CreatorPayoutAccountInput) async throws {
        try await client.functions.invoke(
            "creator-earnings",
            options: .init(
                body: SetPayoutAccountBody(
                    action: "set_account",
                    accountHolderName: input.accountHolderName,
                    bankCode: input.bankCode,
                    accountNumber: input.accountNumber
                )
            )
        )
    }

    func requestCreatorPayout(amountTWD: Int) async throws -> CreatorPayoutReceipt {
        try await client.functions.invoke(
            "creator-earnings",
            options: .init(
                body: RequestPayoutBody(action: "request_payout", amountTWD: amountTWD)
            )
        )
    }

    // MARK: - Creator kit authoring

    func creatorKitUploadSlots(count: Int) async throws -> [KitUploadSlot] {
        let response: UploadSlotsResponse = try await client.functions.invoke(
            "creator-kit-upload-ticket",
            options: .init(body: UploadSlotsBody(count: count))
        )
        guard let ticketID = UUID(uuidString: response.ticketID) else {
            throw URLError(.badServerResponse)
        }
        return response.slots.map {
            KitUploadSlot(
                ticketID: ticketID,
                position: $0.position,
                slotID: $0.slotID,
                full: $0.full,
                thumbnail: $0.thumbnail,
                preview: $0.preview
            )
        }
    }

    func uploadKitPhoto(_ data: Data, target: KitUploadTarget) async throws {
        try await client.storage
            .from("template-kit-media")
            .upload(
                target.path,
                data: data,
                options: .init(contentType: "image/jpeg", upsert: false)
            )
    }

    func saveCreatorKit(_ input: CreatorKitInput) async throws -> UUID {
        let response: SaveKitResponse = try await client.functions.invoke(
            "save-creator-kit",
            options: .init(
                body: SaveKitBody(
                    kitID: input.kitID?.uuidString.lowercased(),
                    uploadTicketID: input.uploadTicketID.uuidString.lowercased(),
                    title: input.title,
                    description: input.description,
                    priceCoins: input.priceCoins,
                    photos: input.photos,
                    rightsAttestationAccepted: input.rightsAttestationAccepted,
                    rightsAgreementVersion: input.rightsAgreementVersion
                )
            )
        )
        return response.kitID
    }

    func publishCreatorKit(kitID: UUID) async throws {
        do {
            let _: PublishKitResponse = try await client.functions.invoke(
                "publish-creator-kit",
                options: .init(body: KitIDBody(kitID: kitID.uuidString.lowercased()))
            )
        } catch {
            throw Self.mapCreatorKitPublishError(error)
        }
    }

    private static func mapCreatorKitPublishError(_ error: Error) -> Error {
        guard case let FunctionsError.httpError(code, data) = error else {
            return error
        }
        let message = String(data: data, encoding: .utf8)?.lowercased() ?? ""
        if code == 403 || message.contains("not-approved-creator") {
            return CreatorKitPublishError.notApprovedCreator
        }
        if code == 404 || message.contains("draft-not-found") {
            return CreatorKitPublishError.draftNotFound
        }
        if message.contains("rights-attestation-stale") {
            return CreatorKitPublishError.rightsAttestationStale
        }
        if message.contains("rights-attestation") ||
            message.contains("six-photos") ||
            code == 422 {
            return message.contains("rights-attestation")
                ? CreatorKitPublishError.rightsAttestationRequired
                : CreatorKitPublishError.invalidDraft
        }
        return CreatorKitPublishError.requestFailed(statusCode: code)
    }

    func upload(
        _ data: Data,
        target: PostUploadSlot?,
        progress: PostUploadProgress,
        kind: String
    ) async throws {
        // Ticket slots contain only missing objects. A retry may need one or
        // neither upload; still continue to publish-post to resume processing.
        guard let target else {
            await progress.update(kind: kind, sent: data.count)
            return
        }
        let configuration = client.storage.configuration
        let accessToken = try await client.auth.session.accessToken
        var request = URLRequest(url: configuration.url
            .appendingPathComponent("object")
            .appendingPathComponent("post-staging")
            .appendingPathComponent(target.path))
        request.httpMethod = "POST"
        request.allHTTPHeaderFields = configuration.headers
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.setValue("false", forHTTPHeaderField: "x-upsert")
        let delegate = PostUploadDelegate { sent in
            await progress.update(kind: kind, sent: min(sent, data.count))
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.upload(for: request, from: data, delegate: delegate)
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode) else {
            throw URLError(.badServerResponse)
        }
        await progress.update(kind: kind, sent: data.count)
    }

    private static func page(
        _ posts: [SocialPost],
        requestedCount: Int = 20
    ) -> FeedPage {
        let next = posts.count == requestedCount
            ? posts.last.map {
                FeedCursor(
                    score: $0.score,
                    flowerCount: $0.flowerCount,
                    publishedAt: $0.publishedAt,
                    id: $0.id
                )
            }
            : nil
        return .init(posts: posts, nextCursor: next)
    }
}

private struct AccountDeletionBody: Encodable {
    let appleAuthorizationCode: String?
}

@MainActor
private final class AppleAccountDeletionAuthorization: NSObject,
    ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private var continuation: CheckedContinuation<String, Error>?
    private var controller: ASAuthorizationController?
    private let anchor: ASPresentationAnchor

    private init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
    }

    static func requestCode() async throws -> String {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive })
            .flatMap(\.windows).first(where: \.isKeyWindow) else {
            throw URLError(.userAuthenticationRequired)
        }
        let authorization = AppleAccountDeletionAuthorization(anchor: window)
        return try await authorization.perform()
    }

    private func perform() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let request = ASAuthorizationAppleIDProvider().createRequest()
            request.requestedOperation = .operationLogin
            let controller = ASAuthorizationController(authorizationRequests: [request])
            self.controller = controller
            controller.delegate = self
            controller.presentationContextProvider = self
            controller.performRequests()
        }
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { anchor }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              let data = credential.authorizationCode,
              let code = String(data: data, encoding: .utf8), !code.isEmpty else {
            finish(.failure(URLError(.userAuthenticationRequired)))
            return
        }
        finish(.success(code))
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<String, Error>) {
        let pending = continuation
        continuation = nil
        controller = nil
        pending?.resume(with: result)
    }
}

private struct BookmarkRecommendationV2Params: Encodable {
    let requestedSessionID: UUID?
    let cursorOrdinal: Int?
    let pageSize: Int

    enum CodingKeys: String, CodingKey {
        case requestedSessionID = "requested_session_id"
        case cursorOrdinal = "cursor_ordinal"
        case pageSize = "page_size"
    }
}

private struct FeedSeenParams: Encodable {
    let postIDs: [UUID]

    enum CodingKeys: String, CodingKey {
        case postIDs = "requested_post_ids"
    }
}

private struct ExploreParams: Encodable {
    let cursorScore: Double?
    let cursorPublishedAt: Date?
    let cursorID: UUID?
    let pageSize: Int

    enum CodingKeys: String, CodingKey {
        case cursorScore = "cursor_score"
        case cursorPublishedAt = "cursor_published_at"
        case cursorID = "cursor_id"
        case pageSize = "page_size"
    }
}

private struct ActivityFeedParams: Encodable {
    let scope: String
    let cursorOccurredAt: Date?
    let cursorEventID: String?
    let pageSize: Int

    enum CodingKeys: String, CodingKey {
        case scope
        case cursorOccurredAt = "cursor_occurred_at"
        case cursorEventID = "cursor_event_id"
        case pageSize = "page_size"
    }
}

private struct LocationFeedParams: Encodable {
    let locationID: UUID
    let sortMode: String
    let cursorFlowerCount: Int?
    let cursorPublishedAt: Date?
    let cursorID: UUID?
    let pageSize: Int

    enum CodingKeys: String, CodingKey {
        case locationID = "requested_location_id"
        case sortMode = "sort_mode"
        case cursorFlowerCount = "cursor_flower_count"
        case cursorPublishedAt = "cursor_published_at"
        case cursorID = "cursor_id"
        case pageSize = "page_size"
    }
}

private struct LocationsInViewParams: Encodable {
    let minLatitude: Double
    let minLongitude: Double
    let maxLatitude: Double
    let maxLongitude: Double
    let resultLimit: Int

    enum CodingKeys: String, CodingKey {
        case minLatitude = "min_lat"
        case minLongitude = "min_lon"
        case maxLatitude = "max_lat"
        case maxLongitude = "max_lon"
        case resultLimit = "result_limit"
    }
}

private struct UserIDParams: Encodable {
    let userID: UUID

    enum CodingKeys: String, CodingKey {
        case userID = "requested_user_id"
    }
}

private struct ProfileIDClaimParams: Encodable {
    let requestedID: String

    enum CodingKeys: String, CodingKey {
        case requestedID = "requested_id"
    }
}

private struct ProfileFeedParams: Encodable {
    let userID: UUID
    let pageSize: Int

    enum CodingKeys: String, CodingKey {
        case userID = "requested_user_id"
        case pageSize = "page_size"
    }
}

private struct ProfileFeedV2Params: Encodable {
    let userID: UUID
    let cursorPublishedAt: Date?
    let cursorID: UUID?
    let pageSize: Int

    enum CodingKeys: String, CodingKey {
        case userID = "requested_user_id"
        case cursorPublishedAt = "cursor_published_at"
        case cursorID = "cursor_id"
        case pageSize = "page_size"
    }
}

private struct FlowerStateParams: Encodable {
    let postID: UUID
    let active: Bool
    enum CodingKeys: String, CodingKey {
        case postID = "requested_post_id"
        case active = "requested_active"
    }
}

private struct PostIDParams: Encodable {
    let postID: UUID

    enum CodingKeys: String, CodingKey {
        case postID = "requested_post_id"
    }
}

private struct AnalyticsPreferenceParams: Encodable {
    let requested_consent: Bool
    let requested_notice_version: String
}

private struct CombinedPrivacyParams: Encodable {
    let requested_age_13_or_over: Bool
    let requested_consent: Bool
    let requested_notice_version: String
}

private struct CompliancePreferenceParams: Encodable {
    let age13OrOver: Bool
    let moderationConsent: Bool

    enum CodingKeys: String, CodingKey {
        case age13OrOver = "requested_age_13_or_over"
        case moderationConsent = "requested_moderation_consent"
    }
}

private struct PostTemplatePermissionParams: Encodable {
    let postID: UUID
    let allowsTemplateUse: Bool

    enum CodingKeys: String, CodingKey {
        case postID
        case allowsTemplateUse
    }
}

private struct PostBody: Encodable {
    let postID: UUID

    enum CodingKeys: String, CodingKey {
        case postID = "postID"
    }
}

private struct ReportPostBody: Encodable {
    let postID: UUID
    let reasonCode: String
}

private struct PublishBody: Encodable {
    let ticketID: String
    let caption: String?
    let location: PublishLocation?
    let preciseCoordinate: GeoCoordinate?
    let pixelWidth: Int
    let pixelHeight: Int
    let isPublic: Bool
    let allowsTemplateUse: Bool
    let recommendationTags: [String]
}

actor PostUploadProgress {
    private let totalBytes: Int
    private let report: @Sendable (Double) async -> Void
    private var sentByKind: [String: Int] = [:]

    init(totalBytes: Int, report: @escaping @Sendable (Double) async -> Void) {
        self.totalBytes = max(1, totalBytes)
        self.report = report
    }

    func update(kind: String, sent: Int) async {
        sentByKind[kind] = max(sentByKind[kind, default: 0], sent)
        // Reserve the final portion for the publish endpoint to accept the post.
        await report(min(0.95, Double(sentByKind.values.reduce(0, +)) / Double(totalBytes) * 0.95))
    }
}

private final class PostUploadDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let report: @Sendable (Int) async -> Void

    init(report: @escaping @Sendable (Int) async -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        Task { await report(Int(totalBytesSent)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct UploadTicketBody: Encodable {
    let draftID: String
}

private struct UploadTicketResponse: Decodable, Sendable {
    let ticketID: String
    let expiresAt: Date
    let slots: [PostUploadSlot]
}

struct PostUploadSlot: Decodable, Sendable {
    let kind: String
    let path: String
}

private struct KitIDBody: Encodable, Sendable {
    let kitID: String
}

private struct StoreKitsBody: Encodable, Sendable {
    let appAttest: AppAttestProof?
}

private struct PurchaseKitBody: Encodable, Sendable {
    let kitID: String
    let appAttest: AppAttestProof
}

private struct KitMapLocationBody: Encodable, Sendable {
    let locationID: UUID

    enum CodingKeys: String, CodingKey {
        case locationID = "location_id"
    }
}

private struct InviteBody: Encodable, Sendable {
    let code: String
}

private struct CreatorInviteIDBody: Encodable, Sendable {
    let inviteID: String
}

private struct ReviewApplicationBody: Encodable, Sendable {
    let applicantID: String
    let approve: Bool
    let note: String?
}

private struct UploadSlotsBody: Encodable, Sendable {
    let count: Int
}

private struct SaveKitBody: Encodable, Sendable {
    let kitID: String?
    let uploadTicketID: String
    let title: String
    let description: String?
    let priceCoins: Int
    let photos: [CreatorKitPhotoInput]
    let rightsAttestationAccepted: Bool
    let rightsAgreementVersion: String
}

private struct SetPayoutAccountBody: Encodable, Sendable {
    let action: String
    let accountHolderName: String
    let bankCode: String
    let accountNumber: String
}

private struct RequestPayoutBody: Encodable, Sendable {
    let action: String
    let amountTWD: Int
}

private struct KitPhotosResponse: Decodable, Sendable {
    let photos: [KitPhotoAsset]
}

private struct RateKitBody: Encodable, Sendable {
    let kitID: String
    let rating: Int
}

private struct KitMapPhotosResponse: Decodable, Sendable {
    let photos: [KitMapPhoto]
}

private struct TierResponse: Decodable, Sendable {
    let tier: String
}

private struct StatusResponse: Decodable, Sendable {
    let status: String?
}

private struct ApplicationsResponse: Decodable, Sendable {
    let applications: [CreatorApplicationSummary]
}

private struct CreatorInvitesResponse: Decodable, Sendable {
    let invites: [CreatorInviteSummary]
}


private struct UploadSlotsResponse: Decodable, Sendable {
    let ticketID: String
    let expiresAt: Date
    let slots: [CreatorKitUploadSlotResponse]
}

private struct CreatorKitUploadSlotResponse: Decodable, Sendable {
    let slotID: UUID
    let position: Int
    let full: KitUploadTarget
    let thumbnail: KitUploadTarget
    let preview: KitUploadTarget
}

private struct SaveKitResponse: Decodable, Sendable {
    let kitID: UUID
}

private struct PublishKitResponse: Decodable, Sendable {}

private struct TemplateStatusParams: Encodable {
    let postIDs: [UUID]

    enum CodingKeys: String, CodingKey {
        case postIDs = "requested_post_ids"
    }
}

private struct PublishLocation: Encodable {
    let id: UUID?
    let kind: String
    let name: String
    let latitude: Double
    let longitude: Double
    let mapKitIdentifier: String?

    init(_ value: LocationSummary) {
        id = value.id
        kind = value.kind
        name = value.name
        latitude = value.latitude
        longitude = value.longitude
        mapKitIdentifier = value.mapKitIdentifier
    }
}

private struct ProfileNameBody: Encodable {
    let displayName: String
}

private struct PublishResponse: Decodable {
    let id: UUID?
    let status: PostStatus
    let moderationStatus: String?

    enum CodingKeys: String, CodingKey {
        case id, status
        case moderationStatus = "moderationStatus"
    }
}

private struct FlowerResponse: Decodable {
    let active: Bool
    let count: Int
}

private struct ProfileModerationResponse: Decodable {
    let accepted: Bool
}

private struct MediaURLBody: Encodable {
    let postID: UUID
    let variant: String
    let purpose: PostMediaPurpose
}

private struct MediaURLResponse: Decodable {
    let url: URL
}
