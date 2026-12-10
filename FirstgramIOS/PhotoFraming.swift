import CoreGraphics
import CoreImage
import UIKit

enum PhotoAspectOption: String, Codable, CaseIterable, Sendable {
    case ratio16x9
    case ratio4x3
    case ratio3x2
    case ratio5x4
    case square

    var title: String {
        switch self {
        case .ratio16x9: return "16:9"
        case .ratio4x3: return "4:3"
        case .ratio3x2: return "3:2"
        case .ratio5x4: return "5:4"
        case .square: return "1:1"
        }
    }

    func resolvedAspectRatio() -> CGFloat {
        switch self {
        case .ratio4x3: return 3 / 4
        case .ratio16x9: return 9 / 16
        case .ratio3x2: return 2 / 3
        case .ratio5x4: return 4 / 5
        case .square: return 1
        }
    }
}

enum PhotoFramingGeometry {
    static let fullCropRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    static func referenceAspectRatio(imageSize: CGSize?) -> CGFloat {
        guard let imageSize,
              imageSize.width > 0,
              imageSize.height > 0 else { return 3 / 4 }
        return imageSize.width / imageSize.height
    }

    static func outputFrame(in bounds: CGRect, aspectRatio: CGFloat) -> CGRect {
        guard bounds.width > 0, bounds.height > 0, aspectRatio > 0 else { return .zero }
        let boundsRatio = bounds.width / bounds.height
        let size: CGSize
        if boundsRatio > aspectRatio {
            size = CGSize(width: bounds.height * aspectRatio, height: bounds.height)
        } else {
            size = CGSize(width: bounds.width, height: bounds.width / aspectRatio)
        }
        return CGRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    static func aspectFitFrame(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0,
              imageSize.height > 0,
              bounds.width > 0,
              bounds.height > 0 else { return .zero }
        let scale = min(
            bounds.width / imageSize.width,
            bounds.height / imageSize.height
        )
        let size = CGSize(
            width: imageSize.width * scale,
            height: imageSize.height * scale
        )
        return CGRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    static func centeredCropRect(imageSize: CGSize, outputAspectRatio: CGFloat) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, outputAspectRatio > 0 else {
            return fullCropRect
        }
        let imageRatio = imageSize.width / imageSize.height
        if imageRatio > outputAspectRatio {
            let width = outputAspectRatio / imageRatio
            return CGRect(x: (1 - width) / 2, y: 0, width: width, height: 1)
        }
        let height = imageRatio / outputAspectRatio
        return CGRect(x: 0, y: (1 - height) / 2, width: 1, height: height)
    }

    static func normalizedRect(_ rect: CGRect, relativeTo frame: CGRect) -> CGRect {
        guard frame.width > 0, frame.height > 0 else { return .zero }
        return CGRect(
            x: (rect.minX - frame.minX) / frame.width,
            y: (rect.minY - frame.minY) / frame.height,
            width: rect.width / frame.width,
            height: rect.height / frame.height
        )
    }

    static func clampedCropRect(_ rect: CGRect) -> CGRect {
        let width = min(max(rect.width, 0), 1)
        let height = min(max(rect.height, 0), 1)
        let x = min(max(rect.minX, 0), 1 - width)
        let y = min(max(rect.minY, 0), 1 - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    static func rotatedCanvasSize(imageSize: CGSize, angle: CGFloat) -> CGSize {
        let radians = angle * .pi / 180
        return CGSize(
            width: abs(cos(radians)) * imageSize.width + abs(sin(radians)) * imageSize.height,
            height: abs(sin(radians)) * imageSize.width + abs(cos(radians)) * imageSize.height
        )
    }

    static func sourcePoint(
        fromRotatedCanvasPoint point: CGPoint,
        imageSize: CGSize,
        angle: CGFloat
    ) -> CGPoint {
        let canvasSize = rotatedCanvasSize(imageSize: imageSize, angle: angle)
        let dx = point.x * canvasSize.width - canvasSize.width / 2
        let dy = point.y * canvasSize.height - canvasSize.height / 2
        let radians = -angle * .pi / 180
        return CGPoint(
            x: (imageSize.width / 2 + dx * cos(radians) - dy * sin(radians)) / imageSize.width,
            y: (imageSize.height / 2 + dx * sin(radians) + dy * cos(radians)) / imageSize.height
        )
    }

    static func rotatedCanvasPoint(
        fromSourcePoint point: CGPoint,
        imageSize: CGSize,
        angle: CGFloat
    ) -> CGPoint {
        let canvasSize = rotatedCanvasSize(imageSize: imageSize, angle: angle)
        let dx = point.x * imageSize.width - imageSize.width / 2
        let dy = point.y * imageSize.height - imageSize.height / 2
        let radians = angle * .pi / 180
        return CGPoint(
            x: (canvasSize.width / 2 + dx * cos(radians) - dy * sin(radians)) / canvasSize.width,
            y: (canvasSize.height / 2 + dx * sin(radians) + dy * cos(radians)) / canvasSize.height
        )
    }

    static func sourcePoint(
        fromEffectivePoint point: CGPoint,
        framing: ReferenceCropSelection,
        imageSize: CGSize
    ) -> CGPoint {
        let crop = clampedCropRect(framing.cropRect)
        return sourcePoint(
            fromRotatedCanvasPoint: CGPoint(
                x: crop.minX + point.x * crop.width,
                y: crop.minY + point.y * crop.height
            ),
            imageSize: imageSize,
            angle: framing.angle
        )
    }

    static func effectivePoint(
        fromSourcePoint point: CGPoint,
        framing: ReferenceCropSelection,
        imageSize: CGSize
    ) -> CGPoint? {
        let rotated = rotatedCanvasPoint(fromSourcePoint: point, imageSize: imageSize, angle: framing.angle)
        let crop = clampedCropRect(framing.cropRect)
        guard crop.width > 0, crop.height > 0,
              rotated.x >= crop.minX - 0.0001, rotated.x <= crop.maxX + 0.0001,
              rotated.y >= crop.minY - 0.0001, rotated.y <= crop.maxY + 0.0001 else { return nil }
        return CGPoint(x: (rotated.x - crop.minX) / crop.width, y: (rotated.y - crop.minY) / crop.height)
    }

    static func sourceRect(
        fromEffectiveRect rect: CGRect,
        framing: ReferenceCropSelection,
        imageSize: CGSize
    ) -> CGRect {
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
            .map { sourcePoint(fromEffectivePoint: $0, framing: framing, imageSize: imageSize) }
        let minX = corners.map(\.x).min() ?? 0
        let maxX = corners.map(\.x).max() ?? 0
        let minY = corners.map(\.y).min() ?? 0
        let maxY = corners.map(\.y).max() ?? 0
        return clampedCropRect(CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
    }

    static func effectiveRect(
        fromSourceRect rect: CGRect,
        framing: ReferenceCropSelection,
        imageSize: CGSize,
        orientationAngle: CGFloat = 0
    ) -> CGRect? {
        guard rect.width > 0, rect.height > 0,
              imageSize.width > 0, imageSize.height > 0 else { return nil }
        let crop = clampedCropRect(framing.cropRect)
        guard crop.width > 0, crop.height > 0 else { return nil }
        let sourceCorners = orientationAngle == 0
            ? [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
               CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
            : rotatedCorners(for: rect, angle: orientationAngle * .pi / 180, imageSize: imageSize)
        let corners = sourceCorners.map { point -> CGPoint in
                let rotated = rotatedCanvasPoint(fromSourcePoint: point, imageSize: imageSize, angle: framing.angle)
                return CGPoint(x: (rotated.x - crop.minX) / crop.width, y: (rotated.y - crop.minY) / crop.height)
            }
        let minX = corners.map(\.x).min() ?? 0
        let maxX = corners.map(\.x).max() ?? 0
        let minY = corners.map(\.y).min() ?? 0
        let maxY = corners.map(\.y).max() ?? 0
        let clippedWidth = min(maxX, 1) - max(minX, 0)
        let clippedHeight = min(maxY, 1) - max(minY, 0)
        // CGRect standardizes negative dimensions; reject disjoint bounds first.
        guard clippedWidth > 0, clippedHeight > 0 else { return nil }
        let clipped = CGRect(x: max(minX, 0), y: max(minY, 0),
                             width: clippedWidth, height: clippedHeight)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return nil }
        return clampedCropRect(clipped)
    }

    static func signature(for cropRect: CGRect) -> String {
        [cropRect.minX, cropRect.minY, cropRect.width, cropRect.height]
            .map { String(format: "%.6f", Double($0)) }
            .joined(separator: ":")
    }

    static func rotatedCorners(for rect: CGRect, angle: CGFloat, imageSize: CGSize) -> [CGPoint] {
        let center = CGPoint(x: rect.midX * imageSize.width, y: rect.midY * imageSize.height)
        let source = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                      CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
        return source.map { point in
            let dx = point.x * imageSize.width - center.x
            let dy = point.y * imageSize.height - center.y
            return CGPoint(x: (center.x + dx * cos(angle) - dy * sin(angle)) / imageSize.width,
                           y: (center.y + dx * sin(angle) + dy * cos(angle)) / imageSize.height)
        }
    }

    static func fittingRotatedFrame(_ rect: CGRect, angle: CGFloat, imageSize: CGSize) -> CGRect {
        var frame = clampedCropRect(rect)
        let radians = angle * .pi / 180
        for _ in 0..<24 {
            let corners = rotatedCorners(for: frame, angle: radians, imageSize: imageSize)
            let minX = corners.map(\.x).min() ?? 0
            let maxX = corners.map(\.x).max() ?? 1
            let minY = corners.map(\.y).min() ?? 0
            let maxY = corners.map(\.y).max() ?? 1
            if maxX - minX <= 1, maxY - minY <= 1 {
                let minimumDX = max(-minX, -frame.minX)
                let maximumDX = min(1 - maxX, 1 - frame.maxX)
                let minimumDY = max(-minY, -frame.minY)
                let maximumDY = min(1 - maxY, 1 - frame.maxY)
                if minimumDX > maximumDX || minimumDY > maximumDY {
                    let oldSize = frame.size
                    frame.size.width *= 0.96
                    frame.size.height *= 0.96
                    frame.origin.x += (oldSize.width - frame.width) / 2
                    frame.origin.y += (oldSize.height - frame.height) / 2
                    continue
                }
                let dx = min(max(0, minimumDX), maximumDX)
                let dy = min(max(0, minimumDY), maximumDY)
                frame.origin.x += dx
                frame.origin.y += dy
                return frame
            }
            let oldSize = frame.size
            frame.size.width *= 0.96
            frame.size.height *= 0.96
            frame.origin.x += (oldSize.width - frame.width) / 2
            frame.origin.y += (oldSize.height - frame.height) / 2
        }
        return clampedCropRect(frame)
    }
}

struct ReferenceCropSelection: Codable, Equatable {
    var cropRect: CGRect
    var angle: CGFloat

    init(cropRect: CGRect = PhotoFramingGeometry.fullCropRect, angle: CGFloat = 0) {
        self.cropRect = PhotoFramingGeometry.clampedCropRect(cropRect)
        self.angle = min(max(angle, -180), 180)
    }
}

struct ReferenceFramingArchive: Codable, Equatable {
    var cropsByReference: [String: [String: CGRect]] = [:]
    var anglesByReference: [String: [String: CGFloat]] = [:]

    private enum CodingKeys: String, CodingKey { case cropsByReference, anglesByReference }

    init(cropsByReference: [String: [String: CGRect]] = [:], anglesByReference: [String: [String: CGFloat]] = [:]) {
        self.cropsByReference = cropsByReference
        self.anglesByReference = anglesByReference
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        cropsByReference = try values.decodeIfPresent([String: [String: CGRect]].self, forKey: .cropsByReference) ?? [:]
        anglesByReference = try values.decodeIfPresent([String: [String: CGFloat]].self, forKey: .anglesByReference) ?? [:]
    }
}

struct ManualReferenceFrameArchive: Codable, Equatable {
    var framesByAccount: [String: [String: CGRect]] = [:]
    var anglesByAccount: [String: [String: CGFloat]] = [:]
    var anchorsByAccount: [String: [String: CGPoint]] = [:]

    private enum CodingKeys: String, CodingKey { case framesByAccount, anglesByAccount, anchorsByAccount }

    init(
        framesByAccount: [String: [String: CGRect]] = [:],
        anglesByAccount: [String: [String: CGFloat]] = [:],
        anchorsByAccount: [String: [String: CGPoint]] = [:]
    ) {
        self.framesByAccount = framesByAccount
        self.anglesByAccount = anglesByAccount
        self.anchorsByAccount = anchorsByAccount
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        framesByAccount = try values.decode([String: [String: CGRect]].self, forKey: .framesByAccount)
        anglesByAccount = try values.decodeIfPresent([String: [String: CGFloat]].self, forKey: .anglesByAccount) ?? [:]
        anchorsByAccount = try values.decodeIfPresent([String: [String: CGPoint]].self, forKey: .anchorsByAccount) ?? [:]
    }
}

/// Explicit person choices are independent of hand-drawn framing geometry.
final class ReferencePersonSelectionStore {
    struct Selection: Codable, Equatable {
        let rect: CGRect
        let anchor: CGPoint
        let revision: Int?
    }
    private let defaults: UserDefaults
    private let storageKey: String
    private var records: [String: [String: Selection]]
    init(defaults: UserDefaults = .standard, storageKey: String = "firstgram.referencePersonSelections.v1") {
        self.defaults = defaults; self.storageKey = storageKey
        records = defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode([String: [String: Selection]].self, from: $0) } ?? [:]
    }
    private func scope(_ userID: UUID?) -> String { userID?.uuidString.lowercased() ?? "guest" }
    func selection(referenceID: String, userID: UUID?, revision: Int?) -> Selection? {
        guard let value = records[scope(userID)]?[referenceID] else { return nil }
        guard value.revision == revision else { clear(referenceID: referenceID, userID: userID); return nil }
        return value
    }
    func set(rect: CGRect, anchor: CGPoint, referenceID: String, userID: UUID?, revision: Int?) {
        guard [rect.minX, rect.minY, rect.width, rect.height, anchor.x, anchor.y].allSatisfy({ $0.isFinite }),
              rect.width > 0, rect.height > 0 else { return }
        records[scope(userID), default: [:]][referenceID] = Selection(rect: PhotoFramingGeometry.clampedCropRect(rect), anchor: anchor, revision: revision)
        persist()
    }
    func clear(referenceID: String, userID: UUID?) { records[scope(userID)]?[referenceID] = nil; persist() }
    func clear(referenceID: String) {
        for key in Array(records.keys) { records[key]?[referenceID] = nil }
        persist()
    }
    func clear(where matches: (String) -> Bool) {
        for account in Array(records.keys) {
            for referenceID in Array(records[account]?.keys ?? Dictionary<String, Selection>().keys) where matches(referenceID) {
                records[account]?[referenceID] = nil
            }
        }
        persist()
    }
    func clear(for userID: UUID) { records[userID.uuidString.lowercased()] = nil; persist() }
    func clear() { records.removeAll(); defaults.removeObject(forKey: storageKey) }
    private func persist() { if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: storageKey) } }
}

/// Stores user-edited reference-person boxes locally. The account identifier is
/// part of the key so a shared device never reuses another account's choice.
final class ManualReferenceFrameStore {
    private let defaults: UserDefaults
    private let storageKey: String
    private var archive: ManualReferenceFrameArchive

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "firstgram.manualReferenceFrames.v1"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(ManualReferenceFrameArchive.self, from: data) {
            archive = decoded
        } else {
            archive = ManualReferenceFrameArchive()
        }
    }

