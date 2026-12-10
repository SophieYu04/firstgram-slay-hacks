import UIKit
import Vision
import CoreMedia
import CoreImage

struct HumanBoxCandidate: Equatable {
    let boundingBox: CGRect
    let confidence: Float
}

struct HumanFaceCandidate: Equatable {
    let boundingBox: CGRect
    let confidence: Float
}

enum ReferenceFaceDetectionPolicy {
    static let minimumConfidence: Float = 0.35
}

enum HumanBoxSelectionPolicy {
    static let minimumConfidence: Float = 0.35
    static let minimumLockedIntersectionOverUnion: CGFloat = 0.12
    static let maximumLockedCenterDistance: CGFloat = 0.12
    static let minimumLockedAreaRatio: CGFloat = 0.45
    static let maximumLockedAreaRatio: CGFloat = 2.5

    static func reliableCandidates(from candidates: [HumanBoxCandidate]) -> [HumanBoxCandidate] {
        candidates.filter {
            $0.confidence >= minimumConfidence &&
            $0.boundingBox.width > 0 &&
            $0.boundingBox.height > 0
        }
    }

    static func select(
        from candidates: [HumanBoxCandidate],
        previousBox: CGRect?
    ) -> HumanBoxCandidate? {
        let reliable = reliableCandidates(from: candidates)
        guard let previousBox else {
            return reliable.max { selectionWeight($0) < selectionWeight($1) }
        }

        let nearby = reliable.filter {
            intersectionOverUnion($0.boundingBox, previousBox) >= 0.01 ||
            centerDistance($0.boundingBox, previousBox) <= 0.22
        }
        if let tracked = nearby.max(by: {
            trackingWeight($0, previousBox: previousBox) <
            trackingWeight($1, previousBox: previousBox)
        }) {
            return tracked
        }
        // Keep the previous subject through a short detection gap instead of
        // immediately jumping to a different, larger person.
        return nil
    }

    /// Selects a candidate for a target that is already locked. A candidate
    /// must remain close in both position and scale; a nearby larger person is
    /// not allowed to silently take over.
    static func selectLocked(
        from candidates: [HumanBoxCandidate],
        previousBox: CGRect?
    ) -> HumanBoxCandidate? {
        let reliable = reliableCandidates(from: candidates)
        guard let previousBox else { return nil }
        let matches = reliable.filter { candidate in
            let ratio = area(of: candidate.boundingBox) / max(area(of: previousBox), 0.0001)
            let closeEnough = centerDistance(candidate.boundingBox, previousBox) <= maximumLockedCenterDistance
            let stableSize = ratio >= minimumLockedAreaRatio && ratio <= maximumLockedAreaRatio
            return stableSize &&
                (intersectionOverUnion(candidate.boundingBox, previousBox) >= minimumLockedIntersectionOverUnion ||
                    closeEnough)
        }
        guard let best = matches.max(by: {
            trackingWeight($0, previousBox: previousBox) <
            trackingWeight($1, previousBox: previousBox)
        }) else { return nil }

        let alternatives = matches.filter { $0 != best }
        if let second = alternatives.max(by: {
            trackingWeight($0, previousBox: previousBox) <
            trackingWeight($1, previousBox: previousBox)
        }) {
            let bestWeight = trackingWeight(best, previousBox: previousBox)
            let secondWeight = trackingWeight(second, previousBox: previousBox)
            if bestWeight - secondWeight < 0.08 { return nil }
        }
        return best
    }

    /// A live tap is accepted only when exactly one reliable person contains
    /// the point. This keeps an overlap or a tap on background from selecting
    /// an arbitrary person.
    static func select(
        at point: CGPoint,
        from candidates: [HumanBoxCandidate]
    ) -> HumanBoxCandidate? {
        let hits = reliableCandidates(from: candidates).filter {
            $0.boundingBox.contains(point)
        }
        guard hits.count == 1 else { return nil }
        return hits[0]
    }

    static func selectionWeight(_ candidate: HumanBoxCandidate) -> CGFloat {
        candidate.boundingBox.width * candidate.boundingBox.height *
        CGFloat(0.5 + candidate.confidence)
    }

