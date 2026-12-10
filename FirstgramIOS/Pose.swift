import CoreGraphics
import UIKit

enum HumanFramingMode: Equatable {
    case fullBody
    case upperBody

    var detectsUpperBodyOnly: Bool {
        self == .upperBody
    }
}

struct HumanFrame {
    /// Vision-normalized rectangle converted to a top-left coordinate system.
    let boundingBox: CGRect
    let imageSize: CGSize
    let framingMode: HumanFramingMode
    let confidence: Float
    /// Corners mapped from an independent detection on a leveled image. These
    /// are actual image coordinates, not a rotation applied to an outer box.
    let orientedCorners: [CGPoint]?

    init(boundingBox: CGRect, imageSize: CGSize, framingMode: HumanFramingMode, confidence: Float, orientedCorners: [CGPoint]? = nil) {
        self.boundingBox = boundingBox
        self.imageSize = imageSize
        self.framingMode = framingMode
        self.confidence = confidence
        self.orientedCorners = orientedCorners
    }

    func withOrientedCorners(_ corners: [CGPoint]?) -> HumanFrame {
        HumanFrame(boundingBox: boundingBox, imageSize: imageSize, framingMode: framingMode, confidence: confidence, orientedCorners: corners)
    }
}

struct HumanFaceFrame: Equatable {
    let boundingBox: CGRect
    let imageSize: CGSize
    let confidence: Float
}

enum SelfieCountdownDuration: Int, CaseIterable {
    case off = 0
    case three = 3
    case five = 5
    case ten = 10

    var seconds: Int { rawValue }
}

struct ReferenceHuman {
    let frame: HumanFrame
    let foregroundMask: UIImage?
    let foregroundMaskEdge: UIImage?
}

struct ReferenceAnalysisResult {
    let frames: [HumanFrame]
    let primaryIndex: Int?
}

struct ReferenceTargetLock: Equatable {
    let referenceID: String
    let sourceAnchor: CGPoint
    let sourceBoundingBox: CGRect
}

enum HumanCoordinateMapper {
    /// Box dimensions when the reference's top edge is level with the camera.
    /// A tilted box's outer bounds include tilt, which must not drive zoom.
    static func aspectFillGuideRect(_ frame: HumanFrame, viewport: CGRect) -> CGRect {
        guard let corners = frame.orientedCorners,
              HumanRollProjection.bounds(of: corners) != nil else {
            return aspectFillRect(frame.boundingBox, imageSize: frame.imageSize, viewport: viewport)
        }
        let points = corners.map {
            aspectFillRect(CGRect(origin: $0, size: .zero), imageSize: frame.imageSize, viewport: viewport).origin
        }
        let width = hypot(points[1].x - points[0].x, points[1].y - points[0].y)
        let height = hypot(points[3].x - points[0].x, points[3].y - points[0].y)
        let center = CGPoint(x: points.map(\.x).reduce(0, +) / 4, y: points.map(\.y).reduce(0, +) / 4)
        return CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
    }

    static func aspectFitRect(_ rect: CGRect, imageSize: CGSize, viewport: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let scale = min(viewport.width / imageSize.width, viewport.height / imageSize.height)
        let renderedSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let origin = CGPoint(
            x: viewport.midX - renderedSize.width / 2,
            y: viewport.midY - renderedSize.height / 2
        )
        return CGRect(
            x: origin.x + rect.minX * renderedSize.width,
            y: origin.y + rect.minY * renderedSize.height,
            width: rect.width * renderedSize.width,
            height: rect.height * renderedSize.height
        )
    }

    static func aspectFillRect(_ rect: CGRect, imageSize: CGSize, viewport: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let scale = max(viewport.width / imageSize.width, viewport.height / imageSize.height)
        let renderedSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let origin = CGPoint(
            x: viewport.midX - renderedSize.width / 2,
            y: viewport.midY - renderedSize.height / 2
        )
        return CGRect(
            x: origin.x + rect.minX * renderedSize.width,
            y: origin.y + rect.minY * renderedSize.height,
            width: rect.width * renderedSize.width,
            height: rect.height * renderedSize.height
        )
    }

    static func aspectFillNormalizedRect(_ rect: CGRect, imageSize: CGSize, viewport: CGRect) -> CGRect {
        let mapped = aspectFillRect(rect, imageSize: imageSize, viewport: viewport)
        guard viewport.width > 0, viewport.height > 0 else { return .zero }
        return CGRect(
            x: (mapped.minX - viewport.minX) / viewport.width,
            y: (mapped.minY - viewport.minY) / viewport.height,
            width: mapped.width / viewport.width,
            height: mapped.height / viewport.height
        )
    }

    static func aspectFillNormalizedPoint(
        _ point: CGPoint,
        imageSize: CGSize,
        viewport: CGRect
    ) -> CGPoint? {
        guard imageSize.width > 0,
              imageSize.height > 0,
              viewport.width > 0,
              viewport.height > 0 else { return nil }
        let scale = max(viewport.width / imageSize.width, viewport.height / imageSize.height)
        let renderedSize = CGSize(
            width: imageSize.width * scale,
            height: imageSize.height * scale
        )
        let origin = CGPoint(
            x: viewport.midX - renderedSize.width / 2,
            y: viewport.midY - renderedSize.height / 2
        )
        let normalized = CGPoint(
            x: (point.x - origin.x) / renderedSize.width,
            y: (point.y - origin.y) / renderedSize.height
        )
        guard normalized.x >= 0, normalized.x <= 1,
              normalized.y >= 0, normalized.y <= 1 else { return nil }
        return normalized
    }
}
