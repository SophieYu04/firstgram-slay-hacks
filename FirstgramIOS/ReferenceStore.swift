import UIKit
import Photos
import ImageIO
import CoreImage

/// Reference-only raster preparation. Originals never pass through this cache for export.
enum ReferencePreview {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    nonisolated static func file(_ url: URL, limit: Int = 2048) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: limit,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
    nonisolated static func raster(_ image: UIImage, limit: Int = 2048) -> UIImage {
        var pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        if let cg = image.cgImage {
            switch image.imageOrientation {
            case .left, .right, .leftMirrored, .rightMirrored: pixels = CGSize(width: cg.height, height: cg.width)
            default: pixels = CGSize(width: cg.width, height: cg.height)
            }
        }
        let ratio = min(1, CGFloat(limit) / max(pixels.width, pixels.height, 1))
        let size = CGSize(width: max(1, floor(pixels.width * ratio)), height: max(1, floor(pixels.height * ratio)))
        if let cg = image.cgImage {
            let orientation: Int32
            switch image.imageOrientation {
            case .up: orientation = 1
            case .upMirrored: orientation = 2
            case .down: orientation = 3
            case .downMirrored: orientation = 4
            case .leftMirrored: orientation = 5
            case .right: orientation = 6
            case .rightMirrored: orientation = 7
            case .left: orientation = 8
            @unknown default: orientation = 1
            }
            let source = CIImage(cgImage: cg).oriented(forExifOrientation: orientation)
            let normalized = source.transformed(by: CGAffineTransform(translationX: -source.extent.minX, y: -source.extent.minY))
            let scaled = normalized.transformed(by: CGAffineTransform(scaleX: size.width / source.extent.width, y: size.height / source.extent.height))
            if let output = context.createCGImage(scaled, from: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()) {
                return UIImage(cgImage: output)
            }
        }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }
}

enum ReferenceSource: String, Codable { case local, saved, hit }