    func frame(referenceID: String, userID: UUID?) -> CGRect? {
        guard let userID else { return nil }
        return archive.framesByAccount[key(for: userID)]?[referenceID]
            .map(PhotoFramingGeometry.clampedCropRect)
    }

    func angle(referenceID: String, userID: UUID?) -> CGFloat {
        guard let userID else { return 0 }
        return archive.anglesByAccount[key(for: userID)]?[referenceID] ?? 0
    }

    func anchor(referenceID: String, userID: UUID?) -> CGPoint? {
        guard let userID else { return nil }
        return archive.anchorsByAccount[key(for: userID)]?[referenceID]
    }

    func setFrame(
        _ frame: CGRect,
        referenceID: String,
        userID: UUID?,
        angle: CGFloat? = nil,
        anchor: CGPoint? = nil
    ) {
        guard let userID else { return }
        var frames = archive.framesByAccount[key(for: userID)] ?? [:]
        frames[referenceID] = PhotoFramingGeometry.clampedCropRect(frame)
        archive.framesByAccount[key(for: userID)] = frames
        if let angle {
            var angles = archive.anglesByAccount[key(for: userID)] ?? [:]
            angles[referenceID] = min(max(angle, -180), 180)
            archive.anglesByAccount[key(for: userID)] = angles
        }
        if let anchor {
            var anchors = archive.anchorsByAccount[key(for: userID)] ?? [:]
            anchors[referenceID] = anchor
            archive.anchorsByAccount[key(for: userID)] = anchors
        }
        persist()
    }

