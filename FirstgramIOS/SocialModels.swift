import Foundation
import CoreLocation
import ImageIO
import OSLog
import UIKit
import Vision

enum PostStatus: String, Codable, Sendable {
    case pending, published, rejected, failed, deleted

    var releasesLocalDraft: Bool {
        switch self {
        case .published, .rejected, .deleted: true
        case .pending, .failed: false
        }
    }
}

enum PostMediaPurpose: String, Codable, Sendable {
    case view, template
}

enum PostCaptionPolicy {
    static let limit = 200
    static let counterThreshold = 160

    static func count(_ value: String) -> Int {
        value.unicodeScalars.count
    }

    static func limited(_ value: String) -> String {
        guard count(value) > limit else { return value }
        return String(String.UnicodeScalarView(value.unicodeScalars.prefix(limit)))
    }
}

enum LocationFeedSort: String, Codable, Sendable {
    case new, popular
}

struct AuthSession: Codable, Equatable, Sendable {
    let userID: UUID
}

enum SocialAuthState: Equatable, Sendable {
    case unresolved
    case signedOut
    case signedIn(UUID)

    var session: AuthSession? {
        guard case .signedIn(let userID) = self else { return nil }
        return AuthSession(userID: userID)
    }
}

/// Why the server refused an ID claim, so the ID screen can say so.
enum ProfileIDClaimError: Error, Equatable, Sendable {
    case taken
    case invalid
    case alreadySet
    case ageRequired
    case network
    case unknown

    /// Maps the `claim_profile_id` exception message (e.g. `profile-id:taken`).
    init(serverMessage: String) {
        if serverMessage.contains("profile-id:taken") {
            self = .taken
        } else if serverMessage.contains("profile-id:invalid") {
            self = .invalid
        } else if serverMessage.contains("profile-id:immutable") {
            self = .alreadySet
        } else if serverMessage.contains("compliance:age-required") {
            self = .ageRequired
        } else {
            self = .unknown
        }
    }

    var messageKey: String {
        switch self {
        case .taken: "profile_id.error.taken"
        case .invalid: "profile_id.error.invalid"
        case .alreadySet: "profile_id.error.already_set"
        case .ageRequired: "profile_id.error.age_required"
        case .network: "profile_id.error.network"
        case .unknown: "profile_id.error.unknown"
        }
    }
}

enum ProfileIDPolicy {
    static let minimumLength = 3
    static let maximumLength = 30
    private static let allowedCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._-"
    )

    static func normalized(_ value: String) -> String {
        let lowered = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let scalars = lowered.unicodeScalars.filter {
            allowedCharacters.contains($0)
        }
        return String(String.UnicodeScalarView(scalars.prefix(maximumLength)))
    }

    static func isValid(_ value: String) -> Bool {
        let normalizedValue = normalized(value)
        return normalizedValue == value
            && (minimumLength...maximumLength).contains(
                normalizedValue.unicodeScalars.count
            )
    }
}

/// Mirrors `normalizeProfileLinkURL` in the moderate-profile Edge helper.
enum ProfileLinkPolicy {
    static let titleLimit = 50
    static let urlLimit = 2048

    static func titleCount(_ value: String) -> Int {
        value.unicodeScalars.count
    }

    static func limitedTitle(_ value: String) -> String {
        guard titleCount(value) > titleLimit else { return value }
        return String(String.UnicodeScalarView(value.unicodeScalars.prefix(titleLimit)))
    }

    static func normalizedURL(_ value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) || $0 == "\\" || $0 == "\u{FEFF}"
              }) else { return nil }
        let candidate = match(schemePattern, in: trimmed) == nil ? "https://\(trimmed)" : trimmed
        guard let link = match(linkPattern, in: candidate),
              let scheme = link[1]?.lowercased(),
              let authorityText = link[2],
              let authority = match(authorityPattern, in: authorityText) else { return nil }
        let port = authority[2].map { Int($0) ?? 0 }
        if let port, !(1...65535).contains(port) { return nil }
        guard var components = URLComponents(string: candidate),
              let host = components.encodedHost?.lowercased(),
              hasValidHost(host) else { return nil }
        components.scheme = scheme
        components.encodedHost = host
        components.port = port == (scheme == "https" ? 443 : 80) ? nil : port
        if components.percentEncodedPath.isEmpty { components.percentEncodedPath = "/" }
        guard let url = components.url?.standardized,
              url.absoluteString.count <= urlLimit else { return nil }
        return url
    }

    /// Compact form shown when a link has no title, e.g. `example.com/work`.
    static func displayText(for url: URL) -> String {
        var host = url.host ?? url.absoluteString
        if host.hasPrefix("www.") { host.removeFirst(4) }
        var path = url.path
        while path.hasSuffix("/") { path.removeLast() }
        return host + path
    }

    // Same rules and fixtures as normalizeProfileLinkURL in
    // supabase/functions/_shared/profile_moderation.ts.
    private static let schemePattern = "^[A-Za-z][A-Za-z0-9+.-]*:(?![0-9])"
    private static let linkPattern = "^(https?)://([^/?#]*)([/?#].*)?$"
    private static let authorityPattern = #"^([^:@\[\]%]+)(?::([0-9]{1,5}))?$"#

    private static func hasValidHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 2,
              let last = labels.last,
              last.range(of: "^(xn--[a-z0-9-]+|[a-z]{2,63})$", options: .regularExpression) != nil
        else { return false }
        return labels.allSatisfy {
            $0.range(of: "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", options: .regularExpression) != nil
        }
    }

    /// Capture groups of a whole-string, case-insensitive match.
    private static func match(_ pattern: String, in value: String) -> [String?]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let result = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value))
        else { return nil }
        return (0..<result.numberOfRanges).map {
            Range(result.range(at: $0), in: value).map { String(value[$0]) }
        }
    }
}

/// A requested profile link change; a nil `url` removes the link and its title.
struct ProfileLinkUpdate: Equatable, Sendable {
    var title: String?
    var url: String?
}

struct ProfileIDStatus: Codable, Equatable, Sendable {
    let profileID: String
    let isClaimed: Bool

    enum CodingKeys: String, CodingKey {
        case profileID = "profile_id"
        case isClaimed = "is_claimed"
    }
}

enum ProfileIDState: Equatable, Sendable {
    case signedOut
    case loading
    case unclaimed
    case claimed(String)
    case unavailable

    var isClaimed: Bool {
        if case .claimed = self { return true }
        return false
    }
}

enum ComplianceState: Equatable, Sendable {
    case unresolved
    case loading
    case loaded(CompliancePreferences)
    case unavailable

    var preferences: CompliancePreferences? {
        guard case .loaded(let value) = self else { return nil }
        return value
    }

    var hasConfirmedAge: Bool {
        preferences?.age13OrOver == true
    }

    var isModerationEligible: Bool {
        preferences?.isModerationEligible == true
    }

    var needsConsent: Bool {
        guard let preferences else { return false }
        return !preferences.isModerationEligible
    }

    var needsAgeConfirmation: Bool {
        guard let preferences else { return false }
        return !preferences.age13OrOver
    }
}

enum PublishEnqueueResult: Equatable, Sendable {
    case queued
    case alreadyQueued
    case requiresProfileID
    case requiresCompliance
    case complianceUnavailable
    case unavailable
}

struct SocialProfile: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var handle: String
    var displayName: String?
    var bio: String?
    var avatarPath: String?

    enum CodingKeys: String, CodingKey {
        case id, handle, bio
        case displayName = "display_name"
        case avatarPath = "avatar_path"
    }
}

