import CoreGraphics

struct HumanBoxAlignmentResult: Equatable {
    let scaleRatio: CGFloat
    let score: Double
    let centerOffset: CGFloat
}

struct AlignmentCorrection {
    // Algorithmic image rotation is intentionally disabled; users level the phone.
    let zoomMultiplier: CGFloat
    var measuredScaleRatio: CGFloat? = nil
}

enum HumanBoxAlignment {
    static func compare(live: CGRect, reference: CGRect) -> HumanBoxAlignmentResult? {
        guard live.width > 0, live.height > 0, reference.width > 0, reference.height > 0 else { return nil }
        let centerOffset = hypot(live.midX - reference.midX, live.midY - reference.midY)
        let widthError = abs(log(live.width / reference.width))
        let heightError = abs(log(live.height / reference.height))
        let score = max(0, 1 - Double(centerOffset * 2.6 + (widthError + heightError) * 0.45))
        return HumanBoxAlignmentResult(
            scaleRatio: reference.height / live.height,
            score: score,
            centerOffset: centerOffset
        )
    }
}

struct HumanBoxMatch: Equatable {
    let referenceIndex: Int
    let liveIndex: Int
    let alignment: HumanBoxAlignmentResult
}

enum HumanBoxMultiMatchPolicy {
    /// Pair each reference person with at most one live person. The nearest
    /// geometrically compatible candidate wins, so one live person cannot
    /// satisfy two reference boxes.
    static func match(reference: [CGRect], live: [CGRect]) -> [HumanBoxMatch] {
        var remaining = Set(live.indices)
        var matches: [HumanBoxMatch] = []
        for referenceIndex in reference.indices {
            let candidates = remaining.compactMap { liveIndex -> (Int, HumanBoxAlignmentResult)? in
                guard let result = HumanBoxAlignment.compare(
                    live: live[liveIndex],
                    reference: reference[referenceIndex]
                ) else { return nil }
                return (liveIndex, result)
            }
            guard let best = candidates.min(by: {
                if $0.1.centerOffset == $1.1.centerOffset {
                    return $0.1.score > $1.1.score
                }
                return $0.1.centerOffset < $1.1.centerOffset
            }) else { continue }
            remaining.remove(best.0)
            matches.append(HumanBoxMatch(
                referenceIndex: referenceIndex,
                liveIndex: best.0,
                alignment: best.1
            ))
        }
        return matches
    }
}

enum AutomaticZoomPolicy {
    static let maximumAutomaticDisplayZoom: CGFloat = 5
    static let minimumRelativeChange: CGFloat = 0.01

    static func targetZoom(current: CGFloat, multiplier: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        guard current > 0, multiplier.isFinite, multiplier > 0 else { return current }
        // Re-enabling AI above its zoom-in limit must not itself zoom out.
        // Allow size-driven zoom-out from the manual setting without adding zoom-in.
        let upperBound = max(minimum, min(maximum, max(current, maximumAutomaticDisplayZoom)))
        return min(max(current * multiplier, minimum), upperBound)
    }

    static func shouldApply(current: CGFloat, target: CGFloat) -> Bool {
        current > 0 && abs(target - current) / current >= minimumRelativeChange
    }
}

/// Collect measurements only while the lens is stationary. Lock the absolute
/// target between batches instead of repeatedly integrating detection noise.
struct StableAutomaticZoom {
    private var samples: [(time: CFTimeInterval, target: CGFloat)] = []
    private var lastSampleAt: CFTimeInterval?
    private var settleUntil: CFTimeInterval = 0
    private var lockedTarget: CGFloat?
    private var generation: Int?

    mutating func target(current: CGFloat, ratio: CGFloat?, at time: CFTimeInterval,
                         generation: Int, minimum: CGFloat, maximum: CGFloat) -> CGFloat? {
        if self.generation != generation {
            self = StableAutomaticZoom()
            self.generation = generation
        }
        guard time >= settleUntil else { return nil }
        guard let ratio, ratio.isFinite, ratio > 0, current.isFinite, current > 0 else {
            samples.removeAll()
            lastSampleAt = nil
            return nil
        }
        if let lastSampleAt {
            guard time > lastSampleAt else { return nil }
            if time - lastSampleAt > 0.3 { samples.removeAll() }
        }
        lastSampleAt = time
        let candidate = AutomaticZoomPolicy.targetZoom(current: current, multiplier: ratio,
                                                       minimum: minimum, maximum: maximum)
        // Once acquired, keep the ground truth through ordinary detector noise.
        if let lockedTarget, abs(log(candidate / lockedTarget)) < log(1.08) {
            samples.removeAll()
            return nil
        }
        if let first = samples.first, abs(log(candidate / first.target)) > log(1.06) {
            samples.removeAll()
        }
        samples.append((time, candidate))
        guard samples.count >= 5, time - samples[0].time >= 0.45 else { return nil }
        let sorted = samples.map(\.target).sorted()
        let target = sorted[sorted.count / 2]
        samples.removeAll()
        lockedTarget = target
        guard abs(log(target / current)) >= log(1.05) else { return nil }
        // Discard frames captured before the new lens setting has settled.
        settleUntil = time + 0.8
        return target
    }
}