    func clearFrame(referenceID: String, userID: UUID?) {
        guard let userID else { return }
        let accountKey = key(for: userID)
        archive.framesByAccount[accountKey]?.removeValue(forKey: referenceID)
        archive.anglesByAccount[accountKey]?.removeValue(forKey: referenceID)
        archive.anchorsByAccount[accountKey]?.removeValue(forKey: referenceID)
        if archive.framesByAccount[accountKey]?.isEmpty == true {
            archive.framesByAccount.removeValue(forKey: accountKey)
        }
        if archive.anglesByAccount[accountKey]?.isEmpty == true { archive.anglesByAccount.removeValue(forKey: accountKey) }
        if archive.anchorsByAccount[accountKey]?.isEmpty == true { archive.anchorsByAccount.removeValue(forKey: accountKey) }
        persist()
    }

    func clear(referenceID: String) {
        for accountKey in Array(archive.framesByAccount.keys) {
            archive.framesByAccount[accountKey]?.removeValue(forKey: referenceID)
            archive.anglesByAccount[accountKey]?.removeValue(forKey: referenceID)
            archive.anchorsByAccount[accountKey]?.removeValue(forKey: referenceID)
            if archive.framesByAccount[accountKey]?.isEmpty == true {
                archive.framesByAccount.removeValue(forKey: accountKey)
            }
            if archive.anglesByAccount[accountKey]?.isEmpty == true { archive.anglesByAccount.removeValue(forKey: accountKey) }
            if archive.anchorsByAccount[accountKey]?.isEmpty == true { archive.anchorsByAccount.removeValue(forKey: accountKey) }
        }
        persist()
    }