struct SocialProfileOverview: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var handle: String
    var displayName: String?
    var bio: String?
    var avatarPath: String?
    var postCount: Int
    var flowerCount: Int
    var followerCount: Int
    var viewerFollowing: Bool
    var linkTitle: String? = nil
    var linkURL: String? = nil

    /// The stored link, accepted only when it still passes the client policy.
    var link: URL? {
        linkURL.flatMap(ProfileLinkPolicy.normalizedURL)
    }

    var profile: SocialProfile {
        .init(
            id: id,
            handle: handle,
            displayName: displayName,
            bio: bio,
            avatarPath: avatarPath
        )
    }

    enum CodingKeys: String, CodingKey {
        case id, handle, bio
        case displayName = "display_name"
        case avatarPath = "avatar_path"
        case postCount = "post_count"
        case flowerCount = "flower_count"
        case followerCount = "follower_count"
        case viewerFollowing = "viewer_following"
        case linkTitle = "link_title"
        case linkURL = "link_url"
    }
}

struct FollowResult: Codable, Equatable, Sendable {
    let active: Bool
    let count: Int
}

struct BlockedUser: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let handle: String
    let displayName: String?
    let avatarPath: String?

    enum CodingKeys: String, CodingKey {
        case id, handle
        case displayName = "display_name"
        case avatarPath = "avatar_path"
    }
}

enum ReportReason: String, CaseIterable, Codable, Sendable {
    case nudity, violence, harassment, hate, spam, copyright, privacy, other

    var title: String {
        switch self {
        case .nudity: "Nudity"
        case .violence: "Violence"
        case .harassment: "Harassment"
        case .hate: "Hate Speech"
        case .spam: "Spam"
        case .copyright: "Copyright"
        case .privacy: "Privacy"
        case .other: "Other"
        }
    }
}

struct ReportSubmission: Codable, Equatable, Sendable {
    let reportID: UUID
    let status: String
}

struct LocationSummary: Codable, Identifiable, Equatable, Sendable {
    let id: UUID?
    var stableKey: String?
    var kind: String
    var name: String
    var latitude: Double
    var longitude: Double
    var mapKitIdentifier: String?
    var publishedPostCount: Int

    enum CodingKeys: String, CodingKey {
        case id, kind, name, latitude, longitude
        case stableKey = "stable_key"
        case mapKitIdentifier = "mapkit_identifier"
        case publishedPostCount = "published_post_count"
    }

    static func custom(name: String, latitude: Double, longitude: Double) -> Self {
        .init(id: nil, stableKey: nil, kind: "custom", name: name, latitude: latitude, longitude: longitude, mapKitIdentifier: nil, publishedPostCount: 0)
    }
}

struct SocialPost: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let authorID: UUID
    let handle: String
    let displayName: String?
    let avatarPath: String?
    let locationID: UUID?
    let locationName: String?
    let latitude: Double?
    let longitude: Double?
    let caption: String?
    let fullPath: String
    let thumbnailPath: String
    let storageBucket: String
    let pixelWidth: Int
    let pixelHeight: Int
    var flowerCount: Int
    let publishedAt: Date
    let score: Double
    var viewerFlowered: Bool
    var viewerBookmarked: Bool
    var isPublic: Bool
    var templateRevision: Int
    var templateRevokedAt: Date?
    let localImageData: Data?
    let feedSessionID: UUID?
    let feedOrdinal: Int?

    enum CodingKeys: String, CodingKey {
        case id, handle, caption, latitude, longitude, score
        case authorID = "author_id"
        case displayName = "display_name"
        case avatarPath = "avatar_path"
        case locationID = "location_id"
        case locationName = "location_name"
        case fullPath = "full_path"
        case thumbnailPath = "thumbnail_path"
        case storageBucket = "storage_bucket"
        case pixelWidth = "pixel_width"
        case pixelHeight = "pixel_height"
        case flowerCount = "flower_count"
        case publishedAt = "published_at"
        case viewerFlowered = "viewer_flowered"
        case viewerBookmarked = "viewer_bookmarked"
        case isPublic = "is_public"
        case templateRevision = "template_revision"
        case templateRevokedAt = "template_revoked_at"
        case feedSessionID = "session_id"
        case feedOrdinal = "ordinal"
    }

    init(
        id: UUID,
        authorID: UUID,
        handle: String,
        displayName: String?,
        avatarPath: String?,
        locationID: UUID?,
        locationName: String?,
        latitude: Double?,
        longitude: Double?,
        caption: String?,
        fullPath: String,
        thumbnailPath: String,
        storageBucket: String = "post-media",
        pixelWidth: Int,
        pixelHeight: Int,
        flowerCount: Int,
        publishedAt: Date,
        score: Double,
        viewerFlowered: Bool,
        viewerBookmarked: Bool,
        isPublic: Bool,
        templateRevision: Int,
        templateRevokedAt: Date?,
        localImageData: Data? = nil,
        feedSessionID: UUID? = nil,
        feedOrdinal: Int? = nil
    ) {
        self.id = id
        self.authorID = authorID
        self.handle = handle
        self.displayName = displayName
        self.avatarPath = avatarPath
        self.locationID = locationID
        self.locationName = locationName
        self.latitude = latitude
        self.longitude = longitude
        self.caption = caption
        self.fullPath = fullPath
        self.thumbnailPath = thumbnailPath
        self.storageBucket = storageBucket
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.flowerCount = flowerCount
        self.publishedAt = publishedAt
        self.score = score
        self.viewerFlowered = viewerFlowered
        self.viewerBookmarked = viewerBookmarked
        self.isPublic = isPublic
        self.templateRevision = templateRevision
        self.templateRevokedAt = templateRevokedAt
        self.localImageData = localImageData
        self.feedSessionID = feedSessionID
        self.feedOrdinal = feedOrdinal
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        authorID = try container.decode(UUID.self, forKey: .authorID)
        handle = try container.decode(String.self, forKey: .handle)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        avatarPath = try container.decodeIfPresent(String.self, forKey: .avatarPath)
        locationID = try container.decodeIfPresent(UUID.self, forKey: .locationID)
        locationName = try container.decodeIfPresent(String.self, forKey: .locationName)
        latitude = try container.decodeIfPresent(Double.self, forKey: .latitude)
        longitude = try container.decodeIfPresent(Double.self, forKey: .longitude)
        caption = try container.decodeIfPresent(String.self, forKey: .caption)
        fullPath = try container.decode(String.self, forKey: .fullPath)
        thumbnailPath = try container.decode(String.self, forKey: .thumbnailPath)
        storageBucket = try container.decodeIfPresent(
            String.self,
            forKey: .storageBucket
        ) ?? "post-media"
        pixelWidth = try container.decode(Int.self, forKey: .pixelWidth)
        pixelHeight = try container.decode(Int.self, forKey: .pixelHeight)
        flowerCount = try container.decode(Int.self, forKey: .flowerCount)
        publishedAt = try container.decode(Date.self, forKey: .publishedAt)
        score = try container.decode(Double.self, forKey: .score)
        viewerFlowered = try container.decode(Bool.self, forKey: .viewerFlowered)
        viewerBookmarked = try container.decode(Bool.self, forKey: .viewerBookmarked)
        isPublic = try container.decodeIfPresent(Bool.self, forKey: .isPublic) ?? true
        templateRevision = try container.decodeIfPresent(Int.self, forKey: .templateRevision) ?? 1
        templateRevokedAt = try container.decodeIfPresent(Date.self, forKey: .templateRevokedAt)
        localImageData = nil
        feedSessionID = try container.decodeIfPresent(UUID.self, forKey: .feedSessionID)
        feedOrdinal = try container.decodeIfPresent(Int.self, forKey: .feedOrdinal)
    }
}

struct SocialTemplateStatus: Codable, Equatable, Sendable {
    let postID: UUID
    let templateRevision: Int
    let available: Bool

    enum CodingKeys: String, CodingKey {
        case postID = "post_id"
        case templateRevision = "template_revision"
        case available
    }
}

struct SocialBookmarkReference: Codable, Equatable, Sendable {
    let postID: UUID
    let templateRevision: Int
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case postID = "post_id"
        case templateRevision = "template_revision"
        case createdAt = "created_at"
    }
}