enum ReferenceAnalysisMode: String, Codable, CaseIterable {
    case humanBoxes
    case noAnalysis
    case locationBuildingAndPerson

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        switch value {
        case Self.humanBoxes.rawValue:
            self = .humanBoxes
        case Self.noAnalysis.rawValue, "foodDishOutline", "foodReferenceMask":
            self = .noAnalysis
        case Self.locationBuildingAndPerson.rawValue:
            self = .locationBuildingAndPerson
        default:
            self = .humanBoxes
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum ReferenceImageLoadResult {
    case image(UIImage, templateRevision: Int?)
    case unavailable
    case failed
}

private final class ReferenceImageContinuationBox {
    private let lock = NSLock()
    private var hasResumed = false
    private let continuation: CheckedContinuation<ReferenceImageLoadResult, Never>

    init(_ continuation: CheckedContinuation<ReferenceImageLoadResult, Never>) {
        self.continuation = continuation
    }

    func resume(_ result: ReferenceImageLoadResult) {
        lock.lock()
        guard !hasResumed else {
            lock.unlock()
            return
        }
        hasResumed = true
        lock.unlock()
        continuation.resume(returning: result)
    }
}

struct ReferenceItem: Codable, Hashable {
    let id: String
    var source: ReferenceSource
    let displayName: String
    var imageLocation: String
    var isSaved: Bool
    let createdAt: Date
    let analysisMode: ReferenceAnalysisMode
    let sourcePostID: UUID?
    var sourceTemplateRevision: Int?
    var photoAssetLocalIdentifier: String?
    var brandTemplate: BrandTemplate? = nil
    var brandOwnerID: UUID? = nil

    init(
        id: String,
        source: ReferenceSource,
        displayName: String,
        imageLocation: String,
        isSaved: Bool,
        createdAt: Date,
        analysisMode: ReferenceAnalysisMode = .humanBoxes,
        sourcePostID: UUID? = nil,
        sourceTemplateRevision: Int? = nil,
        photoAssetLocalIdentifier: String? = nil
    ) {
        self.id = id
        self.source = source
        self.displayName = displayName
        self.imageLocation = imageLocation
        self.isSaved = isSaved
        self.createdAt = createdAt
        self.analysisMode = analysisMode
        self.sourcePostID = sourcePostID
        self.sourceTemplateRevision = sourceTemplateRevision
        self.photoAssetLocalIdentifier = photoAssetLocalIdentifier
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, displayName, imageLocation, isSaved, createdAt, analysisMode
        case sourcePostID, sourceTemplateRevision, photoAssetLocalIdentifier, brandTemplate, brandOwnerID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        brandOwnerID = try container.decodeIfPresent(UUID.self, forKey: .brandOwnerID)
        brandTemplate = try container.decodeIfPresent(BrandTemplate.self, forKey: .brandTemplate)
        id = try container.decode(String.self, forKey: .id)
        source = try container.decode(ReferenceSource.self, forKey: .source)
        displayName = try container.decode(String.self, forKey: .displayName)
        imageLocation = try container.decode(String.self, forKey: .imageLocation)
        isSaved = try container.decode(Bool.self, forKey: .isSaved)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        analysisMode = try container.decodeIfPresent(
            ReferenceAnalysisMode.self,
            forKey: .analysisMode
        ) ?? .humanBoxes
        sourcePostID = try container.decodeIfPresent(UUID.self, forKey: .sourcePostID)
        sourceTemplateRevision = try container.decodeIfPresent(
            Int.self,
            forKey: .sourceTemplateRevision
        )
        photoAssetLocalIdentifier = try container.decodeIfPresent(
            String.self,
            forKey: .photoAssetLocalIdentifier
        )
    }
}

extension Notification.Name {
    static let firstgramReferenceChanged = Notification.Name("app.firstgram.reference.changed")
}

enum BuiltInTemplateCatalog {
    static let retiredReferenceIDs: Set<String> = [
        "hit-whole-body-lean",
        "hit-whole-body",
        "hit-upper-stand",
        "hit-upper-sit",
        "hit-table",
        "hit-food-waffles"
    ]

    static let poseImageNames = (1...6).map {
        String(format: "pose-template-%02d.jpg", $0)
    }
    static let poseReferenceIDs = (1...6).map {
        String(format: "hit-pose-%02d", $0)
    }
    static let poseCoverImageName = "pose-template-06.jpg"

    static let defaultVisitURL = URL(string: "https://www.instagram.com/firstgram.official")!
    static let visitURLs: [String: URL] = [
        "hit-pose-01": URL(string: "https://www.instagram.com/xiao__0603/")!,
        "hit-pose-02": URL(string: "https://www.instagram.com/xiao__0603/")!
    ]

    static func visitURL(referenceID: String) -> URL {
        visitURLs[referenceID] ?? defaultVisitURL
    }

    static let tableImageNames = (1...6).map {
        String(format: "table-template-%02d.jpg", $0)
    }
    static let tableReferenceIDs = (1...6).map {
        String(format: "hit-table-%02d", $0)
    }
    static let tableCoverImageName = "table-template-05.jpg"
}

@MainActor
final class ReferenceStore {
    static let selectedIDKey = "firstgram.selectedReferenceID"
    static let taipei101PilotReferenceID = "location-taipei-101-goal"
    static let taipei101PilotResource = "location-taipei-101-goal.jpg"
    static let maxInMemoryLibraryItems = 10
    private static let localItemsKey = "firstgram.localReferenceItems"
    private static let localOwnerKey = "firstgram.localReferenceOwnerID"
    private var hasResolvedLocalOwner = false
    private var localItemsPersistenceKey: String {
        hasResolvedLocalOwner ? Self.localItemsKey : "firstgram.guestReferenceItems"
    }
    private var selectedPersistenceKey: String {
        hasResolvedLocalOwner ? Self.selectedIDKey : "firstgram.guestSelectedReferenceID"
    }
    private static let memoryPrefix = "memory:"
    private static let photoPrefix = "photo:"
    private static let socialPrefix = "social:"
    private static let kitPrefix = "kit:"

    private(set) var selected: ReferenceItem?
    // Persisted records contain only Saved items. Unsaved Library items live in memoryLibraryItems.
    private(set) var localItems: [ReferenceItem] = []
    private var memoryLibraryItems: [ReferenceItem] = []
    private var transientItems: [ReferenceItem] = []
    private var transientImages: [String: UIImage] = [:]
    private var resolvedImages: [String: UIImage] = [:]
    private let thumbnailCache = NSCache<NSString, UIImage>()
    private var imageLoadTasks: [String: Task<ReferenceImageLoadResult, Never>] = [:]
    private var imageLoadGeneration = UUID()
    var loadingGeneration: UUID { imageLoadGeneration }
    private var originalSources: [String: () async -> UIImage?] = [:]
    private var cacheMetadata: [String: ReferenceItem] = [:]
    private var cacheUse: [String: UInt64] = [:]
    private var cacheClock: UInt64 = 0
    static let imageCacheBudget = 64 * 1024 * 1024
    var imageCacheCost: Int { (Array(transientImages.values) + Array(resolvedImages.values)).reduce(0) { $0 + Self.imageCost($1) } }
    private static func imageCost(_ image: UIImage) -> Int { (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0) }
    private func touch(_ item: ReferenceItem) { cacheClock &+= 1; cacheUse[item.id] = cacheClock; cacheMetadata[item.id] = item }
    var socialReferenceThumbnailProvider: ((UUID) async -> UIImage?)?
    private var pendingSaveIDs: Set<String> = []
    private var activeSocialBookmarkUserID: UUID?
    var socialTemplateStatusProvider: (([UUID]) async -> [SocialTemplateStatus]?)?
    var socialReferenceImageProvider: ((UUID, Int?) async -> ReferenceImageLoadResult)?
    var socialBookmarkToggleProvider: ((UUID, Int?) async -> Bool?)?
    let framing = ReferenceFramingStore()
    let manualTargetFrames = ManualReferenceFrameStore()
    let personSelections = ReferencePersonSelectionStore()

    private let bundledPoseTemplateItems: [ReferenceItem] = zip(
        BuiltInTemplateCatalog.poseReferenceIDs,
        BuiltInTemplateCatalog.poseImageNames
    ).map { referenceID, imageName in
        ReferenceItem(
            id: referenceID,
            source: .hit,
            displayName: "Pose",
            imageLocation: "bundle:\(imageName)",
            isSaved: false,
            createdAt: .distantPast,
            analysisMode: .humanBoxes
        )
    }

    private let bundledTableTemplateItems: [ReferenceItem] = zip(
        BuiltInTemplateCatalog.tableReferenceIDs,
        BuiltInTemplateCatalog.tableImageNames
    ).map { referenceID, imageName in
        ReferenceItem(
            id: referenceID,
            source: .hit,
            displayName: "Table",
            imageLocation: "bundle:\(imageName)",
            isSaved: false,
            createdAt: .distantPast,
            analysisMode: .noAnalysis
        )
    }

    var poseTemplateItems: [ReferenceItem] { OfficialTemplateStore.shared.items(category: "pose") ?? bundledPoseTemplateItems }
    var tableTemplateItems: [ReferenceItem] { OfficialTemplateStore.shared.items(category: "table") ?? bundledTableTemplateItems }

    func connectOfficialTemplates() {
        OfficialTemplateStore.shared.protectedPaths = { [weak self] in
            guard let self else { return [] }
            var items = self.localItems + (self.selected.map { [$0] } ?? [])
            for key in ["firstgram.localReferenceItems", "firstgram.guestReferenceItems"] {
                if let data = UserDefaults.standard.data(forKey: key),
                   let saved = try? JSONDecoder().decode([ReferenceItem].self, from: data) { items += saved }
            }
            return items.map(\.imageLocation)
        }
        OfficialTemplateStore.shared.contentChanged = { [weak self] in
            guard let self else { return }
            self.personSelections.clear { referenceID in
                guard referenceID.hasPrefix("official-"), let digest = referenceID.split(separator: "-").last,
                      OfficialTemplateRelease.isDigest(String(digest)) else { return false }
                return OfficialTemplateStore.shared.isRevoked(path: OfficialTemplateStore.file(String(digest)).path)
            }
            let revoked = self.localItems.filter { OfficialTemplateStore.shared.isRevoked(path: $0.imageLocation) }
            for item in revoked { self.resolvedImages.removeValue(forKey: item.id); self.manualTargetFrames.clear(referenceID: item.id); self.personSelections.clear(referenceID: item.id) }
            self.localItems.removeAll { OfficialTemplateStore.shared.isRevoked(path: $0.imageLocation) }
            if let selected = self.selected, OfficialTemplateStore.shared.isRevoked(path: selected.imageLocation) { self.select(nil) }
            self.persistLocalItems()
            NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
        }
    }

    var hitTemplateItems: [ReferenceItem] { poseTemplateItems + tableTemplateItems }

    // Kept separate from the Home recommendations so the camera's Hit tab can
    // have its own feed while reusing the same offline reference assets.
    let hitFeedItems: [ReferenceItem] = [
        ReferenceItem(id: "feed-window-light", source: .hit, displayName: "Window Light", imageLocation: "bundle:pose-template-01.jpg", isSaved: false, createdAt: .distantPast),
        ReferenceItem(id: "feed-soft-lean", source: .hit, displayName: "Soft Lean", imageLocation: "bundle:pose-template-02.jpg", isSaved: false, createdAt: .distantPast),
        ReferenceItem(id: "feed-clean-frame", source: .hit, displayName: "Clean Frame", imageLocation: "bundle:pose-template-03.jpg", isSaved: false, createdAt: .distantPast),
        ReferenceItem(id: "feed-seated-angle", source: .hit, displayName: "Seated Angle", imageLocation: "bundle:pose-template-04.jpg", isSaved: false, createdAt: .distantPast),
        ReferenceItem(id: "feed-low-angle", source: .hit, displayName: "Low Angle", imageLocation: "bundle:pose-template-05.jpg", isSaved: false, createdAt: .distantPast),
        ReferenceItem(id: "feed-shoulder-turn", source: .hit, displayName: "Shoulder Turn", imageLocation: "bundle:pose-template-06.jpg", isSaved: false, createdAt: .distantPast)
    ]

    init() { restoreLocalItems() }

    private func restoreLocalItems() {
        localItems = []
        selected = nil
        if let data = UserDefaults.standard.data(forKey: localItemsPersistenceKey),
           let decoded = try? JSONDecoder().decode([ReferenceItem].self, from: data) {
            let saved = decoded
                .filter(\.isSaved)
                .map(normalizePersistedItem)
                .filter { !Self.isRetiredBuiltInReferenceID($0.id) }
            localItems = saved
            if saved != decoded {
                for item in decoded where !item.isSaved {
                    removeManagedFile(for: item)
                }
                persistLocalItems()
            }
        }

        // Restore only a reference the user explicitly selected and that still exists.
        if let selectedID = UserDefaults.standard.string(forKey: selectedPersistenceKey),
           let item = allItems.first(where: { $0.id == selectedID }) {
            selected = item
        } else {
            UserDefaults.standard.removeObject(forKey: selectedPersistenceKey)
        }
    }

    private var taipei101PilotItem: ReferenceItem? {
        let name = Self.taipei101PilotResource as NSString
        guard Bundle.main.url(
            forResource: name.deletingPathExtension,
            withExtension: name.pathExtension
        ) != nil else { return nil }
        return ReferenceItem(
            id: Self.taipei101PilotReferenceID,
            source: .hit,
            displayName: "Taipei 101",
            imageLocation: "bundle:\(Self.taipei101PilotResource)",
            isSaved: false,
            createdAt: .distantPast,
            analysisMode: .locationBuildingAndPerson
        )
    }

    func cacheBrandTemplate(_ template: BrandTemplate) async -> ReferenceItem? {
        let owner = BehaviorAnalytics.shared.userID
        let directory = Self.brandReferencesDirectory()
            .appendingPathComponent(owner?.uuidString ?? "guest", isDirectory: true)
        let file = directory.appendingPathComponent("\(template.creative_id.uuidString).jpg")
        if !FileManager.default.fileExists(atPath: file.path) {
            guard template.image_url.scheme == "https", template.image_url.host == SocialConfiguration.bundled?.baseURL.host,
                  let image = try? await BoundedRemoteMediaLoader().loadImage(from: template.image_url),
                  let data = image.jpegData(compressionQuality: 0.9), data.count <= 5_000_000 else { return nil }
            guard BehaviorAnalytics.shared.userID == owner else { return nil }
            do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch { return nil }
        }
        guard UIImage(contentsOfFile: file.path) != nil else { return nil }
        var item = ReferenceItem(id: "brand-\(template.creative_id.uuidString)", source: .hit,
            displayName: "", imageLocation: "brand:\(owner?.uuidString ?? "guest")/\(template.creative_id.uuidString).jpg", isSaved: false, createdAt: Date(),
            analysisMode: template.kind == "pose" ? .humanBoxes : .noAnalysis)
        item.brandTemplate = template
        item.brandOwnerID = owner
        return item
    }

    func claimLegacyTemplateSaves(userID: UUID) {
        guard !UserDefaults.standard.bool(forKey: "growth-legacy-template-owner-claimed") else { return }
        for index in localItems.indices where localItems[index].brandTemplate == nil && localItems[index].brandOwnerID == nil &&
            (localItems[index].imageLocation.hasPrefix("bundle:") || localItems[index].imageLocation.hasPrefix("kit:")) {
            localItems[index].brandOwnerID = userID
        }
        persistLocalItems()
        UserDefaults.standard.set(true, forKey: "growth-legacy-template-owner-claimed")
    }

    func syncBrandSaves() async {
        let owner = BehaviorAnalytics.shared.userID
        guard owner != nil, !BehaviorAnalytics.shared.hasPendingSaves else { return }
        let revision = BehaviorAnalytics.shared.saveStateRevision
        let saved = BehaviorAnalytics.shared.savedTemplates
        var restored: [ReferenceItem] = []
        for template in saved {
            if var item = await cacheBrandTemplate(template) { item.source = .saved; item.isSaved = true; restored.append(item) }
        }
        guard owner == BehaviorAnalytics.shared.userID, revision == BehaviorAnalytics.shared.saveStateRevision, !BehaviorAnalytics.shared.hasPendingSaves else { return }
        let remoteIDs = Set(BehaviorAnalytics.shared.savedReferenceIDs)
        localItems.removeAll { item in
            guard item.brandOwnerID == owner else { return false }
            return item.brandTemplate != nil || (item.imageLocation.hasPrefix("bundle:") || item.imageLocation.hasPrefix("kit:")) && !remoteIDs.contains(item.id.replacingOccurrences(of: "saved-", with: ""))
        }
        for id in BehaviorAnalytics.shared.savedReferenceIDs {
            if let hit = hitTemplateItems.first(where: { $0.id == id }), !localItems.contains(where: { $0.id == "saved-" + id && $0.brandOwnerID == owner }) {
                var item = ReferenceItem(id: "saved-" + id, source: .saved, displayName: hit.displayName, imageLocation: hit.imageLocation, isSaved: true, createdAt: Date(), analysisMode: hit.analysisMode)
                item.brandTemplate = nil; item.brandOwnerID = owner
                restored.append(item)
            }
        }
        localItems.insert(contentsOf: restored, at: 0); persistLocalItems()
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
    }

    var hasTaipei101Pilot: Bool { taipei101PilotItem != nil }
    var hitItems: [ReferenceItem] {
        hitTemplateItems + hitFeedItems + (taipei101PilotItem.map { [$0] } ?? [])
    }
    var selectableTemplateItems: [ReferenceItem] {
        hitItems
    }
    var allItems: [ReferenceItem] {
        savedItems + memoryLibraryItems + transientItems + selectableTemplateItems
    }
    var libraryItems: [ReferenceItem] { memoryLibraryItems }
    var savedItems: [ReferenceItem] {
        localItems.filter {
            $0.isSaved && (!($0.brandTemplate != nil || $0.imageLocation.hasPrefix("bundle:") || $0.imageLocation.hasPrefix("kit:")) || $0.brandOwnerID == activeSocialBookmarkUserID) &&
                ($0.sourcePostID == nil || activeSocialBookmarkUserID != nil)
        }
    }

    func image(for item: ReferenceItem) -> UIImage? {
        guard !OfficialTemplateStore.shared.isRevoked(path: item.imageLocation) else { return nil }
        if let image = transientImages[item.imageLocation] {
            touch(item)
            return image
        }
        if let image = resolvedImages[item.id] {
            touch(item)
            return image
        }
        return nil
    }

    private func fileURL(for item: ReferenceItem) -> URL? {
        if item.imageLocation.hasPrefix("bundle:") {
            let name = String(item.imageLocation.dropFirst("bundle:".count))
            return Bundle.main.url(forResource: name, withExtension: nil)
        }
        if item.imageLocation.hasPrefix(Self.kitPrefix) {
            return Self.kitReferencesDirectory().appendingPathComponent(String(item.imageLocation.dropFirst(Self.kitPrefix.count)))
        }
        if item.imageLocation.hasPrefix("brand:") {
            return Self.brandReferencesDirectory().appendingPathComponent(String(item.imageLocation.dropFirst("brand:".count)))
        }
        if item.imageLocation.hasPrefix(Self.memoryPrefix) || item.imageLocation.hasPrefix(Self.photoPrefix) || item.imageLocation.hasPrefix(Self.socialPrefix) { return nil }
        return URL(fileURLWithPath: item.imageLocation)
    }

    func select(_ item: ReferenceItem?) {
        selected = item
        if let item { touch(item) }
        enforceImageBudget()
        if let item, !item.imageLocation.hasPrefix(Self.memoryPrefix) {
            UserDefaults.standard.set(item.id, forKey: selectedPersistenceKey)
        } else {
            UserDefaults.standard.removeObject(forKey: selectedPersistenceKey)
        }
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
        if let item, image(for: item) == nil {
            Task { [weak self] in
                guard let self, self.selected?.id == item.id else { return }
                await self.restoreSelectedReferenceImage()
            }
        }
    }

    @discardableResult
    func makeInMemoryReference(
        _ image: UIImage,
        analysisMode: ReferenceAnalysisMode? = nil,
        photoAssetLocalIdentifier: String? = nil,
        originalSource: (() async -> UIImage?)? = nil
    ) async throws -> ReferenceItem {
        let generation = imageLoadGeneration
        let image = await Task.detached(priority: .userInitiated) { ReferencePreview.raster(image) }.value
        guard generation == imageLoadGeneration, !Task.isCancelled else { throw CancellationError() }
        let id = UUID().uuidString
        let imageLocation = "\(Self.memoryPrefix)\(id)"
        let item = ReferenceItem(
            id: id,
            source: .local,
            displayName: "In-Memory Reference",
            imageLocation: imageLocation,
            isSaved: false,
            createdAt: Date(),
            analysisMode: analysisMode ?? selected?.analysisMode ?? .humanBoxes,
            photoAssetLocalIdentifier: photoAssetLocalIdentifier
        )
        if let originalSource { originalSources[id] = originalSource }
        memoryLibraryItems.insert(item, at: 0)
        transientImages[imageLocation] = image
        touch(item)
        trimInMemoryLibrary()
        enforceImageBudget(protecting: item.id)
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
        return item
    }

    private func makeTransientReference(
        _ image: UIImage,
        postID: UUID,
        templateRevision: Int
    ) -> ReferenceItem {
        let id = "social-\(postID.uuidString.lowercased())"
        let imageLocation = "\(Self.memoryPrefix)\(id)"
        transientItems.removeAll { $0.id == id }
        transientImages.removeValue(forKey: imageLocation)
        let item = ReferenceItem(
            id: id,
            source: .hit,
            displayName: "",
            imageLocation: imageLocation,
            isSaved: false,
            createdAt: Date(),
            analysisMode: .humanBoxes,
            sourcePostID: postID,
            sourceTemplateRevision: templateRevision
        )
        transientItems.insert(item, at: 0)
        transientImages[imageLocation] = image
        return item
    }

    func selectIfAvailable(_ item: ReferenceItem) async -> Bool {
        let generation = imageLoadGeneration
        guard let postID = item.sourcePostID else {
            select(item)
            return true
        }
        guard let socialTemplateStatusProvider,
              let statuses = await socialTemplateStatusProvider([postID]) else {
            return false
        }
        guard generation == imageLoadGeneration, !Task.isCancelled else { return false }
        guard let status = statuses.first, status.available else {
            reconcileSocialReferences(statuses)
            return false
        }
        var updated = item
        updated.sourceTemplateRevision = status.templateRevision
        updated.imageLocation = item.imageLocation.hasPrefix(Self.memoryPrefix)
            ? item.imageLocation
            : "\(Self.socialPrefix)\(postID.uuidString.lowercased())"
        replace(updated)
        select(updated)
        return true
    }

    // Kept as a compatibility entry point for existing callers and tests. It is RAM-only now.
    func importLocalImage(
        _ image: UIImage,
        analysisMode: ReferenceAnalysisMode? = nil
    ) async throws -> ReferenceItem {
        try await makeInMemoryReference(image, analysisMode: analysisMode)
    }

    func cacheSocialReference(
        _ image: UIImage,
        postID: UUID,
        templateRevision: Int
    ) async throws -> ReferenceItem {
        let generation = imageLoadGeneration
        let image = await Task.detached(priority: .userInitiated) { ReferencePreview.raster(image) }.value
        guard generation == imageLoadGeneration, !Task.isCancelled else { throw CancellationError() }
        let item = makeTransientReference(
            image,
            postID: postID,
            templateRevision: templateRevision
        )
        touch(item)
        enforceImageBudget(protecting: item.id)
        return item
    }

    var cachedSocialPostIDs: [UUID] {
        let ids = localItems.compactMap(\.sourcePostID) + transientItems.compactMap(\.sourcePostID)
        var unique: [UUID] = []
        for id in ids where !unique.contains(id) { unique.append(id) }
        return unique
    }

    func reconcileSocialReferences(_ statuses: [SocialTemplateStatus]) {
        let byID = Dictionary(uniqueKeysWithValues: statuses.map { ($0.postID, $0) })
        var changed = false

        let localRemoved = localItems.filter { item in
            guard let postID = item.sourcePostID else { return false }
            guard let status = byID[postID] else { return true }
            return !status.available
        }
        let transientRemoved = transientItems.filter { item in
            guard let postID = item.sourcePostID else { return false }
            guard let status = byID[postID] else { return true }
            return !status.available
        }
        let removedIDs = Set((localRemoved + transientRemoved).map(\.id))
        if !removedIDs.isEmpty {
            localItems.removeAll { removedIDs.contains($0.id) }
            transientItems.removeAll { removedIDs.contains($0.id) }
            for item in localRemoved + transientRemoved {
                removeManagedFile(for: item)
                transientImages.removeValue(forKey: item.imageLocation)
                resolvedImages.removeValue(forKey: item.id)
            }
            if let selected, removedIDs.contains(selected.id) { select(nil) }
            changed = true
        }

        for index in localItems.indices {
            guard let postID = localItems[index].sourcePostID,
                  let status = byID[postID],
                  status.available,
                  localItems[index].sourceTemplateRevision != status.templateRevision else { continue }
            localItems[index].sourceTemplateRevision = status.templateRevision
            localItems[index].imageLocation = "\(Self.socialPrefix)\(postID.uuidString.lowercased())"
            resolvedImages.removeValue(forKey: localItems[index].id)
            if selected?.id == localItems[index].id { selected = localItems[index] }
            changed = true
        }
        for index in transientItems.indices {
            guard let postID = transientItems[index].sourcePostID,
                  let status = byID[postID],
                  status.available,
                  transientItems[index].sourceTemplateRevision != status.templateRevision else { continue }
            transientItems[index].sourceTemplateRevision = status.templateRevision
            if selected?.id == transientItems[index].id { selected = transientItems[index] }
            changed = true
        }

        guard changed else { return }
        persistLocalItems()
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
    }

    func updateSocialBookmarkSession(userID: UUID?) {
        // Authentication restores asynchronously. Do not expose disk state while
        // the account is unknown, or adopt legacy state with no proven owner.
        if let userID, !hasResolvedLocalOwner {
            let owner = UserDefaults.standard.string(forKey: Self.localOwnerKey)
            hasResolvedLocalOwner = true
            restoreLocalItems()
            if owner != userID.uuidString {
                clearPrivateContent()
            } else {
                // Legacy kit records already belong to this proven local owner.
                for index in localItems.indices where localItems[index].imageLocation.hasPrefix(Self.kitPrefix)
                    && localItems[index].brandOwnerID == nil {
                    localItems[index].brandOwnerID = userID
                }
                persistLocalItems()
            }
            UserDefaults.standard.set(userID.uuidString, forKey: Self.localOwnerKey)
        } else if hasResolvedLocalOwner, activeSocialBookmarkUserID != userID {
            clearPrivateContent()
            if let userID {
                UserDefaults.standard.set(userID.uuidString, forKey: Self.localOwnerKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.localOwnerKey)
                hasResolvedLocalOwner = false
                restoreLocalItems()
            }
        }
        if activeSocialBookmarkUserID != userID {
            imageLoadGeneration = UUID()
            imageLoadTasks.values.forEach { $0.cancel() }
            imageLoadTasks.removeAll()
            thumbnailCache.removeAllObjects()
        }
        guard activeSocialBookmarkUserID != userID else { return }
        if selected?.brandTemplate != nil { select(nil) }
        activeSocialBookmarkUserID = userID

        let removed = localItems.filter { $0.sourcePostID != nil }
        let transientRemoved = transientItems.filter { $0.sourcePostID != nil }
        localItems.removeAll { $0.sourcePostID != nil }
        transientItems.removeAll { $0.sourcePostID != nil }
        for item in removed + transientRemoved {
            transientImages.removeValue(forKey: item.imageLocation)
            resolvedImages.removeValue(forKey: item.id)
        }
        if selected?.sourcePostID != nil {
            selected = nil
            UserDefaults.standard.removeObject(forKey: selectedPersistenceKey)
        }
        if !removed.isEmpty { persistLocalItems() }
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
    }

    func reconcileSocialBookmarks(
        _ bookmarks: [SocialBookmarkReference],
        userID: UUID
    ) {
        guard activeSocialBookmarkUserID == userID else { return }

        let bookmarkItems = bookmarks.map { bookmark in
            ReferenceItem(
                id: "social-\(bookmark.postID.uuidString.lowercased())",
                source: .saved,
                displayName: "",
                imageLocation: "\(Self.socialPrefix)\(bookmark.postID.uuidString.lowercased())",
                isSaved: true,
                createdAt: bookmark.createdAt,
                sourcePostID: bookmark.postID,
                sourceTemplateRevision: bookmark.templateRevision
            )
        }
        let bookmarkIDs = Set(bookmarkItems.map(\.id))
        for item in transientItems where bookmarkIDs.contains(item.id) {
            if let image = transientImages[item.imageLocation] {
                resolvedImages[item.id] = image
                touch(item)
                enforceImageBudget(protecting: item.id)
            }
            transientImages.removeValue(forKey: item.imageLocation)
        }
        transientItems.removeAll { bookmarkIDs.contains($0.id) }

        let oldSocialItems = localItems.filter { $0.sourcePostID != nil }
        let removedIDs = Set(oldSocialItems.map(\.id)).subtracting(bookmarkIDs)
        for id in removedIDs { resolvedImages.removeValue(forKey: id) }
        let newItems = bookmarkItems + localItems.filter { $0.sourcePostID == nil }

        if let selected, let postID = selected.sourcePostID {
            if let replacement = bookmarkItems.first(where: { $0.sourcePostID == postID }) {
                self.selected = replacement
            } else {
                self.selected = nil
                UserDefaults.standard.removeObject(forKey: selectedPersistenceKey)
            }
        }

        guard newItems != localItems else { return }
        localItems = newItems
        persistLocalItems()
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
    }

    func toggleSaved(_ item: ReferenceItem, entry: String = "saved") {
        let official = OfficialTemplateStore.isManaged(item.imageLocation) && BehaviorAnalytics.isOfficialReference(item.id)
        let previouslySaved = localItems.contains { $0.id == item.id }
        defer {
            let isSaved = localItems.contains { $0.id == item.id }
            if official && previouslySaved != isSaved {
                BehaviorAnalytics.shared.save(item, active: isSaved, entry: entry)
            }
        }
        if item.brandTemplate == nil, item.sourcePostID == nil,
           item.imageLocation.hasPrefix("bundle:") || item.imageLocation.hasPrefix("kit:") {
            let reference = item.id.replacingOccurrences(of: "saved-", with: "")
            let owner = activeSocialBookmarkUserID
            let active = !localItems.contains { $0.id.replacingOccurrences(of: "saved-", with: "") == reference && $0.brandOwnerID == owner }
            localItems.removeAll { $0.id.replacingOccurrences(of: "saved-", with: "") == reference && $0.brandOwnerID == owner }
            if active {
                var saved = item; saved.source = .saved; saved.isSaved = true; saved.brandOwnerID = owner
                localItems.insert(saved, at: 0)
            }
            persistLocalItems(); BehaviorAnalytics.shared.save(item, active: active, entry: entry)
            NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
            return
        }
        if item.brandTemplate != nil {
            let active = !localItems.contains { $0.brandTemplate?.template_id == item.brandTemplate?.template_id && $0.brandOwnerID == item.brandOwnerID }
            localItems.removeAll { $0.brandTemplate?.template_id == item.brandTemplate?.template_id && $0.brandOwnerID == item.brandOwnerID }
            if active { var saved = item; saved.source = .saved; saved.isSaved = true; localItems.insert(saved, at: 0) }
            persistLocalItems()
            BehaviorAnalytics.shared.save(item, active: active, entry: entry)
            NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
            return
        }
        if let postID = item.sourcePostID,
           let socialBookmarkToggleProvider {
            Task { @MainActor in
                _ = await socialBookmarkToggleProvider(
                    postID,
                    item.sourceTemplateRevision
                )
            }
            return
        }
        if let index = localItems.firstIndex(where: { $0.id == item.id }) {
            let removed = localItems.remove(at: index)
            pendingSaveIDs.remove(removed.id)
            resolvedImages.removeValue(forKey: removed.id)
            if selected?.id == removed.id { select(nil) }
            removeManagedFile(for: removed)
            persistLocalItems()
            NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
            return
        }

        if let memoryItem = memoryLibraryItems.first(where: { $0.id == item.id })
            ?? transientItems.first(where: { $0.id == item.id }) {
            guard let saved = makeSavedItem(from: memoryItem) else {
                pendingSaveIDs.insert(memoryItem.id)
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return
            }
            commitSaved(saved, removingMemoryItemID: memoryItem.id)
            return
        }

        guard let hit = hitItems.first(where: {
            $0.id == item.id
        }) else { return }
        let savedID = OfficialTemplateStore.isManaged(hit.imageLocation) ? hit.id : "saved-\(hit.id)"
        if let existing = localItems.firstIndex(where: { $0.id == savedID }) {
            let removed = localItems.remove(at: existing)
            if selected?.id == removed.id { select(nil) }
        } else {
            localItems.insert(
                ReferenceItem(
                    id: savedID,
                    source: .saved,
                    displayName: hit.displayName,
                    imageLocation: hit.imageLocation,
                    isSaved: true,
                    createdAt: Date(),
                    analysisMode: hit.analysisMode
                ),
                at: 0
            )
        }
        persistLocalItems()
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
    }

    func updatePhotoAssetIdentifier(_ identifier: String, for itemID: String) {
        var updatedItem: ReferenceItem?
        if let index = memoryLibraryItems.firstIndex(where: { $0.id == itemID }) {
            memoryLibraryItems[index].photoAssetLocalIdentifier = identifier
            updatedItem = memoryLibraryItems[index]
            if selected?.id == itemID { selected = memoryLibraryItems[index] }
        }
        if let index = transientItems.firstIndex(where: { $0.id == itemID }) {
            transientItems[index].photoAssetLocalIdentifier = identifier
            updatedItem = transientItems[index]
            if selected?.id == itemID { selected = transientItems[index] }
        }
        if let index = localItems.firstIndex(where: { $0.id == itemID }) {
            localItems[index].photoAssetLocalIdentifier = identifier
            localItems[index].imageLocation = "\(Self.photoPrefix)\(identifier)"
            updatedItem = localItems[index]
            if selected?.id == itemID { selected = localItems[index] }
            persistLocalItems()
        }

        if pendingSaveIDs.remove(itemID) != nil,
           let updatedItem,
           let saved = makeSavedItem(from: updatedItem) {
            commitSaved(saved, removingMemoryItemID: itemID)
        } else {
            NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
        }
    }

    func cancelPendingSave(for itemID: String) {
        pendingSaveIDs.remove(itemID)
    }

    func requestPhotoTrackingAccessIfNeeded() async {
        guard localItems.contains(where: { $0.photoAssetLocalIdentifier != nil }) else { return }
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        reconcileSavedPhotoAssets()
    }

    func reconcileSavedPhotoAssets() {
        // Limited or denied access cannot distinguish a deleted asset from an inaccessible one.
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        let tracked = localItems.compactMap(\.photoAssetLocalIdentifier)
        guard !tracked.isEmpty else { return }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: tracked, options: nil)
        var existing = Set<String>()
        assets.enumerateObjects { asset, _, _ in existing.insert(asset.localIdentifier) }
        let removed = localItems.filter {
            guard let identifier = $0.photoAssetLocalIdentifier else { return false }
            return !existing.contains(identifier)
        }
        guard !removed.isEmpty else { return }
        let removedIDs = Set(removed.map(\.id))
        localItems.removeAll { removedIDs.contains($0.id) }
        for item in removed {
            removeManagedFile(for: item)
            resolvedImages.removeValue(forKey: item.id)
        }
        if let selected, removedIDs.contains(selected.id) { select(nil) }
        persistLocalItems()
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
    }

    func delete(_ item: ReferenceItem) {
        originalSources[item.id] = nil
        cacheUse[item.id] = nil
        cacheMetadata[item.id] = nil
        manualTargetFrames.clear(referenceID: item.id)
        personSelections.clear(referenceID: item.id)
        if let index = localItems.firstIndex(where: { $0.id == item.id }) {
            let removed = localItems.remove(at: index)
            pendingSaveIDs.remove(removed.id)
            resolvedImages.removeValue(forKey: removed.id)
            removeManagedFile(for: removed)
            if selected?.id == removed.id { select(nil) }
            persistLocalItems()
            NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
            return
        }

        let wasMemoryItem = memoryLibraryItems.contains { $0.id == item.id }
        memoryLibraryItems.removeAll { $0.id == item.id }
        transientItems.removeAll { $0.id == item.id }
        transientImages.removeValue(forKey: item.imageLocation)
        resolvedImages.removeValue(forKey: item.id)
        pendingSaveIDs.remove(item.id)
        if wasMemoryItem || selected?.id == item.id {
            if selected?.id == item.id { select(nil) }
            NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
        }
    }

    func clearPrivateContent() {
        imageLoadGeneration = UUID()
        imageLoadTasks.values.forEach { $0.cancel() }
        imageLoadTasks.removeAll()
        thumbnailCache.removeAllObjects()
        let preserved = localItems.filter { $0.imageLocation.hasPrefix("bundle:") && $0.brandOwnerID == nil }
        let removed = localItems.filter { !$0.imageLocation.hasPrefix("bundle:") || $0.brandOwnerID != nil }
        for item in removed {
            removeManagedFile(for: item)
        }
        for item in memoryLibraryItems + transientItems {
            removeManagedFile(for: item)
        }

        localItems = preserved
        memoryLibraryItems.removeAll()
        transientItems.removeAll()
        transientImages.removeAll()
        resolvedImages.removeAll()
        cacheUse.removeAll()
        cacheMetadata.removeAll()
        originalSources.removeAll()
        pendingSaveIDs.removeAll()

        if let selected,
           preserved.contains(where: { $0.id == selected.id }) {
            self.selected = selected
            UserDefaults.standard.set(selected.id, forKey: selectedPersistenceKey)
        } else {
            self.selected = nil
            UserDefaults.standard.removeObject(forKey: selectedPersistenceKey)
        }

        try? FileManager.default.removeItem(at: Self.kitReferencesDirectory())
        framing.clear()
        manualTargetFrames.clear()
        personSelections.clear()
        persistLocalItems()
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
    }

    func loadThumbnail(for item: ReferenceItem) async -> UIImage? {
        guard !OfficialTemplateStore.shared.isRevoked(path: item.imageLocation) else { return nil }
        let generation = imageLoadGeneration
        let key = "\(item.id)-\(item.sourceTemplateRevision ?? 0)" as NSString
        if let cached = thumbnailCache.object(forKey: key) { return cached }
        let image: UIImage?
        if let local = self.image(for: item) { image = local }
        else if let url = fileURL(for: item) { image = await Task.detached(priority: .utility) { ReferencePreview.file(url, limit: 480) }.value }
        else if let identifier = item.photoAssetLocalIdentifier {
            if case .image(let loaded, _) = await loadPhotoAssetImage(identifier, thumbnail: true) { image = loaded }
            else { image = nil }
        } else if let postID = item.sourcePostID {
            image = await socialReferenceThumbnailProvider?(postID)
        } else { image = nil }
        guard !Task.isCancelled, imageLoadGeneration == generation else { return nil }
        if let image {
            let image = await Task.detached(priority: .utility) { ReferencePreview.raster(image, limit: 480) }.value
            guard !Task.isCancelled, imageLoadGeneration == generation else { return nil }
            thumbnailCache.totalCostLimit = 24 * 1_024 * 1_024
            thumbnailCache.setObject(image, forKey: key, cost: (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0))
            return image
        }
        return nil
    }

    func loadImage(for item: ReferenceItem, cacheForSelection: Bool = false) async -> ReferenceImageLoadResult {
        guard !OfficialTemplateStore.shared.isRevoked(path: item.imageLocation) else { return .unavailable }
        if let image = image(for: item) { return .image(image, templateRevision: item.sourceTemplateRevision) }
        let generation = imageLoadGeneration
        let ownsTask = imageLoadTasks[item.id] == nil
        let task: Task<ReferenceImageLoadResult, Never>
        if let pending = imageLoadTasks[item.id] { task = pending }
        else {
            task = Task { await self.resolveImage(for: item) }
            imageLoadTasks[item.id] = task
        }
        var result = await task.value
        if case .image(let image, let revision) = result {
            let preview = await Task.detached(priority: .userInitiated) { ReferencePreview.raster(image) }.value
            result = .image(preview, templateRevision: revision)
        }
        guard !OfficialTemplateStore.shared.isRevoked(path: item.imageLocation) else { return .unavailable }
        guard generation == imageLoadGeneration else { return .failed }
        // A cancelled waiter still owns cleanup of its completed shared task.
        // Otherwise a failed result stays cached and every retry reuses it.
        if ownsTask { imageLoadTasks[item.id] = nil }
        guard !Task.isCancelled else { return .failed }
        if cacheForSelection, case .image(let image, _) = result { resolvedImages[item.id] = image; touch(item); enforceImageBudget(protecting: item.id) }
        return result
    }

    private func resolveImage(
        for item: ReferenceItem,
        cacheForSelection: Bool = false
    ) async -> ReferenceImageLoadResult {
        if let image = image(for: item) {
            return .image(image, templateRevision: item.sourceTemplateRevision)
        }

        if let url = fileURL(for: item) {
            if let image = await Task.detached(priority: .userInitiated) { ReferencePreview.file(url) }.value {
                return .image(image, templateRevision: item.sourceTemplateRevision)
            }
            return .failed
        }
        if let identifier = item.photoAssetLocalIdentifier {
            let result = await loadPhotoAssetImage(identifier)
            if case .image(let image, _) = result, cacheForSelection {
                resolvedImages[item.id] = image
                touch(item)
                enforceImageBudget(protecting: item.id)
            }
            return result
        }

        if let postID = item.sourcePostID,
           let socialReferenceImageProvider {
            let generation = imageLoadGeneration
            let result = await socialReferenceImageProvider(postID, item.sourceTemplateRevision)
            guard generation == imageLoadGeneration, !Task.isCancelled else { return .failed }
            if case .image(let image, let revision) = result {
                if let revision { updateSocialRevision(postID: postID, revision: revision, itemID: item.id) }
                if cacheForSelection { resolvedImages[item.id] = image }
            }
            return result
        }
        return .failed
    }

    func restoreSelectedReferenceImage() async {
        guard let selected, image(for: selected) == nil else { return }
        let result = await loadImage(for: selected, cacheForSelection: true)
        if case .unavailable = result { delete(selected) }
        if case .image = result {
            NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
        }
    }

    /// Sharing reloads the original; reference previews are never export inputs.
    func originalImage(for item: ReferenceItem) async -> UIImage? {
        let generation = imageLoadGeneration
        let result: UIImage?
        if let source = originalSources[item.id] { result = await source() }
        else if let identifier = item.photoAssetLocalIdentifier {
            if case .image(let image, _) = await loadPhotoAssetImage(identifier, original: true) { result = image }
            else { result = nil }
        } else { result = nil }
        guard generation == imageLoadGeneration, !Task.isCancelled else { return nil }
        return result
    }

    private func enforceImageBudget(protecting incomingID: String? = nil) {
        while imageCacheCost > Self.imageCacheBudget {
            let all = Array(cacheMetadata.values) + memoryLibraryItems + transientItems + localItems
            let candidates = all.filter { $0.id != selected?.id && $0.id != incomingID &&
                (transientImages[$0.imageLocation] != nil || resolvedImages[$0.id] != nil) }
            guard let victim = candidates.min(by: { (cacheUse[$0.id] ?? 0) < (cacheUse[$1.id] ?? 0) }) else { break }
            transientImages[victim.imageLocation] = nil
            resolvedImages[victim.id] = nil
            cacheUse[victim.id] = nil
            cacheMetadata[victim.id] = nil
            originalSources[victim.id] = nil
            if victim.imageLocation.hasPrefix(Self.memoryPrefix), victim.photoAssetLocalIdentifier == nil, victim.sourcePostID == nil {
                personSelections.clear(referenceID: victim.id)
                memoryLibraryItems.removeAll { $0.id == victim.id }
                transientItems.removeAll { $0.id == victim.id }
                pendingSaveIDs.remove(victim.id)
            }
        }
    }

    private func trimInMemoryLibrary() {
        while memoryLibraryItems.count > Self.maxInMemoryLibraryItems {
            guard let index = memoryLibraryItems.indices
                .filter({ memoryLibraryItems[$0].id != selected?.id })
                .min(by: { lhs, rhs in
                    (cacheUse[memoryLibraryItems[lhs].id] ?? 0) < (cacheUse[memoryLibraryItems[rhs].id] ?? 0)
                }) else { return }
            let removed = memoryLibraryItems.remove(at: index)
            personSelections.clear(referenceID: removed.id)
            originalSources[removed.id] = nil
            transientImages.removeValue(forKey: removed.imageLocation)
            resolvedImages.removeValue(forKey: removed.id)
            pendingSaveIDs.remove(removed.id)
        }
    }

    private func makeSavedItem(from item: ReferenceItem) -> ReferenceItem? {
        let imageLocation: String
        if let identifier = item.photoAssetLocalIdentifier {
            imageLocation = "\(Self.photoPrefix)\(identifier)"
        } else if let postID = item.sourcePostID {
            imageLocation = "\(Self.socialPrefix)\(postID.uuidString.lowercased())"
        } else if item.imageLocation.hasPrefix("bundle:") {
            imageLocation = item.imageLocation
        } else {
            return nil
        }
        return ReferenceItem(
            id: item.id,
            source: .saved,
            displayName: item.displayName,
            imageLocation: imageLocation,
            isSaved: true,
            createdAt: item.createdAt,
            analysisMode: item.analysisMode,
            sourcePostID: item.sourcePostID,
            sourceTemplateRevision: item.sourceTemplateRevision,
            photoAssetLocalIdentifier: item.photoAssetLocalIdentifier
        )
    }

    private func commitSaved(_ saved: ReferenceItem, removingMemoryItemID itemID: String) {
        memoryLibraryItems.removeAll { $0.id == itemID }
        transientItems.removeAll { $0.id == itemID }
        transientImages = transientImages.filter { key, _ in
            !key.hasSuffix(itemID)
        }
        resolvedImages.removeValue(forKey: itemID)
        pendingSaveIDs.remove(itemID)
        localItems.removeAll { $0.id == saved.id }
        localItems.insert(saved, at: 0)
        if selected?.id == itemID { select(saved) }
        persistLocalItems()
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
    }

    private func replace(_ item: ReferenceItem) {
        if let index = localItems.firstIndex(where: { $0.id == item.id }) {
            localItems[index] = item
            persistLocalItems()
        }
        if let index = memoryLibraryItems.firstIndex(where: { $0.id == item.id }) {
            memoryLibraryItems[index] = item
        }
        if let index = transientItems.firstIndex(where: { $0.id == item.id }) {
            transientItems[index] = item
        }
    }

    private func updateSocialRevision(postID: UUID, revision: Int, itemID: String) {
        guard let item = allItems.first(where: { $0.id == itemID }) else { return }
        var updated = item
        updated.sourceTemplateRevision = revision
        updated.imageLocation = item.imageLocation.hasPrefix(Self.memoryPrefix)
            ? item.imageLocation
            : "\(Self.socialPrefix)\(postID.uuidString.lowercased())"
        replace(updated)
    }

    private func normalizePersistedItem(_ item: ReferenceItem) -> ReferenceItem {
        var normalized = item
        normalized.source = .saved
        if let identifier = item.photoAssetLocalIdentifier {
            normalized.imageLocation = "\(Self.photoPrefix)\(identifier)"
        } else if let postID = item.sourcePostID {
            normalized.imageLocation = "\(Self.socialPrefix)\(postID.uuidString.lowercased())"
        } else if let template = item.brandTemplate {
            normalized.imageLocation = "brand:\(item.brandOwnerID?.uuidString ?? "guest")/\(template.creative_id.uuidString).jpg"
        }
        return normalized
    }

    private static func isRetiredBuiltInReferenceID(_ id: String) -> Bool {
        BuiltInTemplateCatalog.retiredReferenceIDs.contains(id)
            || BuiltInTemplateCatalog.retiredReferenceIDs.contains(
                id.replacingOccurrences(of: "saved-", with: "")
            )
    }

    private func loadPhotoAssetImage(_ identifier: String, thumbnail: Bool = false, original: Bool = false) async -> ReferenceImageLoadResult {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else { return .failed }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
        guard let asset = assets.firstObject else {
            return status == .authorized ? .unavailable : .failed
        }

        return await withCheckedContinuation { continuation in
            let box = ReferenceImageContinuationBox(continuation)
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = original ? .none : .exact
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: original ? PHImageManagerMaximumSize : (thumbnail ? CGSize(width: 480, height: 480) : CGSize(width: 2048, height: 2048)),
                contentMode: .aspectFit,
                options: options
            ) { image, info in
                if let image,
                   (info?[PHImageResultIsDegradedKey] as? Bool) != true {
                    box.resume(.image(image, templateRevision: nil))
                } else if image == nil || info?[PHImageErrorKey] != nil {
                    box.resume(.failed)
                }
            }
        }
    }