    func clear(for userID: UUID) {
        let accountKey = key(for: userID)
        archive.framesByAccount.removeValue(forKey: accountKey)
        archive.anglesByAccount.removeValue(forKey: accountKey)
        archive.anchorsByAccount.removeValue(forKey: accountKey)
        persist()
    }

    func clear() {
        archive = ManualReferenceFrameArchive()
        defaults.removeObject(forKey: storageKey)
    }

    private func key(for userID: UUID) -> String {
        userID.uuidString.lowercased()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(archive) else { return }
        defaults.set(data, forKey: storageKey)
    }
}

final class ReferenceFramingStore {
    private let defaults: UserDefaults
    private let storageKey: String
    private var archive: ReferenceFramingArchive

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "firstgram.referenceFraming.v1"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(ReferenceFramingArchive.self, from: data) {
            archive = decoded
        } else {
            archive = ReferenceFramingArchive()
        }
    }

    func storedCrop(
        referenceKey: String,
        option: PhotoAspectOption
    ) -> CGRect? {
        archive.cropsByReference[referenceKey]?[option.rawValue]
            .map(PhotoFramingGeometry.clampedCropRect)
    }

    func crop(
        referenceKey: String,
        option: PhotoAspectOption,
        imageSize: CGSize,
        outputAspectRatio: CGFloat
    ) -> CGRect {
        return storedCrop(referenceKey: referenceKey, option: option)
            ?? PhotoFramingGeometry.centeredCropRect(
                imageSize: imageSize,
                outputAspectRatio: outputAspectRatio
            )
    }

    func selection(
        referenceKey: String,
        option: PhotoAspectOption,
        imageSize: CGSize,
        outputAspectRatio: CGFloat
    ) -> ReferenceCropSelection {
        ReferenceCropSelection(
            cropRect: crop(referenceKey: referenceKey, option: option, imageSize: imageSize, outputAspectRatio: outputAspectRatio),
            angle: archive.anglesByReference[referenceKey]?[option.rawValue] ?? 0
        )
    }

    func setCrop(
        _ cropRect: CGRect,
        referenceKey: String,
        option: PhotoAspectOption
    ) {
        var crops = archive.cropsByReference[referenceKey] ?? [:]
        crops[option.rawValue] = PhotoFramingGeometry.clampedCropRect(cropRect)
        archive.cropsByReference[referenceKey] = crops
        persist()
    }

    func setSelection(_ selection: ReferenceCropSelection, referenceKey: String, option: PhotoAspectOption) {
        var crops = archive.cropsByReference[referenceKey] ?? [:]
        crops[option.rawValue] = PhotoFramingGeometry.clampedCropRect(selection.cropRect)
        archive.cropsByReference[referenceKey] = crops
        var angles = archive.anglesByReference[referenceKey] ?? [:]
        angles[option.rawValue] = min(max(selection.angle, -180), 180)
        archive.anglesByReference[referenceKey] = angles
        persist()
    }

    func clear() {
        archive = ReferenceFramingArchive()
        defaults.removeObject(forKey: storageKey)
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(archive) else { return }
        defaults.set(data, forKey: storageKey)
    }
}