    private static func trackingWeight(
        _ candidate: HumanBoxCandidate,
        previousBox: CGRect
    ) -> CGFloat {
        intersectionOverUnion(candidate.boundingBox, previousBox) * 3 -
        centerDistance(candidate.boundingBox, previousBox) +
        CGFloat(candidate.confidence) * 0.15
    }

    private static func area(of box: CGRect) -> CGFloat {
        max(0, box.width) * max(0, box.height)
    }

    private static func centerDistance(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        hypot(lhs.midX - rhs.midX, lhs.midY - rhs.midY)
    }

    private static func intersectionOverUnion(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull, !intersection.isEmpty else { return 0 }
        let intersectionArea = intersection.width * intersection.height
        let unionArea = lhs.width * lhs.height + rhs.width * rhs.height - intersectionArea
        return unionArea > 0 ? intersectionArea / unionArea : 0
    }
}

enum ReferenceTargetSelectionPolicy {
    static func primaryIndex(in frames: [HumanFrame]) -> Int? {
        frames.indices.max { left, right in
            let lhs = frames[left], rhs = frames[right]
            let a = lhs.boundingBox.width * lhs.boundingBox.height
            let b = rhs.boundingBox.width * rhs.boundingBox.height
            if a != b { return a < b }
            if lhs.confidence != rhs.confidence { return lhs.confidence < rhs.confidence }
            return left > right
        }
    }

    static let hitTolerance: CGFloat = 0.035

    static func index(
        for point: CGPoint,
        in frames: [HumanFrame],
        tolerance: CGFloat = hitTolerance
    ) -> Int? {
        let exact = frames.indices.filter { frames[$0].boundingBox.contains(point) }
        let candidates = exact.isEmpty
            ? frames.indices.filter { frames[$0].boundingBox.insetBy(dx: -tolerance, dy: -tolerance).contains(point) }
            : exact
        return candidates.min {
            let lhs = distance(from: point, to: frames[$0].boundingBox)
            let rhs = distance(from: point, to: frames[$1].boundingBox)
            if abs(lhs - rhs) > 0.0001 { return lhs < rhs }
            return frames[$0].confidence > frames[$1].confidence
        }
    }

    static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        hypot(point.x - rect.midX, point.y - rect.midY)
    }
}

struct HumanBoxTemporalFilter {
    static let smoothingFactor: CGFloat = 0.35
    private(set) var previousBox: CGRect?
    private(set) var mode: HumanFramingMode?

    mutating func consume(_ box: CGRect, mode newMode: HumanFramingMode) -> CGRect {
        defer { mode = newMode }
        guard mode == newMode, let previousBox, shouldSmooth(box, with: previousBox) else {
            self.previousBox = box
            return box
        }
        let smoothed = CGRect(
            x: interpolate(previousBox.minX, box.minX),
            y: interpolate(previousBox.minY, box.minY),
            width: interpolate(previousBox.width, box.width),
            height: interpolate(previousBox.height, box.height)
        )
        self.previousBox = smoothed
        return smoothed
    }

    mutating func reset() {
        previousBox = nil
        mode = nil
    }

    private func shouldSmooth(_ box: CGRect, with previousBox: CGRect) -> Bool {
        let centerDistance = hypot(box.midX - previousBox.midX, box.midY - previousBox.midY)
        let previousArea = previousBox.width * previousBox.height
        let area = box.width * box.height
        guard previousArea > 0 else { return false }
        let areaRatio = area / previousArea
        return centerDistance <= 0.25 && areaRatio >= 0.4 && areaRatio <= 2.5
    }

    private func interpolate(_ previous: CGFloat, _ current: CGFloat) -> CGFloat {
        previous + (current - previous) * Self.smoothingFactor
    }
}

final class HumanDetector {
    static let portraitVideoRotation: CGFloat = 90
    private static let missesBeforeReset = 3
    private static let maximumTrackingOnlyFrames = 6

    private var trackedMode: HumanFramingMode?
    private var previousObservationBox: CGRect?
    private var consecutiveMisses = 0
    private var temporalFilter = HumanBoxTemporalFilter()
    private var trackedObservation: VNDetectedObjectObservation?
    private var isManuallyLocked = false
    private var trackingOnlyFrames = 0
    private let rollContext = CIContext(options: [.cacheIntermediates: false])

