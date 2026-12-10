import CoreGraphics

/// Maps detections from a gravity-leveled analysis image back into the actual
/// camera image. Work in pixels until the last step: normalized coordinates
/// cannot be rotated directly on a non-square image.
struct HumanRollProjection {
    let sourceSize: CGSize
    let transform: CGAffineTransform
    let leveledExtent: CGRect

    init?(sourceSize: CGSize, screenAngle: CGFloat) {
        guard sourceSize.width > 0, sourceSize.height > 0,
              screenAngle.isFinite, abs(screenAngle) <= .pi / 2 else { return nil }
        self.sourceSize = sourceSize
        self.transform = CGAffineTransform(rotationAngle: screenAngle)
        self.leveledExtent = CGRect(origin: .zero, size: sourceSize).applying(transform).integral
    }

    /// Input is Vision's bottom-left rectangle in the leveled image.
    /// Output is TL, TR, BR, BL in normalized top-left original-image coordinates.
    func originalCorners(for rectangle: CGRect) -> [CGPoint] {
        let inverse = transform.inverted()
        return [CGPoint(x: rectangle.minX, y: rectangle.maxY),
                CGPoint(x: rectangle.maxX, y: rectangle.maxY),
                CGPoint(x: rectangle.maxX, y: rectangle.minY),
                CGPoint(x: rectangle.minX, y: rectangle.minY)].map { point in
            let original = CGPoint(
                x: leveledExtent.minX + point.x * leveledExtent.width,
                y: leveledExtent.minY + point.y * leveledExtent.height
            ).applying(inverse)
            return CGPoint(x: original.x / sourceSize.width, y: 1 - original.y / sourceSize.height)
        }
    }

    static func bounds(of corners: [CGPoint]) -> CGRect? {
        guard corners.count == 4, corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              let minX = corners.map(\.x).min(), let maxX = corners.map(\.x).max(),
              let minY = corners.map(\.y).min(), let maxY = corners.map(\.y).max(),
              maxX > minX, maxY > minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    static func matchScore(corners: [CGPoint], target: CGRect) -> CGFloat {
        guard let bounds = bounds(of: corners) else { return 0 }
        let intersection = bounds.intersection(target)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return 0 }
        let overlap = intersection.width * intersection.height
        let union = bounds.width * bounds.height + target.width * target.height - overlap
        return union > 0 ? overlap / union : 0
    }
}