enum ReferenceImageCropper {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    static func crop(_ image: UIImage, normalizedRect: CGRect) -> UIImage? {
        let crop = PhotoFramingGeometry.clampedCropRect(normalizedRect)
        if crop.equalTo(PhotoFramingGeometry.fullCropRect) { return image }
        guard let source = CIImage(
            image: image,
            options: [.applyOrientationProperty: true]
        ) else { return nil }
        let extent = source.extent
        let pixelRect = CGRect(
            x: extent.minX + crop.minX * extent.width,
            y: extent.minY + (1 - crop.maxY) * extent.height,
            width: crop.width * extent.width,
            height: crop.height * extent.height
        ).integral.intersection(extent)
        guard !pixelRect.isEmpty,
              let output = context.createCGImage(source.cropped(to: pixelRect), from: pixelRect)
        else { return nil }
        return UIImage(cgImage: output)
    }

    /// Bound the expanded rotation canvas before allocating its raster.
    static func rotationPreview(_ image: UIImage, angle: CGFloat) -> UIImage? {
        guard let original = CIImage(image: image, options: [.applyOrientationProperty: true]) else { return nil }
        let radians = -angle * .pi / 180
        let cosine = cos(radians), sine = sin(radians)
        let expandedWidth = abs(original.extent.width * cosine) + abs(original.extent.height * sine)
        let expandedHeight = abs(original.extent.width * sine) + abs(original.extent.height * cosine)
        let scale = min(1, 2046 / max(expandedWidth, expandedHeight, 1))
        let source = original.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = source.extent
        let center = CGPoint(x: extent.midX, y: extent.midY)
        let transform = CGAffineTransform(a: cosine, b: sine, c: -sine, d: cosine,
            tx: center.x - cosine * center.x + sine * center.y,
            ty: center.y - sine * center.x - cosine * center.y)
        let expanded = extent.applying(transform).integral
        let preview = source.clampedToExtent().transformed(by: transform).cropped(to: expanded)
        let finalScale = min(1, 2048 / max(expanded.width, expanded.height, 1))
        let size = CGSize(width: max(1, floor(expanded.width * finalScale)), height: max(1, floor(expanded.height * finalScale)))
        let normalized = preview.transformed(by: CGAffineTransform(translationX: -expanded.minX, y: -expanded.minY))
        let bounded = normalized.transformed(by: CGAffineTransform(scaleX: size.width / expanded.width, y: size.height / expanded.height))
        guard let cg = context.createCGImage(bounded, from: CGRect(origin: .zero, size: size)) else { return nil }
        return UIImage(cgImage: cg)
    }