struct CompliancePreferences: Codable, Equatable, Sendable {
    static let combinedNoticeVersion = "2026-10-12-combined-v1"
    static let analyticsNoticeVersion = "2026-10-17-analytics-v2"
    let age13OrOver: Bool
    let ageConfirmedAt: Date?
    let moderationConsent: Bool
    let moderationConsentUpdatedAt: Date?
    var analyticsConsent: Bool? = nil
    var privacyNoticeVersion: String? = nil
    var analyticsConsentUpdatedAt: Date? = nil

    var hasCombinedConsent: Bool {
        isModerationEligible && analyticsConsent == true
            && privacyNoticeVersion == Self.combinedNoticeVersion
            && analyticsConsentUpdatedAt != nil
    }

    var hasCurrentAnalyticsChoice: Bool {
        privacyNoticeVersion == Self.analyticsNoticeVersion
            && analyticsConsent != nil && analyticsConsentUpdatedAt != nil
    }

    var hasAnalyticsConsent: Bool {
        age13OrOver && analyticsConsent == true
            && privacyNoticeVersion == Self.analyticsNoticeVersion
            && analyticsConsentUpdatedAt != nil
    }

    var isModerationEligible: Bool {
        age13OrOver && moderationConsent
    }

    enum CodingKeys: String, CodingKey {
        case age13OrOver = "age_13_or_over"
        case ageConfirmedAt = "age_confirmed_at"
        case moderationConsent = "moderation_consent"
        case moderationConsentUpdatedAt = "moderation_consent_updated_at"
        case analyticsConsent = "analytics_consent"
        case privacyNoticeVersion = "privacy_notice_version"
        case analyticsConsentUpdatedAt = "analytics_consent_updated_at"
    }
}

struct GeoCoordinate: Codable, Equatable, Hashable, Sendable {
    let latitude: Double
    let longitude: Double

    var isValid: Bool {
        latitude.isFinite && longitude.isFinite &&
            (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }

    var coreLocationCoordinate: CLLocationCoordinate2D {
        .init(latitude: latitude, longitude: longitude)
    }

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    init(_ coordinate: CLLocationCoordinate2D) {
        latitude = coordinate.latitude
        longitude = coordinate.longitude
    }
}

struct PhotoLocationEvidence: Equatable, Sendable {
    static let maximumAutomaticLandmarkAccuracy: CLLocationAccuracy = 100

    let coordinate: GeoCoordinate
    let horizontalAccuracy: CLLocationAccuracy?
    let allowsAutomaticLandmarkSuggestion: Bool

    var automaticLandmarkCoordinate: GeoCoordinate? {
        allowsAutomaticLandmarkSuggestion ? coordinate : nil
    }

    init(
        coordinate: GeoCoordinate,
        horizontalAccuracy: CLLocationAccuracy? = nil,
        allowsAutomaticLandmarkSuggestion: Bool = true
    ) {
        self.coordinate = coordinate
        self.horizontalAccuracy = horizontalAccuracy
        self.allowsAutomaticLandmarkSuggestion = allowsAutomaticLandmarkSuggestion
    }

    init?(assetLocation: CLLocation) {
        let coordinate = GeoCoordinate(assetLocation.coordinate)
        guard coordinate.isValid else { return nil }
        let horizontalAccuracy = assetLocation.horizontalAccuracy >= 0
            ? assetLocation.horizontalAccuracy
            : nil
        self.init(
            coordinate: coordinate,
            horizontalAccuracy: horizontalAccuracy,
            allowsAutomaticLandmarkSuggestion: horizontalAccuracy.map {
                $0 <= Self.maximumAutomaticLandmarkAccuracy
            } ?? true
        )
    }
}

struct CapturedPostPhoto {
    let image: UIImage
    let sourceLocationEvidence: PhotoLocationEvidence?
    let photoAssetLocalIdentifier: String?

    var sourceCoordinate: GeoCoordinate? {
        sourceLocationEvidence?.coordinate
    }

    init(
        image: UIImage,
        sourceCoordinate: GeoCoordinate? = nil,
        sourceLocationEvidence: PhotoLocationEvidence? = nil,
        photoAssetLocalIdentifier: String? = nil
    ) {
        self.image = image
        self.sourceLocationEvidence = sourceLocationEvidence ?? sourceCoordinate.map {
            PhotoLocationEvidence(coordinate: $0)
        }
        self.photoAssetLocalIdentifier = photoAssetLocalIdentifier
    }
}

struct PostDraft: Identifiable, Codable, Sendable {
    let id: UUID
    let fullJPEG: Data
    let thumbnailJPEG: Data
    let pixelWidth: Int
    let pixelHeight: Int
    var caption: String?
    var location: LocationSummary?
    var preciseCoordinate: GeoCoordinate?
    var isPublic: Bool
    var allowsTemplateUse: Bool
    var recommendationTags: [String]

    private enum CodingKeys: String, CodingKey {
        case id, fullJPEG, thumbnailJPEG, pixelWidth, pixelHeight, caption
        case location, preciseCoordinate, isPublic, allowsTemplateUse
        case recommendationTags
    }

    init(
        id: UUID,
        fullJPEG: Data,
        thumbnailJPEG: Data,
        pixelWidth: Int,
        pixelHeight: Int,
        caption: String?,
        location: LocationSummary?,
        preciseCoordinate: GeoCoordinate?,
        isPublic: Bool = false,
        allowsTemplateUse: Bool = false,
        recommendationTags: [String] = []
    ) {
        self.id = id
        self.fullJPEG = fullJPEG
        self.thumbnailJPEG = thumbnailJPEG
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.caption = caption
        self.location = location
        self.preciseCoordinate = preciseCoordinate
        let sharingEnabled = isPublic && allowsTemplateUse
        self.isPublic = sharingEnabled
        self.allowsTemplateUse = sharingEnabled
        self.recommendationTags = Array(recommendationTags.prefix(8))
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        fullJPEG = try container.decode(Data.self, forKey: .fullJPEG)
        thumbnailJPEG = try container.decode(Data.self, forKey: .thumbnailJPEG)
        pixelWidth = try container.decode(Int.self, forKey: .pixelWidth)
        pixelHeight = try container.decode(Int.self, forKey: .pixelHeight)
        caption = try container.decodeIfPresent(String.self, forKey: .caption)
        location = try container.decodeIfPresent(LocationSummary.self, forKey: .location)
        preciseCoordinate = try container.decodeIfPresent(GeoCoordinate.self, forKey: .preciseCoordinate)
        let requestedPublic = try container.decodeIfPresent(
            Bool.self,
            forKey: .isPublic
        ) ?? false
        let requestedTemplateUse = try container.decodeIfPresent(
            Bool.self,
            forKey: .allowsTemplateUse
        ) ?? false
        let sharingEnabled = requestedPublic && requestedTemplateUse
        isPublic = sharingEnabled
        allowsTemplateUse = sharingEnabled
        recommendationTags = Array(
            (try container.decodeIfPresent(
                [String].self,
                forKey: .recommendationTags
            ) ?? []).prefix(8)
        )
    }
}

struct PreparedPostImage: Sendable {
    let fullJPEG: Data
    let thumbnailJPEG: Data
    let pixelWidth: Int
    let pixelHeight: Int
    let sourceCoordinate: GeoCoordinate?
    let recommendationTags: [String]

