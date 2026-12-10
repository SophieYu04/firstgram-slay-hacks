import Foundation

// MARK: - F coin configuration

enum FCoinConfiguration {
    static let offeringID = "fcoin_v1"
    static let currencyCode = "FCOIN"

    // Fixed App Store consumable coin packs. Product IDs mirror f_coin_packs.
    static let coinAmountsByProductID = [
        "app.firstgram.snap.fcoin.30": 30,
        "app.firstgram.snap.fcoin.160": 160,
        "app.firstgram.snap.fcoin.330_": 330,
    ]

    static let packProductIDs = coinAmountsByProductID
        .sorted { $0.value < $1.value }
        .map(\.key)

    static func coinAmount(for productID: String) -> Int? {
        coinAmountsByProductID[productID]
    }
}

// MARK: - Store DTOs

struct StoreSnapshot: Decodable, Sendable, Equatable {
    let kits: [KitListing]
    let openRefundDebt: Int
    let fcoinPurchasePresentationEnabled: Bool
    let kitSpendingEnabled: Bool
    let activeKitCommand: ActiveKitCommandSummary?

    private enum CodingKeys: String, CodingKey {
        case kits
        case openRefundDebt
        case fcoinPurchasePresentationEnabled
        case kitSpendingEnabled
        case activeKitCommand
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kits = try container.decode([KitListing].self, forKey: .kits)
        let decodedRefundDebt = try container.decode(
            Int.self,
            forKey: .openRefundDebt
        )
        guard decodedRefundDebt >= 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .openRefundDebt,
                in: container,
                debugDescription: "openRefundDebt must be nonnegative"
            )
        }
        openRefundDebt = decodedRefundDebt
        fcoinPurchasePresentationEnabled = try container.decode(
            Bool.self,
            forKey: .fcoinPurchasePresentationEnabled
        )
        kitSpendingEnabled = try container.decode(
            Bool.self,
            forKey: .kitSpendingEnabled
        )
        activeKitCommand = try container.decodeIfPresent(
            ActiveKitCommandSummary.self,
            forKey: .activeKitCommand
        )
    }
}

struct ActiveKitCommandSummary: Decodable, Sendable, Equatable {
    let commandID: UUID
    let orderID: UUID
    let state: String
}

enum KitPurchaseCommandState: String, Decodable, Sendable, Equatable {
    case committed
    case pending
    case alreadyOwned = "already_owned"
}

enum KitPreviewProtection {
    /// Map previews retain a soft protection blur for unowned viewers. The
    /// Store intentionally shows the same cover without this visual treatment.
    static let unownedBlurRadius: CGFloat = 12

    static func blurRadius(owned: Bool) -> CGFloat {
        owned ? 0 : unownedBlurRadius
    }
}

enum KitPurchaseAction: Equatable {
    case confirm
    case openFcoinStore
    case unavailable
}

enum KitPurchasePolicy {
    static func action(
        for kit: KitListing,
        balance: Int,
        isCommerceAvailable: Bool,
        fcoinPurchasePresentationEnabled: Bool,
        kitSpendingEnabled: Bool,
        openRefundDebt: Int,
        activeKitCommand: ActiveKitCommandSummary?,
        isBusy: Bool
    ) -> KitPurchaseAction {
        guard !isBusy,
              isCommerceAvailable,
              fcoinPurchasePresentationEnabled || balance >= kit.priceCoins,
              kitSpendingEnabled,
              openRefundDebt == 0,
              activeKitCommand == nil else {
            return .unavailable
        }
        return balance >= kit.priceCoins ? .confirm : .openFcoinStore
    }
}

struct KitPurchaseCommandResult: Decodable, Sendable, Equatable {
    let commandID: UUID
    let orderID: UUID
    let state: KitPurchaseCommandState

    var grantsOwnership: Bool {
        state == .committed || state == .alreadyOwned
    }
}

struct KitListing: Decodable, Sendable, Equatable, Identifiable {
    let id: UUID
    let title: String
    let description: String?
    let priceCoins: Int
    let locationNames: [String]
    let previewURL: URL?
    let ownedThumbnailURL: URL?
    let owned: Bool
    let averageRating: Double?
    let ratingCount: Int
    let viewerRating: Int?

    private enum CodingKeys: String, CodingKey {
        case id, title, description, priceCoins, locationNames, previewURL
        case ownedThumbnailURL, owned
        case averageRating, ratingCount, viewerRating
    }