    static func makeUpperBodyRequest() -> VNDetectHumanRectanglesRequest {
        let request = VNDetectHumanRectanglesRequest()
        request.upperBodyOnly = true
        return request
    }

    static func makeReferenceFaceRequest() -> VNDetectFaceRectanglesRequest {
        VNDetectFaceRectanglesRequest()
    }

    static func visionOrientation(bufferIsPortraitRotated: Bool) -> CGImagePropertyOrientation {
        bufferIsPortraitRotated ? .up : .right
    }

    static func orientedImageSize(pixelBufferSize: CGSize, bufferIsPortraitRotated: Bool) -> CGSize {
        bufferIsPortraitRotated ? pixelBufferSize : CGSize(width: pixelBufferSize.height, height: pixelBufferSize.width)
    }

    func detectReferenceBox(in image: UIImage) throws -> ReferenceHuman? {
        guard let frame = try detectReferenceFrames(in: image).first else { return nil }
        return ReferenceHuman(
            frame: frame,
            foregroundMask: nil,
            foregroundMaskEdge: nil
        )
    }

    func detectReferenceFrames(in image: UIImage, horizonAngle: CGFloat? = nil) throws -> [HumanFrame] {
        guard let cgImage = image.cgImage else { return [] }
        if let leveled = leveledCandidates(in: CIImage(cgImage: cgImage).oriented(image.cgOrientation), angle: horizonAngle), !leveled.isEmpty {
            return leveled.sorted { HumanBoxSelectionPolicy.selectionWeight($0.candidate) > HumanBoxSelectionPolicy.selectionWeight($1.candidate) }.map {
                HumanFrame(boundingBox: topLeftRect($0.candidate.boundingBox), imageSize: image.size, framingMode: .upperBody,
                           confidence: $0.candidate.confidence, orientedCorners: $0.corners)
            }
        }
        let upperBody = try detectReferenceCandidates(
            cgImage: cgImage,
            orientation: image.cgOrientation,
            mode: .upperBody
        )
        // Keep the pushed reference behavior for cropped/posed templates.
        // Vision can return no upper-body observation for these images while
        // still finding the same visible person with the human rectangle
        // request. This fallback is reference-only; live detection remains
        // locked to upper-body mode.
        let selected = upperBody.isEmpty
            ? try detectReferenceCandidates(
                cgImage: cgImage,
                orientation: image.cgOrientation,
                mode: .fullBody
            )
            : upperBody
        let frames = selected
            .sorted { HumanBoxSelectionPolicy.selectionWeight($0) > HumanBoxSelectionPolicy.selectionWeight($1) }
            .map {
                HumanFrame(
                    boundingBox: topLeftRect($0.boundingBox),
                    imageSize: image.size,
                    framingMode: .upperBody,
                    confidence: $0.confidence
                )
            }
        return frames
    }

    func orientReferenceFrame(_ frame: HumanFrame, in image: UIImage, horizonAngle: CGFloat?) -> HumanFrame {
        guard let cgImage = image.cgImage else { return frame }
        let candidates = leveledCandidates(in: CIImage(cgImage: cgImage).oriented(image.cgOrientation), angle: horizonAngle) ?? []
        return frame.withOrientedCorners(matchingCorners(in: candidates, target: frame.boundingBox))
    }