    func draft(location: LocationSummary? = nil) -> PostDraft {
        PostDraft(
            id: UUID(),
            fullJPEG: fullJPEG,
            thumbnailJPEG: thumbnailJPEG,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            caption: nil,
            location: location,
            preciseCoordinate: nil,
            isPublic: false,
            allowsTemplateUse: false,
            recommendationTags: recommendationTags
        )
    }
}

struct CreatorKitPreparedMedia: Sendable {
    let fullJPEG: Data
    let thumbnailJPEG: Data
    let previewJPEG: Data
    let pixelWidth: Int
    let pixelHeight: Int
}

struct CreatorKitImportedAsset: @unchecked Sendable {
    let sourceJPEG: Data
    let previewJPEG: Data
    let sourceImage: UIImage
    let previewImage: UIImage
    let pixelWidth: Int
    let pixelHeight: Int
}

enum RemoteMediaLoadError: Error, Equatable {
    case unavailableHost
    case invalidURL
    case invalidRedirect
    case invalidResponse
    case unacceptableStatus
    case unacceptableContentType
    case responseTooLarge
    case imageTooLarge
    case invalidImage
    case aggregateTooLarge
}

struct RemoteMediaLimits: Sendable, Equatable {
    let maximumResponseBytes: Int
    let maximumWidth: Int
    let maximumHeight: Int
    let maximumPixels: Int
    let maximumDimension: Int

    static let firstgram = RemoteMediaLimits(
        maximumResponseBytes: 15_000_000,
        maximumWidth: 4_096,
        maximumHeight: 4_096,
        maximumPixels: 16_777_216,
        maximumDimension: 4_096
    )
}

struct RemoteMediaLoadResult: Sendable {
    let normalizedJPEG: Data
    let sourceByteCount: Int
}

private final class RemoteMediaSessionDelegate: NSObject, URLSessionTaskDelegate {
    let allowedHost: String

    init(allowedHost: String) {
        self.allowedHost = allowedHost
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == allowedHost else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private actor RemoteMediaSessions {
    private var sessions: [String: URLSession] = [:]

    func session(host: String, scope: RemoteMediaCacheScope, configuration: URLSessionConfiguration) -> URLSession {
        let key = host + (scope == .public ? "/public" : "/private")
        if let existing = sessions[key] { return existing }
        let session = URLSession(configuration: configuration,
                                 delegate: RemoteMediaSessionDelegate(allowedHost: host),
                                 delegateQueue: nil)
        sessions[key] = session
        return session
    }
}

@MainActor
enum LoadingFeedback {
    static func refreshStarted() {
        let feedback = UIImpactFeedbackGenerator(style: .light)
        feedback.prepare()
        feedback.impactOccurred()
    }

    static func started() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    static func finished(success: Bool) {
        UINotificationFeedbackGenerator().notificationOccurred(success ? .success : .error)
    }
}

enum RemoteMediaCacheScope: Sendable {
    case `public`
    case `private`
}

@MainActor
struct BoundedRemoteMediaLoader {
    nonisolated private static let publicCache = URLCache(
        memoryCapacity: 32 * 1_024 * 1_024,
        diskCapacity: 150 * 1_024 * 1_024
    )
    nonisolated private static let privateCache = URLCache(
        memoryCapacity: 32 * 1_024 * 1_024,
        diskCapacity: 0
    )
    nonisolated private static let sessions = RemoteMediaSessions()
    let allowedHost: String?
    let limits: RemoteMediaLimits
    private let sessionConfiguration: URLSessionConfiguration?

    init(
        allowedHost: String? = SocialConfiguration.bundled?.baseURL.host,
        limits: RemoteMediaLimits = .firstgram,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.allowedHost = allowedHost?.lowercased()
        self.limits = limits
        self.sessionConfiguration = sessionConfiguration
    }

    func clearPrivateCache() {
        Self.privateCache.removeAllCachedResponses()
    }

    nonisolated func loadNormalizedJPEG(
        from url: URL,
        cacheScope: RemoteMediaCacheScope = .private
    ) async throws -> Data {
        try await loadNormalizedJPEGResult(
            from: url,
            cacheScope: cacheScope
        ).normalizedJPEG
    }

    nonisolated func loadNormalizedJPEGResult(
        from url: URL,
        cacheScope: RemoteMediaCacheScope = .private
    ) async throws -> RemoteMediaLoadResult {
        let data = try await loadData(from: url, cacheScope: cacheScope)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as NSDictionary?,
              let width = properties[kCGImagePropertyPixelWidth as String] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight as String] as? NSNumber,
              width.intValue > 0,
              height.intValue > 0,
              width.intValue <= limits.maximumWidth,
              height.intValue <= limits.maximumHeight,
              width.intValue * height.intValue <= limits.maximumPixels else {
            throw RemoteMediaLoadError.imageTooLarge
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limits.maximumDimension,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            throw RemoteMediaLoadError.invalidImage
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            "public.jpeg" as CFString,
            1,
            nil
        ) else {
            throw RemoteMediaLoadError.invalidImage
        }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 0.94,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw RemoteMediaLoadError.invalidImage
        }
        guard output.length <= limits.maximumResponseBytes else {
            throw RemoteMediaLoadError.responseTooLarge
        }
        return RemoteMediaLoadResult(
            normalizedJPEG: output as Data,
            sourceByteCount: data.count
        )
    }

    nonisolated func loadImage(
        from url: URL,
        cacheScope: RemoteMediaCacheScope = .private
    ) async throws -> UIImage {
        let data = try await loadData(from: url, cacheScope: cacheScope)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?,
              let width = properties[kCGImagePropertyPixelWidth as String] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight as String] as? NSNumber,
              width.intValue > 0, height.intValue > 0,
              width.intValue <= limits.maximumWidth,
              height.intValue <= limits.maximumHeight,
              width.intValue * height.intValue <= limits.maximumPixels else {
            throw RemoteMediaLoadError.imageTooLarge
        }
        // Display the downloaded pixels directly. Re-encoding introduces loss and
        // delays replacing the low-resolution placeholder with the full photo.
        guard let image = UIImage(data: data, scale: 1) else {
            throw RemoteMediaLoadError.invalidImage
        }
        return image
    }

    nonisolated private func loadData(
        from url: URL,
        cacheScope: RemoteMediaCacheScope
    ) async throws -> Data {
        guard let allowedHost,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == allowedHost else {
            throw RemoteMediaLoadError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.cachePolicy = .useProtocolCachePolicy
        let delegate = RemoteMediaSessionDelegate(allowedHost: allowedHost)
        let configuration: URLSessionConfiguration
        if let sessionConfiguration {
            configuration = sessionConfiguration
        } else {
            configuration = cacheScope == .public ? .default : .ephemeral
            configuration.urlCache = cacheScope == .public
                ? Self.publicCache
                : Self.privateCache
            configuration.requestCachePolicy = .useProtocolCachePolicy
        }
        let session: URLSession
        if sessionConfiguration != nil {
            session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        } else {
            session = await Self.sessions.session(host: allowedHost, scope: cacheScope, configuration: configuration)
        }
        defer {
            if sessionConfiguration != nil { session.invalidateAndCancel() }
        }

        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw RemoteMediaLoadError.invalidResponse
        }
        guard response.statusCode >= 200, response.statusCode < 300 else {
            throw RemoteMediaLoadError.unacceptableStatus
        }
        guard response.url?.host?.lowercased() == allowedHost,
              response.url?.scheme?.lowercased() == "https" else {
            throw RemoteMediaLoadError.invalidRedirect
        }
        guard response.mimeType?.lowercased() == "image/jpeg" else {
            throw RemoteMediaLoadError.unacceptableContentType
        }
        let expectedLength = response.expectedContentLength
        if expectedLength > Int64(limits.maximumResponseBytes) {
            throw RemoteMediaLoadError.responseTooLarge
        }

        var data = Data()
        if expectedLength > 0,
           expectedLength <= Int64(limits.maximumResponseBytes) {
            data.reserveCapacity(Int(expectedLength))
        }
        for try await byte in bytes {
            guard data.count < limits.maximumResponseBytes else {
                throw RemoteMediaLoadError.responseTooLarge
            }
            data.append(byte)
        }
        guard !data.isEmpty else { throw RemoteMediaLoadError.invalidImage }
        return data
    }
}

struct AvatarImportedAsset: @unchecked Sendable {
    let jpeg: Data
    let image: UIImage
}