    init(
        id: UUID,
        title: String,
        description: String?,
        priceCoins: Int,
        locationNames: [String],
        previewURL: URL?,
        ownedThumbnailURL: URL?,
        owned: Bool,
        averageRating: Double? = nil,
        ratingCount: Int = 0,
        viewerRating: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.priceCoins = priceCoins
        self.locationNames = locationNames
        self.previewURL = previewURL
        self.ownedThumbnailURL = ownedThumbnailURL
        self.owned = owned
        self.averageRating = averageRating
        self.ratingCount = ratingCount
        self.viewerRating = viewerRating
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        priceCoins = try container.decode(Int.self, forKey: .priceCoins)
        locationNames = try container.decodeIfPresent([String].self, forKey: .locationNames) ?? []
        previewURL = try container.decodeIfPresent(URL.self, forKey: .previewURL)
        ownedThumbnailURL = try container.decodeIfPresent(URL.self, forKey: .ownedThumbnailURL)
        owned = try container.decode(Bool.self, forKey: .owned)
        averageRating = try container.decodeIfPresent(Double.self, forKey: .averageRating)
        ratingCount = try container.decodeIfPresent(Int.self, forKey: .ratingCount) ?? 0
        viewerRating = try container.decodeIfPresent(Int.self, forKey: .viewerRating)
    }

    /// `previewURL` is the clear cover. `ownedThumbnailURL` remains available
    /// for compatibility with the paid-kit response contract.
    var displayImageURL: URL? {
        owned ? (ownedThumbnailURL ?? previewURL) : previewURL
    }

    func applying(_ summary: KitRatingSummary) -> KitListing {
        .init(
            id: id,
            title: title,
            description: description,
            priceCoins: priceCoins,
            locationNames: locationNames,
            previewURL: previewURL,
            ownedThumbnailURL: ownedThumbnailURL,
            owned: owned,
            averageRating: summary.averageRating,
            ratingCount: summary.ratingCount,
            viewerRating: summary.rating
        )
    }
}

struct KitRatingSummary: Decodable, Sendable, Equatable {
    let kitID: UUID
    let rating: Int
    let averageRating: Double
    let ratingCount: Int
}

struct KitMapPhoto: Decodable, Sendable, Equatable, Identifiable {
    let id: String
    let kitID: UUID
    let position: Int
    let locationID: UUID
    let locationName: String
    let latitude: Double
    let longitude: Double
    let title: String
    let priceCoins: Int
    let locationNames: [String]
    let publishedAt: Date
    let previewURL: URL?
    let ownedThumbnailURL: URL?
    let ownedFullURL: URL?
    let owned: Bool

    var displayImageURL: URL? {
        owned ? (ownedThumbnailURL ?? previewURL) : previewURL
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kitID
        case position
        case locationID
        case locationName
        case latitude
        case longitude
        case title
        case priceCoins
        case locationNames
        case publishedAt
        case previewURL
        case ownedThumbnailURL
        case ownedFullURL
        case owned
    }
}

// Legacy bounds-response model retained so older view fixtures and clients can
// continue decoding the compatibility response from map-kits.
struct KitMapPreview: Decodable, Sendable, Equatable, Identifiable {
    let id: UUID
    let locationID: UUID
    let locationName: String
    let latitude: Double
    let longitude: Double
    let title: String
    let priceCoins: Int
    let locationNames: [String]
    let previewURL: URL?
    let ownedThumbnailURL: URL?
    let owned: Bool

    var displayImageURL: URL? {
        owned ? (ownedThumbnailURL ?? previewURL) : previewURL
    }

    private enum CodingKeys: String, CodingKey {
        case id = "kitID"
        case locationID
        case locationName
        case latitude
        case longitude
        case title
        case priceCoins
        case locationNames
        case previewURL
        case ownedThumbnailURL
        case owned
    }
}

enum MapLocationMediaItem: Identifiable, Equatable, Sendable {
    case post(SocialPost)
    case kit(KitMapPhoto)

    var id: String {
        switch self {
        case .post(let post): return "post-\(post.id.uuidString)"
        case .kit(let photo): return "kit-\(photo.id)"
        }
    }
}

struct KitPhotoAsset: Decodable, Sendable, Equatable {
    let position: Int
    let fullURL: URL?
    let thumbnailURL: URL?
    let pixelWidth: Int
    let pixelHeight: Int
    let locationName: String?
    let latitude: Double?
    let longitude: Double?
    let locationKind: String?
    let locationID: UUID?
    let mapKitIdentifier: String?
    let description: String?
    let aspectRatio: String?
}