enum SelfieAutomaticZoomPolicy {
    /// A camera has one zoom factor. Wait for every reference person, then use
    /// the smallest requested scale so one person cannot drive the others out.
    static func alignment(matches: [HumanBoxMatch], referenceCount: Int) -> HumanBoxAlignmentResult? {
        guard referenceCount > 0, matches.count == referenceCount,
              matches.allSatisfy({ $0.alignment.scaleRatio.isFinite && $0.alignment.scaleRatio > 0 }) else {
            return nil
        }
        return matches.min { $0.alignment.scaleRatio < $1.alignment.scaleRatio }?.alignment
    }
}

final class AlignmentStateMachine {
    enum Phase: Equatable {
        case acquiring, aligned
        static func didEnterAligned(from previous: Phase, to current: Phase) -> Bool {
            previous == .acquiring && current == .aligned
        }
    }

    private(set) var phase: Phase = .acquiring
    private var stableSince: CFTimeInterval?
    private var lastReliableAt: CFTimeInterval = 0
    private var filteredLogScale: CGFloat = 0
    private var zoomReady = false
    private let maximumZoomStep = log(CGFloat(1.05))
    private let zoomDeadband = log(CGFloat(1.015))
    private let alignedCenterTolerance: CGFloat = 0.08
    private let alignedScaleTolerance = log(CGFloat(1.10))
    private let alignmentHoldDuration: CFTimeInterval = 0.25
    private let reshowCenterTolerance: CGFloat = 0.13
    private let reshowScaleTolerance = log(CGFloat(1.22))

    func consume(result: HumanBoxAlignmentResult, at time: CFTimeInterval, allowsZoom: Bool = true, angleIsAligned: Bool = true) -> AlignmentCorrection {
        lastReliableAt = time
        let absoluteScaleError = abs(log(result.scaleRatio))
        if phase == .aligned,
           (!angleIsAligned || result.score < 0.45 || result.centerOffset > reshowCenterTolerance || absoluteScaleError > reshowScaleTolerance) {
            phase = .acquiring
            stableSince = nil
        } else if phase == .acquiring {
            if angleIsAligned && result.centerOffset <= alignedCenterTolerance && absoluteScaleError <= alignedScaleTolerance {
                if stableSince == nil { stableSince = time }
                if time - (stableSince ?? time) >= alignmentHoldDuration { phase = .aligned }
            } else {
                stableSince = nil
            }
        }

        guard allowsZoom else { resetZoom(); return AlignmentCorrection(zoomMultiplier: 1) }
        guard result.scaleRatio.isFinite, result.scaleRatio > 0 else {
            return AlignmentCorrection(zoomMultiplier: 1)
        }
        let logScale = log(result.scaleRatio)
        if zoomReady {
            filteredLogScale += (logScale - filteredLogScale) * 0.35
        } else {
            zoomReady = true
            filteredLogScale = logScale
        }
        let step = abs(filteredLogScale) < zoomDeadband
            ? 0
            : min(max(filteredLogScale, -maximumZoomStep), maximumZoomStep)
        return AlignmentCorrection(zoomMultiplier: exp(step), measuredScaleRatio: result.scaleRatio)
    }

    func missingHuman(at time: CFTimeInterval) -> AlignmentCorrection {
        stableSince = nil
        if lastReliableAt > 0, time - lastReliableAt > 0.8 { reset() }
        return AlignmentCorrection(zoomMultiplier: 1)
    }

    func reset() { phase = .acquiring; stableSince = nil; lastReliableAt = 0; resetZoom() }
    func resetZoom() { filteredLogScale = 0; zoomReady = false }
}