    static func kitReferencesDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("KitReferences", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var mutable = dir
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutable.setResourceValues(values)
        }
        return dir
    }

    @discardableResult
    func importKitReference(
        imageData: Data,
        kitID: UUID,
        position: Int,
        displayName: String,
        analysisMode: ReferenceAnalysisMode
    ) -> ReferenceItem? {
        guard UIImage(data: imageData) != nil else { return nil }
        let kitFolder = kitID.uuidString.lowercased()
        let directory = Self.kitReferencesDirectory().appendingPathComponent(kitFolder, isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let fileURL = directory.appendingPathComponent("\(position).jpg")
        do {
            try imageData.write(to: fileURL, options: [.atomic, .completeFileProtection])
        } catch {
            return nil
        }
        var mutableURL = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)

        let id = "kit-\(kitFolder)-\(position)"
        let imageLocation = "\(Self.kitPrefix)\(kitFolder)/\(position).jpg"
        var item = ReferenceItem(
            id: id,
            source: .saved,
            displayName: displayName,
            imageLocation: imageLocation,
            isSaved: true,
            createdAt: Date(),
            analysisMode: analysisMode
        )
        item.brandOwnerID = activeSocialBookmarkUserID
        localItems.removeAll { $0.id == id }
        localItems.insert(item, at: 0)
        persistLocalItems()
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
        return item
    }

    func importKitReferences(
        _ values: [(position: Int, data: Data, displayName: String)],
        kitID: UUID,
        analysisMode: ReferenceAnalysisMode
    ) -> [ReferenceItem]? {
        guard values.count == 6,
              Set(values.map(\.position)) == Set(1...6),
              values.allSatisfy({ UIImage(data: $0.data) != nil }) else { return nil }
        let root = Self.kitReferencesDirectory()
        let kitFolder = kitID.uuidString.lowercased()
        let destination = root.appendingPathComponent(kitFolder, isDirectory: true)
        let staging = root.appendingPathComponent(".\(kitFolder)-\(UUID().uuidString).pending", isDirectory: true)
        let backup = root.appendingPathComponent(".\(kitFolder)-\(UUID().uuidString).backup", isDirectory: true)
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: staging, withIntermediateDirectories: false)
            for value in values {
                let url = staging.appendingPathComponent("\(value.position).jpg")
                try value.data.write(to: url, options: [.atomic, .completeFileProtection])
            }
            var mutableStaging = staging
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try mutableStaging.setResourceValues(resourceValues)
            let hadExisting = manager.fileExists(atPath: destination.path)
            if hadExisting { try manager.moveItem(at: destination, to: backup) }
            do {
                try manager.moveItem(at: staging, to: destination)
            } catch {
                if hadExisting { try? manager.moveItem(at: backup, to: destination) }
                throw error
            }
            if hadExisting { try? manager.removeItem(at: backup) }
        } catch {
            try? manager.removeItem(at: staging)
            return nil
        }

        let now = Date()
        let items = values.sorted { $0.position < $1.position }.map { value in
            var item = ReferenceItem(
                id: "kit-\(kitFolder)-\(value.position)",
                source: .saved,
                displayName: value.displayName,
                imageLocation: "\(Self.kitPrefix)\(kitFolder)/\(value.position).jpg",
                isSaved: true,
                createdAt: now,
                analysisMode: analysisMode
            )
            item.brandOwnerID = activeSocialBookmarkUserID
            return item
        }
        let itemIDs = Set(items.map(\.id))
        localItems.removeAll { itemIDs.contains($0.id) }
        localItems.insert(contentsOf: items.reversed(), at: 0)
        persistLocalItems()
        NotificationCenter.default.post(name: .firstgramReferenceChanged, object: self)
        return items
    }

    private func removeManagedFile(for item: ReferenceItem) {
        if item.imageLocation.hasPrefix(Self.kitPrefix) {
            let relative = String(item.imageLocation.dropFirst(Self.kitPrefix.count))
            let url = Self.kitReferencesDirectory().appendingPathComponent(relative)
            try? FileManager.default.removeItem(at: url)
            return
        }
        if item.imageLocation.hasPrefix("brand:") {
            if let url = fileURL(for: item) { try? FileManager.default.removeItem(at: url) }
            return
        }
        guard !OfficialTemplateStore.isManaged(item.imageLocation),
              !item.imageLocation.hasPrefix("bundle:"),
              !item.imageLocation.hasPrefix(Self.memoryPrefix),
              !item.imageLocation.hasPrefix(Self.photoPrefix),
              !item.imageLocation.hasPrefix(Self.socialPrefix) else { return }
        try? FileManager.default.removeItem(atPath: item.imageLocation)
    }

    private func persistLocalItems() {
        if let data = try? JSONEncoder().encode(localItems) {
            UserDefaults.standard.set(data, forKey: localItemsPersistenceKey)
        }
    }

    private static func brandReferencesDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BrandReferences", isDirectory: true)
    }

}
