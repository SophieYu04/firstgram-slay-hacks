import XCTest
@testable import Firstgram

final class CameraTutorialPresentationPolicyTests: XCTestCase {
    func testOnlyFirstAIActivationRequestsTutorialPerLaunch() {
        var policy = CameraTutorialPresentationPolicy()
        XCTAssertFalse(policy.isPending)
        policy.alignmentChanged(isEnabled: false, suppressesAutomaticPresentation: false)
        XCTAssertFalse(policy.hasRequestedThisLaunch)
        policy.alignmentChanged(isEnabled: true, suppressesAutomaticPresentation: false)
        XCTAssertTrue(policy.isPending)
        policy.didPresent()
        policy.alignmentChanged(isEnabled: false, suppressesAutomaticPresentation: false)
        policy.alignmentChanged(isEnabled: true, suppressesAutomaticPresentation: false)
        XCTAssertFalse(policy.isPending)
        var newLaunch = CameraTutorialPresentationPolicy()
        newLaunch.alignmentChanged(isEnabled: true, suppressesAutomaticPresentation: false)
        XCTAssertTrue(newLaunch.isPending)
    }

    func testTurningAIOffCancelsBlockedTutorialWithoutRearming() {
        var policy = CameraTutorialPresentationPolicy()
        policy.alignmentChanged(isEnabled: true, suppressesAutomaticPresentation: false)
        policy.alignmentChanged(isEnabled: false, suppressesAutomaticPresentation: false)
        XCTAssertFalse(policy.isPending)
        policy.alignmentChanged(isEnabled: true, suppressesAutomaticPresentation: false)
        XCTAssertFalse(policy.isPending)
    }

    func testSuppressionAppliesToFirstActivation() {
        var policy = CameraTutorialPresentationPolicy()
        policy.alignmentChanged(isEnabled: true, suppressesAutomaticPresentation: true)
        XCTAssertFalse(policy.isPending)
        XCTAssertTrue(policy.hasRequestedThisLaunch)
    }
}

final class TutorialAlignmentModelTests: XCTestCase {
    func testMapsRollAndPitchWithHighSensitivity() {
        var model = TutorialAlignmentModel()
        model.update(with: sample(roll: 0, pitch: 0, timestamp: 0))

        model.update(with: sample(roll: 0.10, pitch: 0.05, timestamp: 0.02))

        XCTAssertEqual(model.normalizedHorizontalOffset, 0.09, accuracy: 0.0001)
        XCTAssertEqual(model.normalizedTopOffset, 0.075, accuracy: 0.0001)
        XCTAssertFalse(model.isCompleted)
    }

    func testClampsMotionToVisibleBounds() {
        var model = TutorialAlignmentModel()
        model.update(with: sample(roll: 0, pitch: 0, timestamp: 0))

        model.update(with: sample(roll: 1, pitch: 1, timestamp: 0.02))
        XCTAssertEqual(
            model.normalizedHorizontalOffset,
            TutorialAlignmentModel.horizontalLimit,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            model.normalizedTopOffset,
            TutorialAlignmentModel.minimumVerticalOffset,
            accuracy: 0.0001
        )

        model.update(with: sample(roll: -1, pitch: -1, timestamp: 0.04))
        XCTAssertEqual(
            model.normalizedHorizontalOffset,
            -TutorialAlignmentModel.horizontalLimit,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            model.normalizedTopOffset,
            TutorialAlignmentModel.maximumVerticalOffset,
            accuracy: 0.0001
        )
    }

    func testCompletesFromTopEdgeEvenWhenHorizontalPositionIsFarAway() {
        var model = TutorialAlignmentModel()
        let alignedPitch = TutorialAlignmentModel.initialTopOffset
            / TutorialAlignmentModel.motionSensitivity
        model.update(with: sample(roll: 0, pitch: 0, timestamp: 0))

        XCTAssertFalse(
            model.update(
                with: sample(roll: 1, pitch: alignedPitch, timestamp: 0.02)
            )
        )
        XCTAssertTrue(
            model.update(
                with: sample(
                    roll: 1,
                    pitch: alignedPitch,
                    timestamp: 0.02
                        + TutorialAlignmentModel.alignmentHoldDuration
                        + 0.01
                )
            )
        )

        XCTAssertTrue(model.isCompleted)
        XCTAssertEqual(model.normalizedTopOffset, 0, accuracy: 0.0001)
        XCTAssertEqual(
            model.normalizedHorizontalOffset,
            TutorialAlignmentModel.horizontalLimit,
            accuracy: 0.0001
        )
    }