    func detectReferenceFrame(
        near point: CGPoint,
        in image: UIImage
    ) throws -> HumanFrame? {
        guard let cgImage = image.cgImage else { return nil }
        let roiSize = CGSize(width: 0.5, height: 0.7)
        let topLeftROI = CGRect(
            x: min(max(point.x - roiSize.width / 2, 0), 1 - roiSize.width),
            y: min(max(point.y - roiSize.height / 2, 0), 1 - roiSize.height),
            width: roiSize.width,
            height: roiSize.height
        )
        let visionROI = CGRect(
            x: topLeftROI.minX,
            y: 1 - topLeftROI.maxY,
            width: topLeftROI.width,
            height: topLeftROI.height
        )
        let upperBody = try detectReferenceCandidates(
            cgImage: cgImage,
            orientation: image.cgOrientation,
            mode: .upperBody,
            regionOfInterest: visionROI
        )
        let candidates = upperBody.isEmpty
            ? try detectReferenceCandidates(
                cgImage: cgImage,
                orientation: image.cgOrientation,
                mode: .fullBody,
                regionOfInterest: visionROI
            )
            : upperBody
        guard let selected = candidates.min(by: {
            ReferenceTargetSelectionPolicy.distance(
                from: point,
                to: topLeftRect($0.boundingBox)
            ) < ReferenceTargetSelectionPolicy.distance(
                from: point,
                to: topLeftRect($1.boundingBox)
            )
        }) else { return nil }
        return HumanFrame(
            boundingBox: topLeftRect(selected.boundingBox),
            imageSize: image.size,
            framingMode: .upperBody,
            confidence: selected.confidence
        )
    }

    func detectReferenceFaceBoxes(in image: UIImage) throws -> [HumanFaceFrame] {
        guard let cgImage = image.cgImage else { return [] }
        let request = Self.makeReferenceFaceRequest()
        try VNImageRequestHandler(cgImage: cgImage, orientation: image.cgOrientation).perform([request])
        return faceCandidates(from: request)
            .filter { $0.confidence >= ReferenceFaceDetectionPolicy.minimumConfidence }
            .map {
                HumanFaceFrame(
                    boundingBox: topLeftRect($0.boundingBox),
                    imageSize: image.size,
                    confidence: $0.confidence
                )
            }
    }

    func generateForegroundMasks(in image: UIImage) throws -> (fill: UIImage?, edge: UIImage?) {
        guard let cgImage = image.cgImage else { return (nil, nil) }
        return try generateForegroundMasks(cgImage: cgImage, orientation: image.cgOrientation, matching: nil)
    }

    func generateForegroundMasks(
        in image: UIImage,
        matching boundingBox: CGRect
    ) throws -> (fill: UIImage?, edge: UIImage?) {
        guard let cgImage = image.cgImage else { return (nil, nil) }
        return try generateForegroundMasks(
            cgImage: cgImage,
            orientation: image.cgOrientation,
            matching: boundingBox
        )
    }

    func detect(
        in sampleBuffer: CMSampleBuffer,
        bufferIsPortraitRotated: Bool,
        mode: HumanFramingMode,
        targetPoint: CGPoint? = nil,
        mirrored: Bool = false
    ) throws -> HumanFrame? {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return nil }
        prepareTracking(for: mode)
        let orientation = Self.visionOrientation(bufferIsPortraitRotated: bufferIsPortraitRotated)
        let trackingBox = try? track(
            pixelBuffer: pixelBuffer,
            orientation: orientation
        )
        let handler = VNImageRequestHandler(
            cvPixelBuffer: pixelBuffer,
            orientation: orientation
        )
        let candidates = try detectHumanCandidates(using: handler, mode: mode)