enum PhotoImportPipeline {
    enum ImportError: Error {
        case missingData
        case invalidImage
        case encodingFailed
    }

    private static let log = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "app.firstgram.snap",
        category: "photo-import"
    )

    static func mark(_ name: StaticString) {
        os_signpost(.event, log: log, name: name)
    }

    static func prepare(_ data: Data) async throws -> PreparedPostImage {
        let signpostID = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: "photo_import", signpostID: signpostID)
        defer { os_signpost(.end, log: log, name: "photo_import", signpostID: signpostID) }

        let prepared = try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                    throw ImportError.invalidImage
                }

                let sourceCoordinate = coordinate(from: source)

                let full = try adaptiveJPEGData(
                    source: source,
                    maximumDimension: 4096,
                    startingQuality: 0.94,
                    minimumQuality: 0.86,
                    targetBytes: 8_000_000
                )
                let thumbnail = try adaptiveJPEGData(
                    source: source,
                    maximumDimension: 640,
                    startingQuality: 0.72,
                    minimumQuality: 0.60,
                    targetBytes: 80_000,
                    fallbackDimension: 512
                )
                let tags = RecommendationTagger.tags(from: thumbnail.data)

                return PreparedPostImage(
                    fullJPEG: full.data,
                    thumbnailJPEG: thumbnail.data,
                    pixelWidth: full.width,
                    pixelHeight: full.height,
                    sourceCoordinate: sourceCoordinate,
                    recommendationTags: tags
                )
            }
        }.value
        os_signpost(.event, log: log, name: "image_prepared", signpostID: signpostID)
        return prepared
    }

    static func sourceCoordinate(from data: Data) -> GeoCoordinate? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return coordinate(from: source)
    }

    static func prepareCreatorKit(_ data: Data) async throws -> CreatorKitImportedAsset {
        let prepared = try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                    throw ImportError.invalidImage
                }

                let full = try jpegData(
                    source: source,
                    maximumDimension: 2048,
                    compressionQuality: 0.85
                )
                let preview = try jpegData(
                    source: source,
                    maximumDimension: 640,
                    compressionQuality: 0.85
                )
                guard let sourceImage = image(from: full.data),
                      let previewImage = image(from: preview.data) else {
                    throw ImportError.invalidImage
                }

                return CreatorKitImportedAsset(
                    sourceJPEG: full.data,
                    previewJPEG: preview.data,
                    sourceImage: sourceImage,
                    previewImage: previewImage,
                    pixelWidth: full.width,
                    pixelHeight: full.height
                )
            }
        }.value
        return prepared
    }

    static func prepareAvatar(_ data: Data) async throws -> AvatarImportedAsset {
        try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                    throw ImportError.invalidImage
                }
                let prepared = try jpegData(
                    source: source,
                    maximumDimension: 512,
                    compressionQuality: 0.85
                )
                guard let image = image(from: prepared.data) else {
                    throw ImportError.invalidImage
                }
                return AvatarImportedAsset(jpeg: prepared.data, image: image)
            }
        }.value
    }

    static func prepareAvatarSource(_ data: Data) async throws -> UIImage {
        try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                    throw ImportError.invalidImage
                }
                let prepared = try jpegData(
                    source: source,
                    maximumDimension: 2048,
                    compressionQuality: 0.92
                )
                guard let image = image(from: prepared.data) else {
                    throw ImportError.invalidImage
                }
                return image
            }
        }.value
    }

    static func prepareCreatorKitBatch(_ data: [Data?], maximumConcurrent: Int = 2) async -> [CreatorKitImportedAsset?] {
        guard !data.isEmpty else { return [] }
        let concurrency = max(1, maximumConcurrent)
        var assets = Array<CreatorKitImportedAsset?>(repeating: nil, count: data.count)

        for batchStart in stride(from: 0, to: data.count, by: concurrency) {
            let batchEnd = min(batchStart + concurrency, data.count)
            let batch = data[batchStart ..< batchEnd]
            await withTaskGroup(of: (Int, CreatorKitImportedAsset?).self) { group in
                for (offset, item) in batch.enumerated() {
                    group.addTask {
                        guard let item,
                              let asset = try? await prepareCreatorKit(item) else {
                            return (offset, nil)
                        }
                        return (offset, asset)
                    }
                }
                for await (offset, asset) in group {
                    assets[batchStart + offset] = asset
                }
            }
        }
        return assets
    }

    private static func image(from data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return UIImage(cgImage: image)
    }

    private static func coordinate(from source: CGImageSource) -> GeoCoordinate? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as NSDictionary?,
              let gps = properties[kCGImagePropertyGPSDictionary as String]
                as? NSDictionary,
              let latitude = gpsNumber(gps, key: kCGImagePropertyGPSLatitude),
              let longitude = gpsNumber(gps, key: kCGImagePropertyGPSLongitude)
        else { return nil }

        let latitudeReference = gps[kCGImagePropertyGPSLatitudeRef as String]
            as? String
        let longitudeReference = gps[kCGImagePropertyGPSLongitudeRef as String]
            as? String
        let signedLatitude = latitudeReference?.uppercased() == "S"
            ? -abs(latitude)
            : abs(latitude)
        let signedLongitude = longitudeReference?.uppercased() == "W"
            ? -abs(longitude)
            : abs(longitude)
        let coordinate = GeoCoordinate(
            latitude: signedLatitude,
            longitude: signedLongitude
        )
        return coordinate.isValid ? coordinate : nil
    }

    private static func gpsNumber(_ dictionary: NSDictionary, key: CFString) -> Double? {
        let value = dictionary[key as String]
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private static func jpegData(
        source: CGImageSource,
        maximumDimension: Int,
        compressionQuality: Double
    ) throws -> (data: Data, width: Int, height: Int) {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumDimension,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            throw ImportError.invalidImage
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            "public.jpeg" as CFString,
            1,
            nil
        ) else {
            throw ImportError.encodingFailed
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: compressionQuality] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw ImportError.encodingFailed
        }
        return (output as Data, image.width, image.height)
    }

    private static func adaptiveJPEGData(
        source: CGImageSource,
        maximumDimension: Int,
        startingQuality: Double,
        minimumQuality: Double,
        targetBytes: Int,
        fallbackDimension: Int? = nil
    ) throws -> (data: Data, width: Int, height: Int) {
        let dimensions = [maximumDimension, fallbackDimension].compactMap { $0 }
        var smallest: (data: Data, width: Int, height: Int)?
        for dimension in dimensions {
            var quality = startingQuality
            while quality + 0.0001 >= minimumQuality {
                let candidate = try jpegData(
                    source: source,
                    maximumDimension: dimension,
                    compressionQuality: quality
                )
                if smallest == nil || candidate.data.count < smallest!.data.count {
                    smallest = candidate
                }
                if candidate.data.count <= targetBytes { return candidate }
                quality -= 0.04
            }
        }
        guard let smallest else { throw ImportError.encodingFailed }
        return smallest
    }
}

enum RecommendationTagger {
    static let catalog = Set([
        "architecture", "art", "beach", "cafe", "city", "couple", "dessert",
        "drink", "fashion", "flower", "food", "forest", "hotel", "indoor",
        "lake", "minimal", "mountain", "museum", "nature", "night", "ocean",
        "outdoor", "pet", "portrait", "restaurant", "selfie", "shopping",
        "street", "sunset", "travel", "vintage",
    ])