    func testLeavingToleranceResetsAlignmentHold() {
        var model = TutorialAlignmentModel()
        let alignedPitch = TutorialAlignmentModel.initialTopOffset
            / TutorialAlignmentModel.motionSensitivity
        model.update(with: sample(roll: 0, pitch: 0, timestamp: 0))
        model.update(with: sample(roll: 0, pitch: alignedPitch, timestamp: 0.02))
        model.update(with: sample(roll: 0, pitch: 0, timestamp: 0.10))

        XCTAssertFalse(
            model.update(with: sample(roll: 0, pitch: alignedPitch, timestamp: 0.16))
        )
        XCTAssertFalse(model.isCompleted)
    }

    func testCompletedModelIgnoresLaterMotion() {
        var model = TutorialAlignmentModel()
        model.beginFallbackAlignment()
        model.finishFallbackAlignment()
        let completedModel = model

        XCTAssertFalse(
            model.update(with: sample(roll: 1, pitch: -1, timestamp: 10))
        )
        XCTAssertEqual(model, completedModel)
    }

    func testFallbackSnapsThenCompletesAndStopsAcceptingMotion() {
        var model = TutorialAlignmentModel()

        model.beginFallbackAlignment()
        XCTAssertEqual(model.phase, .snapping)
        XCTAssertEqual(model.normalizedTopOffset, 0, accuracy: 0.0001)
        XCTAssertFalse(model.acceptsMotion)
        XCTAssertFalse(model.isCompleted)

        model.finishFallbackAlignment()
        XCTAssertEqual(model.phase, .completed)
        XCTAssertTrue(model.isCompleted)
        XCTAssertFalse(model.acceptsMotion)
    }

    private func sample(
        roll: Double,
        pitch: Double,
        timestamp: TimeInterval
    ) -> TutorialMotionSample {
        TutorialMotionSample(roll: roll, pitch: pitch, timestamp: timestamp)
    }
}

final class TutorialCameraDemoSequenceTests: XCTestCase {
    func testCaptureSequenceMovesFromShutterToComparisonAndResets() {
        XCTAssertEqual(
            TutorialCaptureDemoSequence.next(after: .idle),
            .shutterCue
        )
        XCTAssertEqual(
            TutorialCaptureDemoSequence.next(after: .shutterCue),
            .afterShot
        )
        XCTAssertEqual(
            TutorialCaptureDemoSequence.next(after: .afterShot),
            .compareCue
        )
        XCTAssertEqual(
            TutorialCaptureDemoSequence.next(after: .compareCue),
            .comparison
        )
        XCTAssertEqual(
            TutorialCaptureDemoSequence.next(after: .comparison),
            .idle
        )
    }

    func testStepThreeCanRenderOnlyItsTitle() {
        XCTAssertNotNil(CameraTutorialStep.adjustSize.titleKey)
        XCTAssertNil(CameraTutorialStep.adjustSize.bodyKey)
        XCTAssertNil(CameraTutorialStep.adjustAngle.titleKey)
        XCTAssertNil(CameraTutorialStep.adjustAngle.bodyKey)
    }

    func testCaptureAnchorsTargetTheVisibleControls() {
        XCTAssertEqual(TutorialCaptureControlAnchor.shutter.x, 0.50, accuracy: 0.0001)
        XCTAssertEqual(TutorialCaptureControlAnchor.shutter.y, 0.931, accuracy: 0.0001)
        XCTAssertEqual(TutorialCaptureControlAnchor.compare.x, 0.885, accuracy: 0.0001)
        XCTAssertEqual(TutorialCaptureControlAnchor.compare.y, 0.931, accuracy: 0.0001)
    }

    func testDemoTimingMatchesTutorialCadence() {
        XCTAssertEqual(TutorialCameraDemoTiming.initialHold, 800_000_000)
        XCTAssertEqual(TutorialCameraDemoTiming.transition, 300_000_000)
        XCTAssertEqual(TutorialCameraDemoTiming.angleTransition, 180_000_000)
        XCTAssertEqual(TutorialCameraDemoTiming.postActionHold, 800_000_000)
        XCTAssertEqual(TutorialCameraDemoTiming.endpointHold, 1_600_000_000)
    }
}
