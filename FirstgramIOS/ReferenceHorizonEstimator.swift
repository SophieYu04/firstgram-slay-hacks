import Foundation
import CoreImage
import ImageIO
import Vision

/// Screen coordinates: positive angles slope clockwise. Missing evidence is not zero.
enum ReferenceHorizonPolicy {
    static let alignmentTolerance: CGFloat = .pi / 60

    static func normalized(_ angle: CGFloat) -> CGFloat {
        var value = angle.truncatingRemainder(dividingBy: .pi)
        if value > .pi / 2 { value -= .pi }
        if value < -.pi / 2 { value += .pi }
        return value
    }

    static func acceptedAngle(_ angle: CGFloat, confidence: Float) -> CGFloat? {
        guard angle.isFinite, confidence.isFinite, confidence >= 0.6 else { return nil }
        return normalized(angle)
    }

    static func liveAngle(gravityX: Double, gravityY: Double) -> CGFloat? {
        guard gravityX.isFinite, gravityY.isFinite,
              hypot(gravityX, gravityY) >= 0.35 else { return nil }
        // Follow handset roll in UIKit's clockwise-positive coordinates.
        // Negating this angle would make the guide counter-rotate.
        return normalized(CGFloat(atan2(gravityX, -gravityY)))
    }

    static func residual(reference: CGFloat?, live: CGFloat?) -> CGFloat? {
        guard let reference, let live, reference.isFinite, live.isFinite else { return nil }
        return normalized(reference - live)
    }

    static func isAligned(_ residual: CGFloat?) -> Bool {
        guard let residual else { return false }
        return abs(residual) <= alignmentTolerance
    }

    static func guideAlignmentResidual(reference: CGFloat?, phoneRoll: CGFloat?) -> CGFloat? {
        // The phone's own frame has zero roll in screen coordinates. Green is
        // world-anchored, so its screen angle is reference minus phone roll.
        return residual(reference: reference, live: phoneRoll)
    }
}

struct HorizonAlignmentGate {
    private(set) var isAligned = false
    private var stableSince: TimeInterval?

    /// Returns true only on entry, allowing one haptic per stable alignment.
    mutating func consume(_ residual: CGFloat?, at time: TimeInterval) -> Bool {
        guard let residual, residual.isFinite else {
            isAligned = false
            stableSince = nil
            return false
        }
        if isAligned {
            if abs(residual) > 5 * .pi / 180 {
                isAligned = false
                stableSince = nil
            }
            return false
        }
        guard ReferenceHorizonPolicy.isAligned(residual) else {
            stableSince = nil
            return false
        }
        if stableSince == nil { stableSince = time }
        guard time - (stableSince ?? time) >= 0.2 else { return false }
        isAligned = true
        return true
    }
}

struct PhoneRollFilter {
    private(set) var angle: CGFloat?
    private var updatedAt: TimeInterval?
    private let deadband: CGFloat = 0.35 * .pi / 180
    private let timeConstant: TimeInterval = 0.18

    mutating func consume(_ measurement: CGFloat, at time: TimeInterval) -> CGFloat? {
        guard measurement.isFinite, time.isFinite else { return angle }
        let target = ReferenceHorizonPolicy.normalized(measurement)
        guard let previous = angle, let previousTime = updatedAt else {
            angle = target
            updatedAt = time
            return angle
        }
        guard time > previousTime else { return angle }
        updatedAt = time
        let delta = ReferenceHorizonPolicy.normalized(target - previous)
        guard abs(delta) > deadband else { return previous }
        let weight = CGFloat(1 - exp(-min(time - previousTime, 0.1) / timeConstant))
        angle = ReferenceHorizonPolicy.normalized(previous + weight * delta)
        return angle
    }
}

struct ReferenceHorizonProbe {
    /// Rotation applied in Core Image's bottom-left coordinate system.
    let rotation: CGFloat
    let observedAngle: CGFloat
    let confidence: Float

    var originalAngle: CGFloat? {
        guard rotation.isFinite,
              let angle = ReferenceHorizonPolicy.acceptedAngle(observedAngle, confidence: confidence)
        else { return nil }
        return ReferenceHorizonPolicy.normalized(angle + rotation)
    }
}

struct ReferenceHorizonEstimate {
    let angle: CGFloat
    let supportingProbes: Int
    let spread: CGFloat
}

enum ReferenceHorizonEstimator {
    static let consensusTolerance: CGFloat = 2 * .pi / 180
    static let minimumSupportingProbes = 3
    static let probeDegrees: [CGFloat] = {
        var values: [CGFloat] = [0]
        for step in 1...9 {
            let degrees = CGFloat(step) * 5
            values.append(degrees)
            values.append(-degrees)
        }
        return values
    }()

    /// Vision can return no observation on a visibly tilted photo. Analyze rotated
    /// copies, undo each probe rotation, and require independently agreeing results.
    /// This runs only when a reference changes, never on camera frames.
    static func estimate(in image: CGImage, orientation: CGImagePropertyOrientation = .up) -> ReferenceHorizonEstimate? {
        let context = CIContext(options: [.cacheIntermediates: false])
        let oriented = CIImage(cgImage: image).oriented(orientation)
        let scale = min(1, 1536 / max(oriented.extent.width, oriented.extent.height))
        let source = oriented.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        var probes: [ReferenceHorizonProbe] = []
        for degrees in probeDegrees {
            let probe: ReferenceHorizonProbe? = autoreleasepool {
                let rotation = degrees * .pi / 180
                let rotated = source.transformed(by: CGAffineTransform(rotationAngle: rotation))
                guard let cgImage = context.createCGImage(rotated, from: rotated.extent) else { return nil }
                let request = VNDetectHorizonRequest()
                do {
                    try VNImageRequestHandler(cgImage: cgImage, orientation: .up).perform([request])
                    guard let observation = request.results?.first else { return nil }
                    return ReferenceHorizonProbe(rotation: rotation, observedAngle: observation.angle, confidence: observation.confidence)
                } catch {
                    return nil
                }
            }
            if let probe { probes.append(probe) }
        }
        return consensus(probes)
    }

    static func consensus(_ probes: [ReferenceHorizonProbe]) -> ReferenceHorizonEstimate? {
        // A duplicate evaluation of the same rotation is not independent support.
        var rotations: Set<CGFloat> = []
        let angles = probes.compactMap { probe -> CGFloat? in
            guard rotations.insert(probe.rotation).inserted,
                  let angle = probe.originalAngle,
                  abs(angle) <= .pi / 3 else { return nil }
            return angle
        }.sorted()
        guard angles.count >= minimumSupportingProbes else { return nil }
        // Use a bounded-width cluster instead of chaining adjacent outliers.
        let clusters = angles.map { start in angles.filter { $0 >= start && $0 - start <= consensusTolerance } }
        guard let best = clusters.max(by: { $0.count < $1.count }),
              best.count >= minimumSupportingProbes,
              best.count * 2 > angles.count else { return nil }
        let median = best.count.isMultiple(of: 2)
            ? (best[best.count / 2 - 1] + best[best.count / 2]) / 2
            : best[best.count / 2]
        return ReferenceHorizonEstimate(angle: median, supportingProbes: best.count, spread: best.last! - best.first!)
    }
}