    private static let aliases: [(String, String)] = [
        ("mountain", "mountain"), ("alp", "mountain"), ("beach", "beach"),
        ("seashore", "beach"), ("ocean", "ocean"), ("sea", "ocean"),
        ("lake", "lake"), ("forest", "forest"), ("woodland", "forest"),
        ("flower", "flower"), ("plant", "nature"), ("nature", "nature"),
        ("sunset", "sunset"), ("night", "night"), ("street", "street"),
        ("city", "city"), ("building", "architecture"),
        ("architecture", "architecture"), ("museum", "museum"),
        ("art", "art"), ("painting", "art"), ("portrait", "portrait"),
        ("selfie", "selfie"), ("couple", "couple"), ("fashion", "fashion"),
        ("clothing", "fashion"), ("dog", "pet"), ("cat", "pet"),
        ("pet", "pet"), ("food", "food"), ("dish", "food"),
        ("dessert", "dessert"), ("cake", "dessert"), ("drink", "drink"),
        ("beverage", "drink"), ("coffee", "cafe"), ("cafe", "cafe"),
        ("restaurant", "restaurant"), ("hotel", "hotel"),
        ("shop", "shopping"), ("store", "shopping"),
        ("outdoor", "outdoor"), ("indoor", "indoor"),
    ]

    static func tags(from jpeg: Data) -> [String] {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return []
        }
        let request = VNClassifyImageRequest()
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            return []
        }
        let observations = (request.results ?? []).filter { $0.confidence >= 0.15 }
        var seen = Set<String>()
        var output: [String] = []
        for observation in observations {
            let identifier = observation.identifier.lowercased()
            for (needle, tag) in aliases where identifier.contains(needle) {
                guard catalog.contains(tag), seen.insert(tag).inserted else { continue }
                output.append(tag)
                if output.count == 8 { return output }
            }
        }
        return output
    }
}

struct PostDraftDiskState: Codable, Sendable {
    static let currentVersion = 1

    let version: Int
    var drafts: [PostDraft]
    var serverAcceptedDraftIDs: Set<UUID>
    var acceptedFeedPosts: [AcceptedFeedPostDiskState]

    private enum CodingKeys: String, CodingKey {
        case version, drafts, serverAcceptedDraftIDs, acceptedFeedPosts
    }

    init(
        version: Int = Self.currentVersion,
        drafts: [PostDraft] = [],
        serverAcceptedDraftIDs: Set<UUID> = [],
        acceptedFeedPosts: [AcceptedFeedPostDiskState] = []
    ) {
        self.version = version
        self.drafts = drafts
        self.serverAcceptedDraftIDs = serverAcceptedDraftIDs
        self.acceptedFeedPosts = acceptedFeedPosts
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        drafts = try container.decode([PostDraft].self, forKey: .drafts)
        serverAcceptedDraftIDs = try container.decode(Set<UUID>.self, forKey: .serverAcceptedDraftIDs)
        acceptedFeedPosts = try container.decodeIfPresent(
            [AcceptedFeedPostDiskState].self,
            forKey: .acceptedFeedPosts
        ) ?? []
    }
}

struct AcceptedFeedPostDiskState: Codable, Sendable {
    let draftID: UUID
    let postID: UUID
    let acceptedAt: Date
    let draft: PostDraft
}

struct PostDraftDiskStore: Sendable {
    private static let legacyFileName = "firstgram-post-drafts.json"
    private let applicationSupportDirectory: URL?

    init(baseDirectoryURL: URL? = nil) {
        applicationSupportDirectory = baseDirectoryURL ?? (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ))
    }

    func load(for userID: UUID) -> [PostDraft] {
        loadState(for: userID).drafts
    }

    func loadState(for userID: UUID) -> PostDraftDiskState {
        guard let fileURL = fileURL(for: userID),
              let data = try? Data(contentsOf: fileURL) else {
            return PostDraftDiskState()
        }
        let decoder = JSONDecoder()
        if let state = try? decoder.decode(PostDraftDiskState.self, from: data) {
            guard state.version == PostDraftDiskState.currentVersion else {
                return PostDraftDiskState()
            }
            return sanitized(state)
        }
        guard let drafts = try? decoder.decode([PostDraft].self, from: data) else {
            return PostDraftDiskState()
        }
        return PostDraftDiskState(drafts: drafts)
    }

    func save(_ drafts: [PostDraft], for userID: UUID) {
        save(PostDraftDiskState(drafts: drafts), for: userID)
    }

    func save(_ state: PostDraftDiskState, for userID: UUID) {
        guard let directoryURL = directoryURL(for: userID),
              let fileURL = fileURL(for: userID) else { return }
        let state = sanitized(state)
        if state.drafts.isEmpty && state.acceptedFeedPosts.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(state) else { return }
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete]
            )
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            var protectedDirectoryURL = directoryURL
            try protectedDirectoryURL.setResourceValues(resourceValues)
            try data.write(
                to: fileURL,
                options: [.atomic, .completeFileProtection]
            )
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: fileURL.path
            )
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func delete(for userID: UUID) {
        guard let directoryURL = directoryURL(for: userID) else { return }
        try? FileManager.default.removeItem(at: directoryURL)
    }

    func deleteLegacyFiles() {
        guard let applicationSupportDirectory,
              let contents = try? FileManager.default.contentsOfDirectory(
                at: applicationSupportDirectory,
                includingPropertiesForKeys: nil
              ) else { return }
        for url in contents {
            let name = url.lastPathComponent
            guard name == Self.legacyFileName
                || name.hasPrefix("\(Self.legacyFileName).")
                || name.hasPrefix(".\(Self.legacyFileName).") else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    func fileURL(for userID: UUID) -> URL? {
        directoryURL(for: userID)?.appendingPathComponent("drafts.json")
    }

    private func directoryURL(for userID: UUID) -> URL? {
        applicationSupportDirectory?
            .appendingPathComponent("firstgram-post-drafts", isDirectory: true)
            .appendingPathComponent(userID.uuidString.lowercased(), isDirectory: true)
    }

    private func sanitized(_ state: PostDraftDiskState) -> PostDraftDiskState {
        let draftIDs = Set(state.drafts.map(\.id))
        return PostDraftDiskState(
            drafts: state.drafts,
            serverAcceptedDraftIDs: state.serverAcceptedDraftIDs.intersection(draftIDs),
            acceptedFeedPosts: state.acceptedFeedPosts
        )
    }
}

enum FeedExposurePolicy {
    static let dwellTime: Duration = .seconds(1)

    static func isVisible(frame: CGRect, viewport: CGRect) -> Bool {
        guard frame.width > 0, frame.height > 0 else { return false }
        let intersection = frame.intersection(viewport)
        guard !intersection.isNull, !intersection.isEmpty else { return false }
        return intersection.width * intersection.height >= frame.width * frame.height * 0.5
    }
}

struct FeedCursor: Codable, Equatable, Sendable {
    var score: Double?
    var flowerCount: Int?
    var publishedAt: Date
    var id: UUID
    var sessionID: UUID? = nil
    var ordinal: Int? = nil
}

struct FeedPage: Sendable {
    let posts: [SocialPost]
    let nextCursor: FeedCursor?
}

struct ProfilePostCursor: Sendable, Equatable {
    let publishedAt: Date
    let id: UUID
}

struct ProfilePostPage: Sendable {
    let posts: [SocialPost]
    let nextCursor: ProfilePostCursor?
}

struct PostSubmission: Sendable, Equatable {
    let status: PostStatus
    let postID: UUID?
    let moderationStatus: String?
}

enum ActivityScope: String, CaseIterable, Codable, Hashable, Sendable {
    case all
    case following
}

enum ActivityKind: String, Codable, Sendable {
    case postPublished = "post_published"
    case flowerSent = "flower_sent"
}

struct ActivityCursor: Codable, Equatable, Sendable {
    let occurredAt: Date
    let eventID: String
}

struct ActivityEvent: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let kind: ActivityKind
    let occurredAt: Date
    let actor: SocialProfile
    let recipientID: UUID?
    let recipientHandle: String?
    let recipientDisplayName: String?
    var post: SocialPost

    var actorName: String {
        if let displayName = actor.displayName?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !displayName.isEmpty {
            return displayName
        }
        return "@\(actor.handle)"
    }

    var recipientName: String? {
        if let displayName = recipientDisplayName?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !displayName.isEmpty {
            return displayName
        }
        return recipientHandle.map { "@\($0)" }
    }

    init(
        id: String,
        kind: ActivityKind,
        occurredAt: Date,
        actor: SocialProfile,
        recipientID: UUID?,
        recipientHandle: String?,
        recipientDisplayName: String?,
        post: SocialPost
    ) {
        self.id = id
        self.kind = kind
        self.occurredAt = occurredAt
        self.actor = actor
        self.recipientID = recipientID
        self.recipientHandle = recipientHandle
        self.recipientDisplayName = recipientDisplayName
        self.post = post
    }

    private enum CodingKeys: String, CodingKey {
        case eventID = "event_id"
        case kind = "event_kind"
        case occurredAt = "occurred_at"
        case actorID = "actor_id"
        case actorHandle = "actor_handle"
        case actorDisplayName = "actor_display_name"
        case actorAvatarPath = "actor_avatar_path"
        case recipientID = "recipient_id"
        case recipientHandle = "recipient_handle"
        case recipientDisplayName = "recipient_display_name"
        case postID = "post_id"
        case postAuthorID = "post_author_id"
        case postHandle = "post_handle"
        case postDisplayName = "post_display_name"
        case postAvatarPath = "post_avatar_path"
        case locationID = "location_id"
        case locationName = "location_name"
        case latitude, longitude, caption
        case fullPath = "full_path"
        case thumbnailPath = "thumbnail_path"
        case storageBucket = "storage_bucket"
        case pixelWidth = "pixel_width"
        case pixelHeight = "pixel_height"
        case flowerCount = "flower_count"
        case publishedAt = "published_at"
        case score
        case viewerFlowered = "viewer_flowered"
        case viewerBookmarked = "viewer_bookmarked"
        case isPublic = "is_public"
        case templateRevision = "template_revision"
        case templateRevokedAt = "template_revoked_at"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .eventID)
        kind = try values.decode(ActivityKind.self, forKey: .kind)
        occurredAt = try values.decode(Date.self, forKey: .occurredAt)
        actor = SocialProfile(
            id: try values.decode(UUID.self, forKey: .actorID),
            handle: try values.decode(String.self, forKey: .actorHandle),
            displayName: try values.decodeIfPresent(String.self, forKey: .actorDisplayName),
            bio: nil,
            avatarPath: try values.decodeIfPresent(String.self, forKey: .actorAvatarPath)
        )
        recipientID = try values.decodeIfPresent(UUID.self, forKey: .recipientID)
        recipientHandle = try values.decodeIfPresent(String.self, forKey: .recipientHandle)
        recipientDisplayName = try values.decodeIfPresent(String.self, forKey: .recipientDisplayName)
        post = SocialPost(
            id: try values.decode(UUID.self, forKey: .postID),
            authorID: try values.decode(UUID.self, forKey: .postAuthorID),
            handle: try values.decode(String.self, forKey: .postHandle),
            displayName: try values.decodeIfPresent(String.self, forKey: .postDisplayName),
            avatarPath: try values.decodeIfPresent(String.self, forKey: .postAvatarPath),
            locationID: try values.decodeIfPresent(UUID.self, forKey: .locationID),
            locationName: try values.decodeIfPresent(String.self, forKey: .locationName),
            latitude: try values.decodeIfPresent(Double.self, forKey: .latitude),
            longitude: try values.decodeIfPresent(Double.self, forKey: .longitude),
            caption: try values.decodeIfPresent(String.self, forKey: .caption),
            fullPath: try values.decode(String.self, forKey: .fullPath),
            thumbnailPath: try values.decode(String.self, forKey: .thumbnailPath),
            storageBucket: try values.decodeIfPresent(
                String.self,
                forKey: .storageBucket
            ) ?? "post-media",
            pixelWidth: try values.decode(Int.self, forKey: .pixelWidth),
            pixelHeight: try values.decode(Int.self, forKey: .pixelHeight),
            flowerCount: try values.decode(Int.self, forKey: .flowerCount),
            publishedAt: try values.decode(Date.self, forKey: .publishedAt),
            score: try values.decode(Double.self, forKey: .score),
            viewerFlowered: try values.decode(Bool.self, forKey: .viewerFlowered),
            viewerBookmarked: try values.decode(Bool.self, forKey: .viewerBookmarked),
            isPublic: try values.decode(Bool.self, forKey: .isPublic),
            templateRevision: try values.decode(Int.self, forKey: .templateRevision),
            templateRevokedAt: try values.decodeIfPresent(Date.self, forKey: .templateRevokedAt)
        )
    }
}