// MARK: - Membership DTOs

struct MembershipStatus: Decodable, Sendable, Equatable {
    let isPro: Bool
    let applicationStatus: String?
    let isCreator: Bool
    let isAdmin: Bool

    init(
        isPro: Bool,
        applicationStatus: String?,
        isCreator: Bool,
        isAdmin: Bool = false
    ) {
        self.isPro = isPro
        self.applicationStatus = applicationStatus
        self.isCreator = isCreator
        self.isAdmin = isAdmin
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isPro = try container.decode(Bool.self, forKey: .isPro)
        applicationStatus = try container.decodeIfPresent(
            String.self,
            forKey: .applicationStatus
        )
        isCreator = try container.decode(Bool.self, forKey: .isCreator)
        isAdmin = try container.decodeIfPresent(Bool.self, forKey: .isAdmin) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case isPro
        case applicationStatus
        case isCreator
        case isAdmin
    }
}

struct CreatorApplicationSummary: Decodable, Sendable, Equatable, Identifiable {
    let userID: UUID
    let handle: String?
    let status: String
    let createdAt: Date
    let updatedAt: Date

    var id: UUID { userID }
}

struct CreatorInviteCreated: Decodable, Sendable, Equatable {
    let id: UUID
    let code: String
    let expiresAt: Date
}

struct CreatorInviteSummary: Decodable, Sendable, Equatable, Identifiable {
    let id: UUID
    let codeSuffix: String
    let expiresAt: Date
    let active: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case codeSuffix
        case expiresAt
        case active
    }
}

// MARK: - Creator upload DTOs

enum CreatorKitRightsAgreement {
    static let version = "creator-kit-rights-2026-08-09-v1"
}

enum CreatorKitPublishError: Error, Equatable, Sendable {
    case notApprovedCreator
    case draftNotFound
    case invalidDraft
    case rightsAttestationRequired
    case rightsAttestationStale
    case requestFailed(statusCode: Int)
}

struct KitUploadSlot: Sendable, Equatable {
    let ticketID: UUID
    let position: Int
    let slotID: UUID
    let full: KitUploadTarget
    let thumbnail: KitUploadTarget
    let preview: KitUploadTarget
}

struct KitUploadTarget: Decodable, Sendable, Equatable {
    let path: String
}

struct CreatorKitPhotoInput: Encodable, Sendable, Equatable {
    let position: Int
    let slotID: UUID
    let pixelWidth: Int
    let pixelHeight: Int
    let locationName: String?
    let locationLatitude: Double?
    let locationLongitude: Double?
    let locationKind: String?
    let locationID: UUID?
    let mapKitIdentifier: String?
    let description: String?
    let aspectRatio: String?

    enum CodingKeys: String, CodingKey {
        case position
        case slotID = "slot_id"
        case pixelWidth = "pixel_width"
        case pixelHeight = "pixel_height"
        case locationName = "location_name"
        case locationLatitude = "location_latitude"
        case locationLongitude = "location_longitude"
        case locationKind = "location_kind"
        case locationID = "location_id"
        case mapKitIdentifier = "mapkit_identifier"
        case description
        case aspectRatio = "aspect_ratio"
    }
}

struct CreatorKitInput: Sendable, Equatable {
    var kitID: UUID?
    var uploadTicketID: UUID
    var title: String
    var description: String?
    var priceCoins: Int
    var photos: [CreatorKitPhotoInput]
    var rightsAttestationAccepted: Bool
    var rightsAgreementVersion: String
}

// MARK: - Creator earnings + payout DTOs

struct CreatorEarningsOverview: Decodable, Sendable, Equatable {
    let totalEarnedTWD: Int
    let availableTWD: Int
    let hasAccount: Bool
    let accountHolderName: String?
    let bankCode: String?
    let accountNumber: String?
}

enum CreatorPayoutError: Error, Equatable, Sendable {
    case amountBelowTransferFee
    case unavailable

    static func mappedHTTPStatus(_ status: Int) -> CreatorPayoutError {
        status == 422 ? .amountBelowTransferFee : .unavailable
    }
}

struct CreatorPayoutAccountInput: Sendable, Equatable {
    var accountHolderName: String
    var bankCode: String
    var accountNumber: String
}

struct CreatorPayoutReceipt: Decodable, Sendable, Equatable {
    let payoutID: UUID
    let amountTWD: Int
    let status: String
    let requestedAt: Date
}