        guard let selectedCandidate = selectLiveCandidate(
            from: candidates, trackingBox: trackingBox, targetPoint: targetPoint
        ) else { return nil }
        let smoothedBox = temporalFilter.consume(selectedCandidate.boundingBox, mode: mode)
        let pixelSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        var displayedBox = topLeftRect(smoothedBox)
        if mirrored { displayedBox.origin.x = 1 - displayedBox.maxX }
        let frame = HumanFrame(
            boundingBox: displayedBox,
            imageSize: Self.orientedImageSize(
                pixelBufferSize: pixelSize,
                bufferIsPortraitRotated: bufferIsPortraitRotated
            ),
            framingMode: mode,
            confidence: selectedCandidate.confidence
        )
        return frame
    }

    private typealias LeveledCandidate = (candidate: HumanBoxCandidate, corners: [CGPoint])

    private func matchingCorners(in candidates: [LeveledCandidate], target: CGRect) -> [CGPoint]? {
        guard let best = candidates.max(by: {
            HumanRollProjection.matchScore(corners: $0.corners, target: target)
                < HumanRollProjection.matchScore(corners: $1.corners, target: target)
        }), HumanRollProjection.matchScore(corners: best.corners, target: target) >= 0.35 else { return nil }
        return best.corners
    }

    private func leveledCandidates(in image: CIImage, angle: CGFloat?, mode: HumanFramingMode = .upperBody) -> [LeveledCandidate]? {
        guard let angle, angle.isFinite else { return nil }
        let translated = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let scale = min(1, 1024 / max(translated.extent.width, translated.extent.height))
        let source = translated.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let projection = HumanRollProjection(sourceSize: source.extent.size, screenAngle: angle),
              let leveled = rollContext.createCGImage(source.transformed(by: projection.transform), from: projection.leveledExtent)
        else { return nil }
        let request = VNDetectHumanRectanglesRequest()
        request.upperBodyOnly = mode.detectsUpperBodyOnly
        guard (try? VNImageRequestHandler(cgImage: leveled, orientation: .up).perform([request])) != nil else { return nil }
        return HumanBoxSelectionPolicy.reliableCandidates(from: humanCandidates(from: request)).compactMap { candidate in
            let corners = projection.originalCorners(for: candidate.boundingBox)
            guard let bounds = HumanRollProjection.bounds(of: corners) else { return nil }
            let clipped = bounds.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return nil }
            return (HumanBoxCandidate(boundingBox: topLeftRect(clipped), confidence: candidate.confidence), corners)
        }
    }

    func detectAll(
        in sampleBuffer: CMSampleBuffer,
        bufferIsPortraitRotated: Bool,
        mode: HumanFramingMode,
        mirrored: Bool = false
    ) throws -> [HumanFrame] {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return [] }
        let orientation = Self.visionOrientation(bufferIsPortraitRotated: bufferIsPortraitRotated)
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation)
        let candidates = try detectHumanCandidates(using: handler, mode: mode)
        let imageSize = Self.orientedImageSize(
            pixelBufferSize: CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer)),
            bufferIsPortraitRotated: bufferIsPortraitRotated
        )
        return candidates.map {
            var box = topLeftRect($0.boundingBox)
            if mirrored { box.origin.x = 1 - box.maxX }
            return HumanFrame(
                boundingBox: box,
                imageSize: imageSize,
                framingMode: mode,
                confidence: $0.confidence
            )
        }
    }

    // Shared by camera frames and deterministic tracking regression tests.
    func selectLiveCandidate(
        from candidates: [HumanBoxCandidate],
        trackingBox: HumanBoxCandidate? = nil,
        targetPoint: CGPoint? = nil
    ) -> HumanBoxCandidate? {
        let candidate: HumanBoxCandidate?
        if let targetPoint,
           let tapped = HumanBoxSelectionPolicy.select(at: targetPoint, from: candidates) {
            candidate = tapped
            isManuallyLocked = true
        } else if targetPoint != nil, !isManuallyLocked {
            registerMiss()
            return nil
        } else if isManuallyLocked {
            candidate = HumanBoxSelectionPolicy.selectLocked(
                from: candidates,
                previousBox: previousObservationBox ?? trackingBox?.boundingBox
            )
        } else {
            candidate = HumanBoxSelectionPolicy.select(
                from: candidates,
                previousBox: trackingBox?.boundingBox ?? previousObservationBox
            )
        }

        if let candidate {
            adopt(candidate)
            return candidate
        } else if isManuallyLocked,
                  let trackingBox,
                  candidates.isEmpty {
            // During a short occlusion, keep the Vision-tracked target. If a
            // different person is detected instead, the locked candidate path
            // above returns nil and we deliberately pause.
            trackingOnlyFrames += 1
            guard trackingOnlyFrames <= Self.maximumTrackingOnlyFrames else {
                registerMiss()
                return nil
            }
            adopt(trackingBox, isTrackingOnly: true)
            return trackingBox
        } else {
            registerMiss()
            return nil
        }
    }

    func resetTracking() {
        trackedMode = nil
        previousObservationBox = nil
        consecutiveMisses = 0
        temporalFilter.reset()
        trackedObservation = nil
        isManuallyLocked = false
        trackingOnlyFrames = 0
    }

    private func adopt(_ candidate: HumanBoxCandidate, isTrackingOnly: Bool = false) {
        consecutiveMisses = 0
        if !isTrackingOnly {
            trackingOnlyFrames = 0
            previousObservationBox = candidate.boundingBox
        }
        trackedObservation = VNDetectedObjectObservation(boundingBox: candidate.boundingBox)
    }

    private func track(
        pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation
    ) throws -> HumanBoxCandidate? {
        guard let trackedObservation else { return nil }
        let request = VNTrackObjectRequest(detectedObjectObservation: trackedObservation)
        request.trackingLevel = .accurate
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation)
        try handler.perform([request])
        guard let observation = request.results?.first as? VNDetectedObjectObservation,
              observation.confidence >= 0.1,
              observation.boundingBox.width > 0,
              observation.boundingBox.height > 0 else {
            self.trackedObservation = nil
            return nil
        }
        self.trackedObservation = observation
        return HumanBoxCandidate(
            boundingBox: observation.boundingBox,
            confidence: max(0.35, observation.confidence)
        )
    }

    private func generateForegroundMasks(
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation,
        matching boundingBox: CGRect?
    ) throws -> (fill: UIImage?, edge: UIImage?) {
        let request: VNImageBasedRequest
        if boundingBox == nil {
            request = VNGenerateForegroundInstanceMaskRequest()
        } else {
            request = VNGeneratePersonInstanceMaskRequest()
        }
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation)
        try handler.perform([request])
        let observation: VNInstanceMaskObservation?
        if let request = request as? VNGenerateForegroundInstanceMaskRequest {
            observation = request.results?.first
        } else if let request = request as? VNGeneratePersonInstanceMaskRequest {
            observation = request.results?.first
        } else {
            observation = nil
        }
        guard let observation else { return (nil, nil) }
        let instances: IndexSet
        if let boundingBox {
            guard let instance = instance(containing: boundingBox, in: observation) else {
                return (nil, nil)
            }
            instances = IndexSet(integer: instance)
        } else {
            instances = observation.allInstances as IndexSet
        }
        let buffer = try observation.generateScaledMaskForImage(
            forInstances: instances,
            from: handler
        )
        let ciImage = CIImage(cvPixelBuffer: buffer)
        let context = CIContext(options: nil)
        let fillImage = ciImage.applyingFilter("CIMaskToAlpha")
        let fill = renderedTemplate(fillImage, context: context)
        let edgeShape = ciImage
            .applyingFilter("CIMorphologyGradient", parameters: [kCIInputRadiusKey: 3])
            .applyingFilter("CIMaskToAlpha")
        let stripes = CIFilter(
            name: "CIStripesGenerator",
            parameters: [
                "inputCenter": CIVector(x: 0, y: 0),
                "inputColor0": CIColor.white,
                "inputColor1": CIColor.clear,
                "inputWidth": 10,
                "inputSharpness": 1
            ]
        )!.outputImage!.cropped(to: edgeShape.extent)
        let dashedEdge = edgeShape.applyingFilter(
            "CIMultiplyCompositing",
            parameters: [kCIInputBackgroundImageKey: stripes]
        )
        return (fill, renderedTemplate(dashedEdge, context: context))
    }

    private func instance(
        containing boundingBox: CGRect,
        in observation: VNInstanceMaskObservation
    ) -> Int? {
        let mask = observation.instanceMask
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(mask) else { return nil }
        let width = CVPixelBufferGetWidth(mask)
        let height = CVPixelBufferGetHeight(mask)
        guard width > 0, height > 0 else { return nil }
        let x = min(max(Int(boundingBox.midX * CGFloat(width)), 0), width - 1)
        let y = min(max(Int(boundingBox.midY * CGFloat(height)), 0), height - 1)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(mask)
        let pixelFormat = CVPixelBufferGetPixelFormatType(mask)
        // Frames and pixel-buffer rows both use a top-left origin. Sample the
        // target's interior rather than only its center, which may be background.
        let halfWidth = max(6, Int(boundingBox.width * CGFloat(width) * 0.4))
        let halfHeight = max(6, Int(boundingBox.height * CGFloat(height) * 0.4))
        var counts: [Int: Int] = [:]
        for offsetY in stride(from: -halfHeight, through: halfHeight, by: max(1, halfHeight / 12)) {
            for offsetX in stride(from: -halfWidth, through: halfWidth, by: max(1, halfWidth / 12)) {
                let sampleX = min(max(x + offsetX, 0), width - 1)
                let sampleY = min(max(y + offsetY, 0), height - 1)
                let value: Int
                if pixelFormat == kCVPixelFormatType_OneComponent32Float {
                    let row = baseAddress.advanced(by: sampleY * bytesPerRow)
                        .assumingMemoryBound(to: Float32.self)
                    value = Int(row[sampleX].rounded())
                } else {
                    let row = baseAddress.advanced(by: sampleY * bytesPerRow)
                        .assumingMemoryBound(to: UInt8.self)
                    value = Int(row[sampleX])
                }
                if value > 0 { counts[value, default: 0] += 1 }
            }
        }
        return counts.max { $0.value < $1.value }?.key
    }

    private func detectHuman(
        using handler: VNImageRequestHandler,
        mode: HumanFramingMode,
        previousBox: CGRect?
    ) throws -> HumanBoxCandidate? {
        HumanBoxSelectionPolicy.select(
            from: try detectHumanCandidates(using: handler, mode: mode),
            previousBox: previousBox
        )
    }

    private func detectHumanCandidates(
        using handler: VNImageRequestHandler,
        mode: HumanFramingMode
    ) throws -> [HumanBoxCandidate] {
        let request = VNDetectHumanRectanglesRequest()
        request.upperBodyOnly = mode.detectsUpperBodyOnly
        try handler.perform([request])
        return humanCandidates(from: request)
    }

    private func detectReferenceHuman(
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation,
        mode: HumanFramingMode
    ) throws -> HumanBoxCandidate? {
        let handler = VNImageRequestHandler(
            cgImage: cgImage,
            orientation: orientation
        )
        return try detectHuman(
            using: handler,
            mode: mode,
            previousBox: nil
        )
    }

    private func detectReferenceCandidates(
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation,
        mode: HumanFramingMode,
        regionOfInterest: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    ) throws -> [HumanBoxCandidate] {
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation)
        let request = VNDetectHumanRectanglesRequest()
        request.upperBodyOnly = mode.detectsUpperBodyOnly
        request.regionOfInterest = regionOfInterest
        try handler.perform([request])
        return HumanBoxSelectionPolicy.reliableCandidates(from: humanCandidates(from: request))
    }

    private func humanCandidates(
        from request: VNDetectHumanRectanglesRequest
    ) -> [HumanBoxCandidate] {
        (request.results ?? []).map {
            HumanBoxCandidate(
                boundingBox: $0.boundingBox,
                confidence: $0.confidence
            )
        }
    }

    private func faceCandidates(
        from request: VNDetectFaceRectanglesRequest
    ) -> [HumanFaceCandidate] {
        (request.results ?? []).map {
            HumanFaceCandidate(
                boundingBox: $0.boundingBox,
                confidence: $0.confidence
            )
        }
    }

    private func prepareTracking(for mode: HumanFramingMode) {
        guard trackedMode != mode else { return }
        resetTracking()
        trackedMode = mode
    }

    private func registerMiss() {
        consecutiveMisses += 1
        guard !isManuallyLocked, consecutiveMisses > Self.missesBeforeReset else { return }
        previousObservationBox = nil
        temporalFilter.reset()
        trackedObservation = nil
        trackingOnlyFrames = 0
    }

    private func topLeftRect(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
    }

    private func renderedTemplate(_ image: CIImage, context: CIContext) -> UIImage? {
        guard let output = context.createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: output).withRenderingMode(.alwaysTemplate)
    }
}

private extension UIImage {
    var cgOrientation: CGImagePropertyOrientation {
        switch imageOrientation {
        case .up: return .up
        case .upMirrored: return .upMirrored
        case .down: return .down
        case .downMirrored: return .downMirrored
        case .left: return .left
        case .leftMirrored: return .leftMirrored
        case .right: return .right
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}

enum ReferenceHorizonDetector {
    static func detect(in image: UIImage) -> CGFloat? {
        guard let cgImage = image.cgImage else { return nil }
        return ReferenceHorizonEstimator.estimate(in: cgImage, orientation: image.cgOrientation)?.angle
    }
}