struct ActivityPage: Sendable {
    let events: [ActivityEvent]
    let nextCursor: ActivityCursor?
}

struct ActivityFeedState: Equatable, Sendable {
    var events: [ActivityEvent] = []
    var cursor: ActivityCursor?
    var isLoading = false
    var hasMore = true
    var failed = false
}

enum ProfileLoadState: Equatable, Sendable {
    case loading
    case loaded
    case failed
}

struct AvatarUploadTicket: Decodable, Sendable, Equatable {
    let ticketID: UUID
    let path: String
    let token: String
    let expiresAt: Date
}

struct AvatarUpdateResult: Decodable, Sendable, Equatable {
    let avatarPath: String
}

enum AvatarUpdateState: Equatable, Sendable {
    case idle
    case uploading
    case failed
}

protocol SocialRepository: Sendable {
    func updateAnalyticsPreferences(allowed: Bool, noticeVersion: String) async throws -> CompliancePreferences
    func fetchCombinedPrivacyPreferences() async throws -> CompliancePreferences
    func updateCombinedPrivacyPreferences(age13OrOver: Bool, allowed: Bool, noticeVersion: String) async throws -> CompliancePreferences
    func observeSession() -> AsyncStream<AuthSession?>
    func fetchRevenueCatAppUserID() async throws -> UUID
    func fetchProfileIDStatus() async throws -> ProfileIDStatus
    func claimProfileID(_ value: String) async throws -> String
    func fetchCompliancePreferences() async throws -> CompliancePreferences
    func updateCompliancePreferences(
        age13OrOver: Bool,
        moderationConsent: Bool
    ) async throws -> CompliancePreferences
    func signInWithApple(
        identityToken: String,
        nonce: String?,
        fullName: String?
    ) async throws
    func signIn(email: String, password: String) async throws
    func sendMagicLink(email: String) async throws
    func handleAuthCallback(_ url: URL) async throws
    func signOut() async throws
    func fetchExplore(cursor: FeedCursor?) async throws -> FeedPage
    func fetchBookmarkRecommendations(cursor: FeedCursor?) async throws -> FeedPage
    func recordFeedSeen(postIDs: [UUID]) async throws
    func fetchBookmarkReferences() async throws -> [SocialBookmarkReference]
    func fetchActivity(scope: ActivityScope, cursor: ActivityCursor?) async throws -> ActivityPage
    func fetchLocationPosts(locationID: UUID, sort: LocationFeedSort, cursor: FeedCursor?) async throws -> FeedPage
    func fetchLocations(minLatitude: Double, minLongitude: Double, maxLatitude: Double, maxLongitude: Double) async throws -> [LocationSummary]
    func fetchProfileOverview(userID: UUID) async throws -> SocialProfileOverview
    func fetchProfilePosts(userID: UUID) async throws -> [SocialPost]
    func fetchProfilePostPage(userID: UUID, cursor: ProfilePostCursor?) async throws -> ProfilePostPage
    func createPost(draft: PostDraft) async throws -> PostStatus
    func createPost(draft: PostDraft, onProgress: @escaping @Sendable (Double) async -> Void) async throws -> PostStatus
    func createPostResult(draft: PostDraft, onProgress: @escaping @Sendable (Double) async -> Void) async throws -> PostSubmission
    func setFlower(postID: UUID, active: Bool) async throws -> (active: Bool, count: Int)
    func toggleFlower(postID: UUID) async throws -> (active: Bool, count: Int)
    func toggleBookmark(postID: UUID) async throws -> Bool
    func toggleFollow(userID: UUID) async throws -> FollowResult
    func updateProfile(
        userID: UUID,
        bio: String?,
        link: ProfileLinkUpdate?,
        avatarJPEG: Data?
    ) async throws -> Bool
    func report(postID: UUID, reason: ReportReason) async throws -> ReportSubmission
    func block(userID: UUID) async throws
    func fetchBlockedUsers() async throws -> [BlockedUser]
    func unblock(userID: UUID) async throws
    func deletePost(postID: UUID) async throws
    func fetchTemplateStatuses(postIDs: [UUID]) async throws -> [SocialTemplateStatus]
    func setPostTemplatePermission(
        postID: UUID,
        allowsTemplateUse: Bool
    ) async throws -> SocialTemplateStatus
    func deleteAccount() async throws
    func authorizedMediaURL(
        postID: UUID,
        variant: String,
        purpose: PostMediaPurpose
    ) async throws -> URL
    func publicPostMediaURL(path: String) -> URL?
    func publicAvatarURL(path: String) -> URL?