    static func rotated(_ image: UIImage, angle: CGFloat) -> UIImage? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        if abs(angle.truncatingRemainder(dividingBy: 360)) < 0.0001 { return image }
        guard let source = CIImage(image: image, options: [.applyOrientationProperty: true]) else { return nil }
        let extent = source.extent
        let center = CGPoint(x: extent.midX, y: extent.midY)
        let radians = -angle * .pi / 180
        let cosine = cos(radians)
        let sine = sin(radians)
        let transform = CGAffineTransform(
            a: cosine,
            b: sine,
            c: -sine,
            d: cosine,
            tx: center.x - cosine * center.x + sine * center.y,
            ty: center.y - sine * center.x - cosine * center.y
        )
        let expandedExtent = extent.applying(transform).integral
        let rotated = source.clampedToExtent().transformed(by: transform).cropped(to: expandedExtent)
        guard let output = context.createCGImage(rotated, from: expandedExtent) else { return nil }
        return UIImage(cgImage: output, scale: image.scale, orientation: .up)
    }

    static func crop(_ image: UIImage, selection: ReferenceCropSelection) -> UIImage? {
        guard let rotated = rotated(image, angle: selection.angle) else { return nil }
        return crop(rotated, normalizedRect: selection.cropRect)
    }
}

enum AvatarImageProcessor {
    static let pixelSize = CGSize(width: 512, height: 512)
    static let maximumBytes = 1_000_000

    static func jpeg(from image: UIImage, normalizedCropRect: CGRect) -> Data? {
        guard let cropped = ReferenceImageCropper.crop(
            image,
            normalizedRect: normalizedCropRect
        ) else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: pixelSize, format: format).image { _ in
            cropped.draw(in: CGRect(origin: .zero, size: pixelSize))
        }

        for quality in stride(from: CGFloat(0.9), through: 0.4, by: -0.1) {
            if let data = rendered.jpegData(compressionQuality: quality),
               data.count <= maximumBytes {
                return data
            }
        }
        return nil
    }
}