    // Creator Kit store + F coin
    func fetchStore() async throws -> StoreSnapshot
    func fetchKitMapPhotos(locationID: UUID) async throws -> [KitMapPhoto]
    func purchaseKit(kitID: UUID) async throws -> KitPurchaseCommandResult
    func kitPhotos(kitID: UUID) async throws -> [KitPhotoAsset]
    func rateKit(kitID: UUID, rating: Int) async throws -> KitRatingSummary

    // Membership (invite -> creator; legacy Pro review flow remains supported)
    func fetchMembershipStatus() async throws -> MembershipStatus
    func redeemInvite(code: String) async throws -> String
    func createCreatorInvite() async throws -> CreatorInviteCreated
    func listCreatorInvites() async throws -> [CreatorInviteSummary]
    func revokeCreatorInvite(id: UUID) async throws
    func requestCreatorReview() async throws -> String?
    func listCreatorApplications() async throws -> [CreatorApplicationSummary]
    func reviewCreatorApplication(
        applicantID: UUID,
        approve: Bool,
        note: String?
    ) async throws -> String?

    // Creator kit authoring
    func creatorKitUploadSlots(count: Int) async throws -> [KitUploadSlot]
    func uploadKitPhoto(_ data: Data, target: KitUploadTarget) async throws
    func saveCreatorKit(_ input: CreatorKitInput) async throws -> UUID
    func publishCreatorKit(kitID: UUID) async throws

    // Creator earnings + payout
    func fetchCreatorEarnings() async throws -> CreatorEarningsOverview
    func setCreatorPayoutAccount(_ input: CreatorPayoutAccountInput) async throws
    func requestCreatorPayout(amountTWD: Int) async throws -> CreatorPayoutReceipt
}

extension SocialRepository {
    func updateAnalyticsPreferences(allowed: Bool, noticeVersion: String) async throws -> CompliancePreferences {
        throw URLError(.unsupportedURL)
    }
    func fetchCombinedPrivacyPreferences() async throws -> CompliancePreferences {
        try await fetchCompliancePreferences()
    }
    func updateCombinedPrivacyPreferences(age13OrOver: Bool, allowed: Bool, noticeVersion: String) async throws -> CompliancePreferences {
        throw URLError(.unsupportedURL)
    }
    func setFlower(postID: UUID, active: Bool) async throws -> (active: Bool, count: Int) {
        throw URLError(.unsupportedURL)
    }

    func recordFeedSeen(postIDs: [UUID]) async throws {}

    func fetchProfilePostPage(userID: UUID, cursor: ProfilePostCursor?) async throws -> ProfilePostPage {
        let posts = try await fetchProfilePosts(userID: userID)
        let remaining = posts.filter { post in
            guard let cursor else { return true }
            return post.publishedAt < cursor.publishedAt
                || (post.publishedAt == cursor.publishedAt && post.id.uuidString < cursor.id.uuidString)
        }
        let page = Array(remaining.prefix(12))
        let last = page.last
        return ProfilePostPage(posts: page, nextCursor: remaining.count > page.count
            ? last.map { ProfilePostCursor(publishedAt: $0.publishedAt, id: $0.id) } : nil)
    }

    func createPostResult(draft: PostDraft, onProgress: @escaping @Sendable (Double) async -> Void) async throws -> PostSubmission {
        let status = try await createPost(draft: draft)
        await onProgress(1)
        return PostSubmission(status: status, postID: nil, moderationStatus: nil)
    }

    func createPost(draft: PostDraft, onProgress: @escaping @Sendable (Double) async -> Void) async throws -> PostStatus {
        let status = try await createPost(draft: draft)
        await onProgress(1)
        return status
    }
}

enum SocialMediaProcessor {
    static func creatorKitMedia(
        from image: UIImage,
        isCover: Bool = false
    ) throws -> CreatorKitPreparedMedia {
        guard let normalized = render(image, maximumDimension: 2048),
              let thumbnail = render(image, maximumDimension: 640),
              let preview = render(image, maximumDimension: 24),
              let fullData = normalized.jpegData(compressionQuality: 0.85),
              let thumbnailData = thumbnail.jpegData(compressionQuality: 0.75),
              let previewData = preview.jpegData(compressionQuality: 0.45) else {
            throw URLError(.cannotDecodeContentData)
        }
        return CreatorKitPreparedMedia(
            fullJPEG: fullData,
            thumbnailJPEG: thumbnailData,
            previewJPEG: previewData,
            pixelWidth: Int(normalized.size.width * normalized.scale),
            pixelHeight: Int(normalized.size.height * normalized.scale)
        )
    }

    static func draft(from image: UIImage, location: LocationSummary?) throws -> PostDraft {
        guard let normalized = render(image, maximumDimension: 4096),
              let thumbnail = render(image, maximumDimension: 640),
              let fallbackThumbnail = render(image, maximumDimension: 512),
              let fullData = adaptiveJPEG(
                normalized,
                startingQuality: 0.94,
                minimumQuality: 0.86,
                targetBytes: 8_000_000
              ),
              let thumbnailData = adaptiveJPEG(
                thumbnail,
                startingQuality: 0.72,
                minimumQuality: 0.60,
                targetBytes: 80_000,
                fallback: fallbackThumbnail
              ) else {
            throw URLError(.cannotDecodeContentData)
        }
        return PostDraft(
            id: UUID(),
            fullJPEG: fullData,
            thumbnailJPEG: thumbnailData,
            pixelWidth: Int(normalized.size.width * normalized.scale),
            pixelHeight: Int(normalized.size.height * normalized.scale),
            caption: nil,
            location: location,
            preciseCoordinate: nil,
            isPublic: false,
            allowsTemplateUse: false,
            recommendationTags: RecommendationTagger.tags(from: thumbnailData)
        )
    }

    private static func adaptiveJPEG(
        _ image: UIImage,
        startingQuality: CGFloat,
        minimumQuality: CGFloat,
        targetBytes: Int,
        fallback: UIImage? = nil
    ) -> Data? {
        var smallest: Data?
        for candidateImage in [image, fallback].compactMap({ $0 }) {
            var quality = startingQuality
            while quality + 0.0001 >= minimumQuality {
                guard let candidate = candidateImage.jpegData(
                    compressionQuality: quality
                ) else { return nil }
                if smallest == nil || candidate.count < smallest!.count {
                    smallest = candidate
                }
                if candidate.count <= targetBytes { return candidate }
                quality -= 0.04
            }
        }
        return smallest
    }

    private static func render(_ image: UIImage, maximumDimension: CGFloat) -> UIImage? {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let scale = min(1, maximumDimension / max(pixelWidth, pixelHeight))
        let size = CGSize(width: max(1, floor(pixelWidth * scale)), height: max(1, floor(pixelHeight * scale)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIColor.black.setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
