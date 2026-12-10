import XCTest
import SwiftUI
import Observation
import UIKit
import CoreImage
import CoreLocation
import ImageIO
import Vision
import Supabase
@testable import Firstgram

private extension UIView {
    func descendant(withAccessibilityIdentifier identifier: String) -> UIView? {
        if accessibilityIdentifier == identifier { return self }
        for subview in subviews {
            if let match = subview.descendant(withAccessibilityIdentifier: identifier) {
                return match
            }
        }
        return nil
    }
}

final class RotationMathTests: XCTestCase {
    @MainActor
    func testReferencePreviewExposesEditButtonAndDoesNotInterceptItsTouches() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { _ in
            UIColor.gray.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 100, height: 100))
        }
        var editCount = 0
        let preview = ReferencePreviewViewController(image: image, onEdit: { editCount += 1 })
        preview.loadViewIfNeeded()
        preview.view.frame = CGRect(x: 0, y: 0, width: 320, height: 568)
        preview.view.layoutIfNeeded()
        let edit = try XCTUnwrap(preview.view.descendant(
            withAccessibilityIdentifier: "camera.reference.frame.edit") as? UIButton)
        XCTAssertFalse(edit.isHidden)
        XCTAssertEqual(edit.bounds.size, CGSize(width: 44, height: 44))
        XCTAssertEqual(edit.backgroundColor, UIColor.clear)
        XCTAssertTrue(preview.view.bounds.contains(edit.frame))
        XCTAssertFalse(preview.view.gestureRecognizers?.contains { $0 is UITapGestureRecognizer } ?? false)
        edit.sendActions(for: .touchUpInside)
        XCTAssertEqual(editCount, 1)
    }

    func testCameraPersonGuidesHaveNotchedTopAndSeparateHighlightEdge() {
        let frame = HumanFrame(
            boundingBox: CGRect(x: 0.2, y: 0.15, width: 0.6, height: 0.7),
            imageSize: CGSize(width: 300, height: 400),
            framingMode: .upperBody,
            confidence: 1
        )
        let viewport = CGRect(x: 0, y: 0, width: 300, height: 400)
        let guide = HumanFrameGuideGeometry.path(for: frame, viewport: viewport, aspectFit: false)
        let top = HumanFrameGuideGeometry.topEdgePath(for: frame, viewport: viewport, aspectFit: false)
        var guideLineCount = 0
        var topLineCount = 0
        guide.cgPath.applyWithBlock { if $0.pointee.type == .addLineToPoint { guideLineCount += 1 } }
        top.cgPath.applyWithBlock { if $0.pointee.type == .addLineToPoint { topLineCount += 1 } }
        XCTAssertEqual(guideLineCount, 6)
        XCTAssertEqual(topLineCount, 4)
    }

    func testStableZoomAcquiresOneAbsoluteTargetThenIgnoresStationaryNoise() {
        var zoom = StableAutomaticZoom()
        var current: CGFloat = 1
        var commands: [CGFloat] = []
        for index in 0..<120 {
            let noise: CGFloat = [0.99, 1.01, 1, 1.02, 0.98][index % 5]
            let ratio = 2 / current * noise
            if let target = zoom.target(current: current, ratio: ratio, at: Double(index) * 0.1,
                                        generation: 1, minimum: 0.5, maximum: 5) {
                commands.append(target)
                current = target
            }
        }
        XCTAssertEqual(commands.count, 1)
        XCTAssertEqual(current, 2, accuracy: 0.05)
    }

    func testReenabledAutomaticZoomPreservesMatchedManualZoomAboveLimit() {
        var zoom = StableAutomaticZoom()
        for index in 0..<20 {
            XCTAssertNil(zoom.target(current: 8, ratio: 1, at: Double(index) * 0.1,
                                     generation: 1, minimum: 0.5, maximum: 12))
        }
        XCTAssertEqual(AutomaticZoomPolicy.targetZoom(current: 8, multiplier: 1.2,
                                                      minimum: 0.5, maximum: 12), 8)
        XCTAssertEqual(AutomaticZoomPolicy.targetZoom(current: 8, multiplier: 0.9,
                                                      minimum: 0.5, maximum: 12), 7.2, accuracy: 0.0001)
        XCTAssertEqual(AutomaticZoomPolicy.targetZoom(current: 8, multiplier: 0.5,
                                                      minimum: 0.5, maximum: 12), 4)
    }

    func testStableZoomCorrectsPersistentElevenPercentMismatchAfterLock() throws {
        var zoom = StableAutomaticZoom()
        for index in 0..<8 {
            XCTAssertNil(zoom.target(current: 1, ratio: 1, at: Double(index) * 0.1,
                                     generation: 1, minimum: 0.5, maximum: 5))
        }
        var correction: CGFloat?
        for index in 8..<30 {
            let candidate = zoom.target(current: 1, ratio: 1.11, at: Double(index) * 0.1,
                                        generation: 1, minimum: 0.5, maximum: 5)
            if correction == nil { correction = candidate }
        }
        XCTAssertEqual(try XCTUnwrap(correction), 1.11, accuracy: 0.0001)
    }

    func testStableZoomIgnoresSmallNoiseAfterLock() {
        var zoom = StableAutomaticZoom()
        for index in 0..<8 {
            XCTAssertNil(zoom.target(current: 1, ratio: 1, at: Double(index) * 0.1,
                                     generation: 1, minimum: 0.5, maximum: 5))
        }
        for index in 8..<80 {
            let noise: CGFloat = [0.98, 1, 1.02][index % 3]
            XCTAssertNil(zoom.target(current: 1, ratio: noise, at: Double(index) * 0.1,
                                     generation: 1, minimum: 0.5, maximum: 5))
        }
    }

    func testStableZoomDiscardsOldFramesAndReacquiresSustainedMovement() {
        var zoom = StableAutomaticZoom()
        for index in 0..<5 {
            XCTAssertNil(zoom.target(current: 1, ratio: 2, at: Double(index) * 0.1,
                                     generation: 1, minimum: 0.5, maximum: 5))
        }
        XCTAssertEqual(zoom.target(current: 1, ratio: 2, at: 0.5,
                                   generation: 1, minimum: 0.5, maximum: 5), 2)
        // Old pre-adjustment detections must not turn a 2x target into 4x.
        for index in 6...12 {
            XCTAssertNil(zoom.target(current: 2, ratio: 2, at: Double(index) * 0.1,
                                     generation: 1, minimum: 0.5, maximum: 5))
        }
        var commands: [CGFloat] = []
        for index in 14..<40 {
            if let target = zoom.target(current: 2, ratio: 0.75, at: Double(index) * 0.1,
                                        generation: 1, minimum: 0.5, maximum: 5) {
                commands.append(target)
            }
        }
        XCTAssertEqual(commands, [1.5])
    }

    func testStableZoomRequiresContinuousEvidenceAndResetsForNewReference() {
        var zoom = StableAutomaticZoom()
        for index in 0..<30 {
            XCTAssertNil(zoom.target(current: 1, ratio: index % 3 == 0 ? nil : 2,
                                     at: Double(index) * 0.1, generation: 1, minimum: 0.5, maximum: 5))
        }
        var commands: [CGFloat] = []
        for generation in 2...3 {
            for index in 0..<7 {
                if let target = zoom.target(current: 1, ratio: 2, at: 4 + Double(index) * 0.1,
                                            generation: generation, minimum: 0.5, maximum: 5) {
                    commands.append(target)
                }
            }
        }
        XCTAssertEqual(commands, [2, 2])
    }

    @MainActor
    func testDetectionButtonsUseTransparentCutoutsAndWhiteDisabledGlyphs() throws {
        let camera = CameraViewController(referenceStore: ReferenceStore())
        camera.loadViewIfNeeded()
        let buttons = camera.view.subviews.compactMap { $0 as? UIButton }
        let aiButton = try XCTUnwrap(buttons.first { $0.accessibilityLabel == "AI 縮放" })
        if aiButton.accessibilityTraits.contains(.selected) { aiButton.sendActions(for: .touchUpInside) }
        for label in ["臉框偵測", "AI 縮放"] {
            let button = try XCTUnwrap(buttons.first { $0.accessibilityLabel == label })
            if !button.accessibilityTraits.contains(.selected) { button.sendActions(for: .touchUpInside) }
            func pixels() throws -> [UInt8] {
                let image = try XCTUnwrap(button.backgroundImage(for: .normal)?.cgImage)
                var bytes = [UInt8](repeating: 0, count: 36 * 36 * 4)
                try bytes.withUnsafeMutableBytes { buffer in
                    let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 36, height: 36,
                        bitsPerComponent: 8, bytesPerRow: 36 * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.draw(image, in: CGRect(x: 0, y: 0, width: 36, height: 36))
                }
                return bytes
            }
            let enabled = try pixels()
            let center = (8..<28).flatMap { y in (8..<28).map { x in (y * 36 + x) * 4 } }
            XCTAssertTrue(center.contains { enabled[$0 + 3] < 100 }, label)
            XCTAssertTrue(center.contains { enabled[$0 + 3] == 255 }, label)
            button.sendActions(for: .touchUpInside)
            let disabled = try pixels()
            XCTAssertFalse(button.accessibilityTraits.contains(.selected), label)
            XCTAssertGreaterThan(center.filter { disabled[$0 + 3] >= 125 }.count,
                                 center.count * 3 / 4, label)
            XCTAssertTrue(center.contains { disabled[$0] > 220 && disabled[$0 + 1] > 220 && disabled[$0 + 2] > 220 }, label)
        }
    }

    func testReferenceTiltDoesNotInflateAutomaticZoomTarget() throws {
        let size = CGSize(width: 300, height: 400)
        let original = CGRect(x: 90, y: 100, width: 90, height: 180)
        let center = CGPoint(x: original.midX, y: original.midY)
        for angle: CGFloat in [-.pi / 6, .pi / 6] {
            let pixels = [CGPoint(x: original.minX, y: original.minY), CGPoint(x: original.maxX, y: original.minY), CGPoint(x: original.maxX, y: original.maxY), CGPoint(x: original.minX, y: original.maxY)]
            let corners = pixels.map { point in
                let dx = point.x - center.x, dy = point.y - center.y
                return CGPoint(x: (center.x + cos(angle) * dx - sin(angle) * dy) / size.width,
                               y: (center.y + sin(angle) * dx + cos(angle) * dy) / size.height)
            }
            let frame = HumanFrame(boundingBox: try XCTUnwrap(HumanRollProjection.bounds(of: corners)), imageSize: size, framingMode: .upperBody, confidence: 1, orientedCorners: corners)
            let target = HumanCoordinateMapper.aspectFillGuideRect(frame, viewport: CGRect(origin: .zero, size: size))
            XCTAssertEqual(target.width, original.width, accuracy: 0.001)
            XCTAssertEqual(target.height, original.height, accuracy: 0.001)
            XCTAssertEqual(target.midX, original.midX, accuracy: 0.001)
            XCTAssertEqual(target.midY, original.midY, accuracy: 0.001)
        }
    }

    func testPhoneRollFilterRejectsHandTremorButFollowsDeliberateRotation() throws {
        var filter = PhoneRollFilter()
        XCTAssertEqual(filter.consume(0, at: 0), 0)
        for sample in 1...30 {
            let tremor: CGFloat = (sample.isMultiple(of: 2) ? 0.2 : -0.2) * .pi / 180
            XCTAssertEqual(filter.consume(tremor, at: Double(sample) / 30), 0)
        }
        let target: CGFloat = 20 * .pi / 180
        let first = try XCTUnwrap(filter.consume(target, at: 1 + 1.0 / 30))
        XCTAssertGreaterThan(first, 0)
        XCTAssertLessThan(first, 5 * .pi / 180)
        for sample in 2...30 { _ = filter.consume(target, at: 1 + Double(sample) / 30) }
        let settled = try XCTUnwrap(filter.angle)
        XCTAssertEqual(settled, target, accuracy: 0.36 * .pi / 180)
        XCTAssertEqual(filter.consume(.nan, at: 3), settled)
        XCTAssertEqual(filter.consume(-target, at: 1), settled)
    }

    @MainActor
    func testReferenceFaceMovesRigidlyWithItsHumanGuide() throws {
        let size = CGSize(width: 300, height: 400)
        let rectangle = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.6)
        let referenceAngle: CGFloat = .pi / 9
        for oriented in [false, true] {
            let corners = oriented
                ? try XCTUnwrap(HumanRollProjection(sourceSize: size, screenAngle: referenceAngle)).originalCorners(for: rectangle)
                : nil
            let frame = HumanFrame(boundingBox: corners.flatMap(HumanRollProjection.bounds(of:)) ?? rectangle, imageSize: size, framingMode: .upperBody, confidence: 1, orientedCorners: corners)
            let view = CameraRenderView(frame: CGRect(origin: .zero, size: size))
            view.layoutIfNeeded()
            view.setReferenceHuman(ReferenceHuman(frame: frame, foregroundMask: nil, foregroundMaskEdge: nil))
            view.setReferenceFaceBoxes([
                HumanFaceFrame(
                    boundingBox: CGRect(x: 0.35, y: 0.25, width: 0.15, height: 0.12),
                    imageSize: size,
                    confidence: 1
                )
            ])
            view.setReferenceHorizonAngle(referenceAngle)
            let layers = (view.layer.sublayers ?? []) + view.subviews.flatMap { $0.layer.sublayers ?? [] }
            let body = try XCTUnwrap(layers.first { $0.name == "camera.reference.body" } as? CAShapeLayer)
            let face = try XCTUnwrap(layers.first { $0.name == "camera.reference.faces" } as? CAShapeLayer)
            let bodyBounds = try XCTUnwrap(body.path).boundingBoxOfPath
            let faceBounds = try XCTUnwrap(face.path).boundingBoxOfPath
            let dx = faceBounds.midX - bodyBounds.midX
            let dy = faceBounds.midY - bodyBounds.midY
            for roll: CGFloat in [-.pi / 6, .pi / 6, 0] {
                view.setLiveHorizonAngle(roll)
                let actual = try XCTUnwrap(face.path).boundingBoxOfPath
                XCTAssertEqual(actual.midX, bodyBounds.midX + cos(roll) * dx + sin(roll) * dy, accuracy: 0.001)
                XCTAssertEqual(actual.midY, bodyBounds.midY - sin(roll) * dx + cos(roll) * dy, accuracy: 0.001)
                let currentBody = try XCTUnwrap(body.path).boundingBoxOfPath
                XCTAssertEqual(currentBody.midX, bodyBounds.midX, accuracy: 0.001)
                XCTAssertEqual(currentBody.midY, bodyBounds.midY, accuracy: 0.001)
            }
        }
    }

    @MainActor
    func testRearFaceOnlyGuideSurvivesUnknownHorizonAndCameraFlip() throws {
        let size = CGSize(width: 300, height: 400)
        let view = CameraRenderView(frame: CGRect(origin: .zero, size: size))
        view.layoutIfNeeded()
        let face = HumanFaceFrame(
            boundingBox: CGRect(x: 0.35, y: 0.2, width: 0.2, height: 0.15),
            imageSize: size,
            confidence: 1
        )
        let faceOnly = CameraDetectionSettings(
            faceDetectionEnabled: true, boxDetectionEnabled: false, aiZoomEnabled: false
        )
        let layer = try XCTUnwrap((view.layer.sublayers ?? []).first {
            $0.name == "camera.reference.faces"
        } as? CAShapeLayer)
        view.setReferenceFaceBoxes([face])
        view.setDetectionSettings(faceOnly, facing: .rear)
        view.setReferenceHorizonAngle(nil)
        let original = try XCTUnwrap(layer.path)
        XCTAssertFalse(original.isEmpty)
        XCTAssertEqual(layer.opacity, 1)
        let body = HumanFrame(
            boundingBox: CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.6),
            imageSize: size, framingMode: .upperBody, confidence: 1
        )
        XCTAssertTrue(ReferenceGuideGeometry.path(
            for: body, viewport: CGRect(origin: .zero, size: size),
            aspectFit: false, angle: nil
        ).isEmpty)

        view.setLiveHorizonAngle(.pi / 6)
        XCTAssertEqual(layer.path?.boundingBox, original.boundingBox)
        view.setReferenceHorizonAngle(.nan)
        XCTAssertEqual(layer.path?.boundingBox, original.boundingBox)
        view.setReferenceHorizonAngle(.pi / 6)
        XCTAssertNotEqual(layer.path?.boundingBox, original.boundingBox)
        view.setDetectionSettings(faceOnly, facing: .front)
        XCTAssertEqual(layer.path?.boundingBox, original.boundingBox)
        view.setDetectionSettings(faceOnly, facing: .rear)
        view.setReferenceHorizonAngle(nil)
        XCTAssertEqual(layer.path?.boundingBox, original.boundingBox)
    }

    @MainActor
    func testPhoneRollKeepsLiveCameraGeometryAndWorldAnchorsReference() throws {
        let view = CameraRenderView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.layoutIfNeeded()
        let frame = HumanFrame(boundingBox: CGRect(x: 0.3, y: 0.2, width: 0.3, height: 0.5), imageSize: CGSize(width: 300, height: 400), framingMode: .upperBody, confidence: 1)
        view.setReferenceHuman(ReferenceHuman(frame: frame, foregroundMask: nil, foregroundMaskEdge: nil))
        view.setReferenceHorizonAngle(.pi / 6)
        view.setDetectionSettings(CameraDetectionSettings(faceDetectionEnabled: false, manualGuidanceMode: .box, aiZoomEnabled: true), facing: .rear)
        view.setLiveFrame(frame)
        let layers = (view.layer.sublayers ?? []) + view.subviews.flatMap { $0.layer.sublayers ?? [] }
        let green = try XCTUnwrap(layers.first { $0.name == "camera.reference.body" } as? CAShapeLayer)
        let pink = try XCTUnwrap(layers.first { $0.name == "camera.live.bodies" } as? CAShapeLayer)
        let fixedGreen = try XCTUnwrap(green.path)
        let levelPink = try XCTUnwrap(pink.path)
        for angle: CGFloat in [-.pi / 6, .pi / 6, 0] {
            let measured = try XCTUnwrap(ReferenceHorizonPolicy.liveAngle(gravityX: sin(Double(angle)), gravityY: -cos(Double(angle))))
            view.setLiveHorizonAngle(measured)
            let expected = UIBezierPath(cgPath: levelPink)
            let actual = try XCTUnwrap(pink.path)
            // A rotated rectangle has the same bounds at +a and -a. Check an
            // actual path point so counter-rotation cannot pass this test.
            func firstPoint(_ path: CGPath) throws -> CGPoint {
                var point: CGPoint?
                path.applyWithBlock { element in
                    if point == nil, element.pointee.type == .moveToPoint {
                        point = element.pointee.points[0]
                    }
                }
                return try XCTUnwrap(point)
            }
            let actualPoint = try firstPoint(actual)
            let expectedPoint = try firstPoint(expected.cgPath)
            XCTAssertEqual(actualPoint.x, expectedPoint.x, accuracy: 0.001)
            XCTAssertEqual(actualPoint.y, expectedPoint.y, accuracy: 0.001)
            XCTAssertEqual(actual.boundingBoxOfPath.minX, expected.cgPath.boundingBoxOfPath.minX, accuracy: 0.001)
            XCTAssertEqual(actual.boundingBoxOfPath.height, expected.cgPath.boundingBoxOfPath.height, accuracy: 0.001)
            let expectedGreen = UIBezierPath(cgPath: fixedGreen)
            ReferenceGuideGeometry.rotate(expectedGreen, angle: -angle)
            let actualGreenPoint = try firstPoint(XCTUnwrap(green.path))
            let expectedGreenPoint = try firstPoint(expectedGreen.cgPath)
            XCTAssertEqual(actualGreenPoint.x, expectedGreenPoint.x, accuracy: 0.001)
            XCTAssertEqual(actualGreenPoint.y, expectedGreenPoint.y, accuracy: 0.001)
            XCTAssertEqual(actual, levelPink, "Camera coordinates already rotate physically with the phone")
        }
        view.setLiveHorizonAngle(.pi / 6)
        view.setDetectionSettings(
            CameraDetectionSettings(faceDetectionEnabled: false, boxDetectionEnabled: true, aiZoomEnabled: false),
            facing: .front
        )
        view.setDetectionSettings(CameraDetectionSettings(faceDetectionEnabled: false, boxDetectionEnabled: true, aiZoomEnabled: true), facing: .front)
        view.setLiveFrames([frame])
        XCTAssertEqual(pink.path, levelPink, "Rear camera level must not rotate selfie guides")
    }

    @MainActor
    func testReferenceWorldAngleStaysFixedAcrossPhoneRolls() throws {
        let size = CGSize(width: 300, height: 400)
        let targetAngle: CGFloat = .pi / 6
        let projection = try XCTUnwrap(HumanRollProjection(sourceSize: size, screenAngle: targetAngle))
        let corners = projection.originalCorners(for: CGRect(x: 0.3, y: 0.3, width: 0.25, height: 0.4))
        let frame = HumanFrame(boundingBox: try XCTUnwrap(HumanRollProjection.bounds(of: corners)), imageSize: size, framingMode: .upperBody, confidence: 1, orientedCorners: corners)
        let view = CameraRenderView(frame: CGRect(origin: .zero, size: size))
        view.layoutIfNeeded()
        view.setReferenceHuman(ReferenceHuman(frame: frame, foregroundMask: nil, foregroundMaskEdge: nil))
        view.setReferenceHorizonAngle(targetAngle)
        let layers = (view.layer.sublayers ?? []) + view.subviews.flatMap { $0.layer.sublayers ?? [] }
        let green = try XCTUnwrap(layers.first { $0.name == "camera.reference.body" } as? CAShapeLayer)
        let phoneRolls: [CGFloat] = [0, .pi / 6, -.pi / 6, .pi / 9, 0, .pi / 6]
        for phoneRoll in phoneRolls {
            view.setLiveHorizonAngle(phoneRoll)
            var edge: [CGPoint] = []
            try XCTUnwrap(green.path).applyWithBlock { element in
                if edge.count < 2, element.pointee.type == .moveToPoint || element.pointee.type == .addLineToPoint {
                    edge.append(element.pointee.points[0])
                }
            }
            XCTAssertEqual(edge.count, 2)
            let screenAngle = atan2(edge[1].y - edge[0].y, edge[1].x - edge[0].x)
            XCTAssertEqual(screenAngle + phoneRoll, targetAngle, accuracy: 0.0001,
                           "Reference angle relative to the real horizon must remain constant")
        }
        view.setReferenceHorizonAngle(nil)
        view.setLiveHorizonAngle(.pi / 6)
        XCTAssertEqual(green.path?.isEmpty, false, "Oriented corners already provide the reference angle")
        view.setReferenceHuman(ReferenceHuman(frame: HumanFrame(
            boundingBox: frame.boundingBox, imageSize: size, framingMode: .upperBody,
            confidence: 1), foregroundMask: nil, foregroundMaskEdge: nil))
        XCTAssertEqual(green.path?.isEmpty, true, "An unoriented frame still requires a known horizon")
    }

    func testAlignmentComparesWorldAnchoredGreenWithDisplayedPink() {
        for reference: CGFloat in [-.pi / 6, .pi / 6] {
            XCTAssertTrue(ReferenceHorizonPolicy.isAligned(
                ReferenceHorizonPolicy.guideAlignmentResidual(reference: reference, phoneRoll: reference)))
            XCTAssertFalse(ReferenceHorizonPolicy.isAligned(
                ReferenceHorizonPolicy.guideAlignmentResidual(reference: reference, phoneRoll: reference / 2)))
        }
        XCTAssertNil(ReferenceHorizonPolicy.guideAlignmentResidual(reference: nil, phoneRoll: 0))
        XCTAssertNil(ReferenceHorizonPolicy.guideAlignmentResidual(reference: 0, phoneRoll: nil))
    }

    func testTopEdgeAlignmentPulsesOnceAndEnablesBothZoomDirectionsBeforeSizeMatches() {
        var gate = HorizonAlignmentGate()
        XCTAssertFalse(gate.consume(0, at: 1))
        XCTAssertFalse(gate.consume(0, at: 1.1))
        XCTAssertTrue(gate.consume(0, at: 1.21))
        for (scale, zoomsIn) in [(CGFloat(1.5), true), (CGFloat(0.7), false)] {
            let state = AlignmentStateMachine()
            let correction = state.consume(
                result: HumanBoxAlignmentResult(scaleRatio: scale, score: 0.5, centerOffset: 0),
                at: 1.22, allowsZoom: gate.isAligned, angleIsAligned: gate.isAligned)
            XCTAssertEqual(state.phase, .acquiring, "Size has not matched yet")
            if zoomsIn { XCTAssertGreaterThan(correction.zoomMultiplier, 1) }
            else { XCTAssertLessThan(correction.zoomMultiplier, 1) }
        }
        XCTAssertFalse(gate.consume(4 * .pi / 180, at: 1.3))
        XCTAssertTrue(gate.isAligned, "Minor tremor must not interrupt zoom or pulse again")
        XCTAssertFalse(gate.consume(6 * .pi / 180, at: 1.4))
        XCTAssertFalse(gate.isAligned)
        let stopped = AlignmentStateMachine().consume(
            result: HumanBoxAlignmentResult(scaleRatio: 1.5, score: 0.5, centerOffset: 0),
            at: 1.4, allowsZoom: gate.isAligned, angleIsAligned: gate.isAligned)
        XCTAssertEqual(stopped.zoomMultiplier, 1)
        XCTAssertFalse(gate.consume(0, at: 1.5))
        XCTAssertTrue(gate.consume(0, at: 1.71))
        XCTAssertFalse(gate.consume(nil, at: 1.8))
        XCTAssertFalse(gate.isAligned)
    }

    func testHumanRollProjectionMapsActualCornersInPixelCoordinates() throws {
        let size = CGSize(width: 1000, height: 1500)
        for angle: CGFloat in [-.pi / 6, 0, .pi / 6] {
            let projection = try XCTUnwrap(HumanRollProjection(sourceSize: size, screenAngle: angle))
            let rectangle = CGRect(x: 0.3, y: 0.3, width: 0.25, height: 0.4)
            let corners = projection.originalCorners(for: rectangle)
            XCTAssertEqual(corners.count, 4)
            let dx = (corners[1].x - corners[0].x) * size.width
            let dy = (corners[1].y - corners[0].y) * size.height
            XCTAssertEqual(atan2(dy, dx), angle, accuracy: 0.0001)
            let restored = CGPoint(x: corners[0].x * size.width, y: (1 - corners[0].y) * size.height).applying(projection.transform)
            XCTAssertEqual(restored.x, projection.leveledExtent.minX + rectangle.minX * projection.leveledExtent.width, accuracy: 0.0001)
            XCTAssertEqual(restored.y, projection.leveledExtent.minY + rectangle.maxY * projection.leveledExtent.height, accuracy: 0.0001)
            XCTAssertGreaterThan(HumanRollProjection.matchScore(corners: corners, target: try XCTUnwrap(HumanRollProjection.bounds(of: corners))), 0.99)
            XCTAssertEqual(HumanRollProjection.matchScore(corners: corners, target: CGRect(x: 4, y: 4, width: 1, height: 1)), 0)
        }
        XCTAssertNil(HumanRollProjection(sourceSize: .zero, screenAngle: 0))
        XCTAssertNil(HumanRollProjection(sourceSize: size, screenAngle: .nan))
    }

    @MainActor
    func testLivePinkRollFollowsImageWhileReferenceGreenStaysFixed() throws {
        let size = CGSize(width: 1000, height: 1500)
        let sourceBox = CGRect(x: 0.3, y: 0.25, width: 0.25, height: 0.5)
        func frame(at angle: CGFloat) throws -> HumanFrame {
            let projection = try XCTUnwrap(HumanRollProjection(sourceSize: size, screenAngle: angle))
            let corners = projection.originalCorners(for: sourceBox)
            return HumanFrame(boundingBox: try XCTUnwrap(HumanRollProjection.bounds(of: corners)), imageSize: size, framingMode: .upperBody, confidence: 1, orientedCorners: corners)
        }
        let reference = try frame(at: .pi / 6)
        let camera = CameraRenderView(frame: CGRect(x: 0, y: 0, width: 300, height: 450))
        camera.setDetectionSettings(CameraDetectionSettings(manualGuidanceMode: .box, aiZoomEnabled: true), facing: .rear)
        camera.setOutputAspectRatio(CGFloat(2) / 3)
        camera.layoutIfNeeded()
        camera.setReferenceHuman(ReferenceHuman(frame: reference, foregroundMask: nil, foregroundMaskEdge: nil))
        camera.setReferenceHorizonAngle(.pi / 6)
        let layers = (camera.layer.sublayers ?? []) + camera.subviews.flatMap { $0.layer.sublayers ?? [] }
        let green = try XCTUnwrap(layers.first { $0.name == "camera.reference.body" } as? CAShapeLayer)
        let pink = try XCTUnwrap(layers.first { $0.name == "camera.live.bodies" } as? CAShapeLayer)
        let fixedTarget = try XCTUnwrap(green.path)
        camera.setLiveFrame(try frame(at: 0))
        let levelPink = try XCTUnwrap(pink.path)
        camera.setLiveFrame(try frame(at: -.pi / 6))
        XCTAssertNotEqual(pink.path, levelPink)
        XCTAssertEqual(green.path, fixedTarget)
        camera.setLiveFrame(reference)
        XCTAssertEqual(pink.path, fixedTarget, "At matching camera roll, both frames must share the same coordinate system")
        camera.setReferenceHorizonAngle(-.pi / 6)
        XCTAssertEqual(pink.path, fixedTarget, "A reference change must never rotate live geometry")
        camera.setLiveFrame(nil)
        XCTAssertEqual(pink.path?.isEmpty, true)
    }

    func testHorizonUnknownIsNotZeroOrAligned() {
        XCTAssertNil(ReferenceHorizonPolicy.residual(reference: nil, live: 0))
        XCTAssertNil(ReferenceHorizonPolicy.residual(reference: 0, live: nil))
        XCTAssertNil(ReferenceHorizonPolicy.acceptedAngle(.nan, confidence: 1))
        XCTAssertNil(ReferenceHorizonPolicy.acceptedAngle(0, confidence: 0.2))
        XCTAssertNil(ReferenceHorizonPolicy.liveAngle(gravityX: 0.01, gravityY: -0.02))
        XCTAssertFalse(ReferenceHorizonPolicy.isAligned(nil))
        XCTAssertTrue(ReferenceHorizonPolicy.isAligned(0))
    }

    func testHorizonBothThirtyDegreeDirectionsConvergeWithPhysicalRoll() throws {
        // Fixed sensor samples: phone tilted right gives positive gravity.x;
        // UIKit's positive rotation turns the pink guide clockwise as well.
        for (gravityX, degrees): (Double, CGFloat) in [(-0.5, -30), (0.5, 30)] {
            let reference = degrees * .pi / 180
            let live = try XCTUnwrap(ReferenceHorizonPolicy.liveAngle(
                gravityX: gravityX, gravityY: -sqrt(0.75)
            ))
            XCTAssertEqual(live, reference, accuracy: 0.0001)
            XCTAssertEqual(try XCTUnwrap(ReferenceHorizonPolicy.residual(reference: reference, live: 0)), reference, accuracy: 0.0001)
            XCTAssertTrue(ReferenceHorizonPolicy.isAligned(ReferenceHorizonPolicy.residual(reference: reference, live: live)))
            XCTAssertFalse(ReferenceHorizonPolicy.isAligned(ReferenceHorizonPolicy.residual(reference: reference, live: -live)))
        }
        XCTAssertEqual(ReferenceHorizonPolicy.normalized(179 * .pi / 180), -.pi / 180, accuracy: 0.0001)
    }

    func testHorizonBlocksPrematureAlignmentAndReopensAfterRotation() {
        let state = AlignmentStateMachine()
        let result = HumanBoxAlignmentResult(scaleRatio: 1, score: 1, centerOffset: 0)
        _ = state.consume(result: result, at: 1, angleIsAligned: false)
        _ = state.consume(result: result, at: 2, angleIsAligned: false)
        XCTAssertEqual(state.phase, .acquiring)
        _ = state.consume(result: result, at: 3, angleIsAligned: true)
        _ = state.consume(result: result, at: 3.3, angleIsAligned: true)
        XCTAssertEqual(state.phase, .aligned)
        _ = state.consume(result: result, at: 3.4, angleIsAligned: false)
        XCTAssertEqual(state.phase, .acquiring)
    }

    @MainActor
    func testHorizonRotatesOnlyGreenPathsAndClearsUnknown() throws {
        let view = CameraRenderView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.layoutIfNeeded()
        let frame = HumanFrame(boundingBox: CGRect(x: 0.3, y: 0.2, width: 0.3, height: 0.5), imageSize: CGSize(width: 300, height: 400), framingMode: .upperBody, confidence: 1)
        view.setReferenceHuman(ReferenceHuman(frame: frame, foregroundMask: nil, foregroundMaskEdge: nil))
        view.setLiveFrame(frame)
        view.setReferenceHorizonAngle(0)
        let layers = (view.layer.sublayers ?? []) + view.subviews.flatMap { $0.layer.sublayers ?? [] }
        let green = try XCTUnwrap(layers.first { $0.name == "camera.reference.body" } as? CAShapeLayer)
        let pink = try XCTUnwrap(layers.first { $0.name == "camera.live.bodies" } as? CAShapeLayer)
        let originalGreen = try XCTUnwrap(green.path)
        let originalPink = try XCTUnwrap(pink.path)
        for angle: CGFloat in [-.pi / 6, .pi / 6] {
            view.setReferenceHorizonAngle(angle)
            XCTAssertNotEqual(green.path, originalGreen)
            XCTAssertEqual(pink.path, originalPink)
            XCTAssertEqual(try XCTUnwrap(green.path).boundingBoxOfPath.midX, originalGreen.boundingBoxOfPath.midX, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(green.path).boundingBoxOfPath.midY, originalGreen.boundingBoxOfPath.midY, accuracy: 0.001)
        }
        view.setReferenceHorizonAngle(nil)
        XCTAssertEqual(green.path?.isEmpty, true)
        XCTAssertEqual(pink.path, originalPink)
        view.setReferenceHorizonAngle(.pi / 6)
        view.setDetectionSettings(
            CameraDetectionSettings(faceDetectionEnabled: false, boxDetectionEnabled: true, aiZoomEnabled: false),
            facing: .front
        )
        XCTAssertEqual(green.path, originalGreen)
    }

    func testHorizonDetectorReturnsUnknownForEmptyImage() {
        XCTAssertNil(ReferenceHorizonDetector.detect(in: UIImage()))
    }

    func testHorizonConsensusRecoversTiltAndRejectsUnsupportedOrAmbiguousAngles() throws {
        for degrees: CGFloat in [-30, 0, 13, 30] {
            let target = degrees * .pi / 180
            let probes = [degrees - 5, degrees, degrees + 5].map { rotationDegrees in
                let rotation = rotationDegrees * .pi / 180
                return ReferenceHorizonProbe(rotation: rotation, observedAngle: target - rotation, confidence: 1)
            }
            XCTAssertEqual(try XCTUnwrap(ReferenceHorizonEstimator.consensus(probes)).angle, target, accuracy: 0.0001)
            XCTAssertNil(ReferenceHorizonEstimator.consensus(Array(probes.prefix(2))))
            XCTAssertNil(ReferenceHorizonEstimator.consensus(Array(repeating: probes[0], count: 4)))
        }
        let contradictory = (0..<6).map { index in
            let rotation = CGFloat(index) * .pi / 36
            let target: CGFloat = index < 3 ? .pi / 6 : -.pi / 6
            return ReferenceHorizonProbe(rotation: rotation, observedAngle: target - rotation, confidence: 1)
        }
        XCTAssertNil(ReferenceHorizonEstimator.consensus(contradictory))
        XCTAssertNil(ReferenceHorizonEstimator.consensus([]))
    }

    @MainActor
    func testHorizonPreviewUsesSameRotationAndHitTargetAsCamera() throws {
        let frame = HumanFrame(boundingBox: CGRect(x: 0.3, y: 0.2, width: 0.3, height: 0.5), imageSize: CGSize(width: 300, height: 400), framingMode: .upperBody, confidence: 1)
        let preview = ReferenceCandidateOverlayView(imageSize: frame.imageSize, candidates: [frame])
        preview.frame = CGRect(x: 0, y: 0, width: 300, height: 400)
        XCTAssertTrue(preview.candidatePath(at: 0).isEmpty)
        let camera = CameraRenderView(frame: preview.frame)
        camera.layoutIfNeeded()
        camera.setReferenceHuman(ReferenceHuman(frame: frame, foregroundMask: nil, foregroundMaskEdge: nil))
        let green = try XCTUnwrap(camera.layer.sublayers?.first { $0.name == "camera.reference.body" } as? CAShapeLayer)
        for angle: CGFloat in [-.pi / 6, 0, .pi / 6] {
            preview.horizonAngle = angle
            camera.setReferenceHorizonAngle(angle)
            XCTAssertEqual(preview.candidatePath(at: 0).cgPath, green.path)
            let pivot = CGPoint(x: 135, y: 180)
            let outsideOriginalButInsideRotated = CGPoint(x: pivot.x + 20 * cos(angle) + 90 * sin(angle), y: pivot.y + 20 * sin(angle) - 90 * cos(angle))
            XCTAssertEqual(preview.candidateIndex(at: outsideOriginalButInsideRotated), 0)
        }
        preview.horizonAngle = nil
        camera.setReferenceHorizonAngle(nil)
        XCTAssertTrue(preview.candidatePath(at: 0).isEmpty)
        XCTAssertEqual(green.path?.isEmpty, true)
    }

    @MainActor
    func testReferenceThumbnailDoesNotRequestFullImageAndReusesPreview() async {
        let store = ReferenceStore()
        let postID = UUID()
        let item = ReferenceItem(id: UUID().uuidString, source: .saved, displayName: "test", imageLocation: "social:\(postID.uuidString.lowercased())", isSaved: true, createdAt: Date(), analysisMode: .humanBoxes, sourcePostID: postID, sourceTemplateRevision: 1)
        var previews = 0
        var originals = 0
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
        store.socialReferenceThumbnailProvider = { _ in previews += 1; return image }
        store.socialReferenceImageProvider = { _, _ in originals += 1; return .failed }
        let first = await store.loadThumbnail(for: item)
        let second = await store.loadThumbnail(for: item)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertEqual(previews, 1)
        XCTAssertEqual(originals, 0)
    }

    @MainActor
    func testReferenceFullImageCoalescesSimultaneousSelections() async {
        let store = ReferenceStore()
        let postID = UUID()
        let item = ReferenceItem(id: UUID().uuidString, source: .saved, displayName: "test", imageLocation: "social:\(postID.uuidString.lowercased())", isSaved: true, createdAt: Date(), analysisMode: .humanBoxes, sourcePostID: postID, sourceTemplateRevision: 1)
        var calls = 0
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
        store.socialReferenceImageProvider = { _, _ in
            calls += 1
            try? await Task.sleep(nanoseconds: 30_000_000)
            return .image(image, templateRevision: 1)
        }
        async let first = store.loadImage(for: item, cacheForSelection: true)
        async let second = store.loadImage(for: item, cacheForSelection: true)
        _ = await (first, second)
        XCTAssertEqual(calls, 1)
        XCTAssertNotNil(store.image(for: item))
    }

    @MainActor
    func testCancelledReferenceSelectionCanRetryFailedImageLoad() async {
        let store = ReferenceStore()
        let postID = UUID()
        let item = ReferenceItem(id: UUID().uuidString, source: .saved, displayName: "test", imageLocation: "social:\(postID.uuidString.lowercased())", isSaved: true, createdAt: Date(), sourcePostID: postID)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
        var calls = 0
        var pending: CheckedContinuation<ReferenceImageLoadResult, Never>?
        store.socialReferenceImageProvider = { _, _ in
            calls += 1
            if calls == 1 {
                return await withCheckedContinuation { pending = $0 }
            }
            return .image(image, templateRevision: 1)
        }
        let selection = Task { await store.loadImage(for: item, cacheForSelection: true) }
        await waitUntil { pending != nil }
        selection.cancel()
        pending?.resume(returning: .failed)
        _ = await selection.value

        let retry = await store.loadImage(for: item, cacheForSelection: true)
        guard case .image = retry else { return XCTFail("Retry must start a new image load") }
        XCTAssertEqual(calls, 2)
        XCTAssertNotNil(store.image(for: item))
    }

    @MainActor
    func testReferenceLateImageCannotRepopulateCacheAfterAccountChanges() async {
        let store = ReferenceStore()
        store.updateSocialBookmarkSession(userID: UUID())
        let postID = UUID()
        let item = ReferenceItem(id: UUID().uuidString, source: .saved, displayName: "test", imageLocation: "social:\(postID.uuidString.lowercased())", isSaved: true, createdAt: Date(), analysisMode: .humanBoxes, sourcePostID: postID, sourceTemplateRevision: 1)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
        var started = false
        store.socialReferenceImageProvider = { _, _ in
            started = true
            await Task.detached { try? await Task.sleep(nanoseconds: 50_000_000) }.value
            return .image(image, templateRevision: 1)
        }
        let pending = Task { await store.loadImage(for: item, cacheForSelection: true) }
        await waitUntil { started }
        store.updateSocialBookmarkSession(userID: UUID())
        let result = await pending.value
        if case .failed = result {} else { XCTFail("Old account image must be discarded") }
        XCTAssertNil(store.image(for: item))
    }

    func testReferenceLoadingOverlayIsHiddenOnCameraPage() {
        XCTAssertTrue(FirstgramPage.showsReferenceLoadingOverlay(isOpeningReference: true, page: .home))
        XCTAssertFalse(FirstgramPage.showsReferenceLoadingOverlay(isOpeningReference: true, page: .camera))
        XCTAssertFalse(FirstgramPage.showsReferenceLoadingOverlay(isOpeningReference: false, page: .home))
    }

    @MainActor
    func testKitOpensRequestedPhotoBeforeRemainingDownloadsAndCancelsCleanly() async throws {
        let userID = UUID()
        let repository = SocialRepositoryStub(overviews: [userID: socialOverview(id: userID)])
        let social = SocialStore(repository: repository)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RemoteMediaURLProtocol.self]
        let loader = BoundedRemoteMediaLoader(allowedHost: "media.example", sessionConfiguration: configuration)
        let model = FirstgramModel(social: social, remoteMediaLoader: loader)
        let kitID = UUID()
        defer {
            model.cancelReferenceLoading()
            RemoteMediaURLProtocol.handler = nil
            try? FileManager.default.removeItem(at: ReferenceStore.kitReferencesDirectory().appendingPathComponent(kitID.uuidString.lowercased()))
        }
        let photos = try JSONDecoder().decode([KitPhotoAsset].self, from: Data("""
        [{"position":1,"fullURL":"https://media.example/1.jpg","pixelWidth":4,"pixelHeight":4},
         {"position":2,"fullURL":"https://media.example/2.jpg","pixelWidth":4,"pixelHeight":4},
         {"position":3,"fullURL":"https://media.example/3.jpg","pixelWidth":4,"pixelHeight":4}]
        """.utf8))
        await repository.setKitPhotos(photos)
        await repository.emit(session(userID: userID))
        await waitUntil { social.session?.userID == userID }
        let bytes = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }.jpegData(compressionQuality: 0.9))
        RemoteMediaURLProtocol.handler = { request in
            if request.url?.lastPathComponent != "2.jpg" { Thread.sleep(forTimeInterval: 0.2) }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/jpeg"])!, bytes)
        }
        let kit = KitListing(id: kitID, title: "test", description: nil, priceCoins: 1, locationNames: [], previewURL: nil, ownedThumbnailURL: nil, owned: true)
        let opened = await model.useKit(kit, initialPosition: 2)
        XCTAssertTrue(opened)
        XCTAssertEqual(model.page, .camera)
        XCTAssertEqual(model.kitSwitcher?.items.count, 1)
        XCTAssertTrue(model.kitSwitcher?.selectedID.hasSuffix("-2") == true)
        XCTAssertTrue(model.isLoadingKitRemainder)
        model.cancelReferenceLoading()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.kitSwitcher?.items.count, 1)
        XCTAssertFalse(model.isLoadingKitRemainder)
        XCTAssertNotNil(model.failedKit)
    }

    func testDetectionSettingsAndCountdownDurations() {
        XCTAssertEqual(SelfieCountdownDuration.allCases.map(\.seconds), [0, 3, 5, 10])
        XCTAssertFalse(CameraModePolicy.runsFeatureExtraction(
            facing: .front,
            analysisMode: .noAnalysis,
            boxDetectionEnabled: false
        ))
        XCTAssertTrue(CameraModePolicy.runsFeatureExtraction(
            facing: .front,
            analysisMode: .noAnalysis,
            boxDetectionEnabled: true
        ))
        XCTAssertTrue(CameraModePolicy.runsFeatureExtraction(
            facing: .rear,
            analysisMode: .humanBoxes,
            boxDetectionEnabled: true
        ), "Rear detection must remain active when AI zoom is independently disabled")
        XCTAssertTrue(CameraModePolicy.runsFeatureExtraction(
            facing: .rear,
            analysisMode: .humanBoxes,
            boxDetectionEnabled: false,
            aiZoomEnabled: true
        ), "AI zoom must keep person analysis active while its guide is hidden")
        XCTAssertFalse(CameraModePolicy.runsFeatureExtraction(
            facing: .rear,
            analysisMode: .humanBoxes,
            boxDetectionEnabled: false,
            aiZoomEnabled: false
        ))
    }

    func testReferenceFaceGuideMapsFitAndFillAndClears() {
        let face = HumanFaceFrame(boundingBox: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), imageSize: CGSize(width: 200, height: 100), confidence: 1)
        let viewport = CGRect(x: 0, y: 0, width: 100, height: 100)
        XCTAssertEqual(ReferenceFaceGuideGeometry.path(faces: [face], viewport: viewport, aspectFit: true).boundingBoxOfPath, CGRect(x: 25, y: 37.5, width: 50, height: 25))
        XCTAssertEqual(ReferenceFaceGuideGeometry.path(faces: [face], viewport: viewport, aspectFit: false).boundingBoxOfPath, CGRect(x: 0, y: 25, width: 100, height: 50))
        XCTAssertTrue(ReferenceFaceGuideGeometry.path(faces: [], viewport: viewport, aspectFit: false).isEmpty)
    }

    func testCameraDetectionSettingsRequirePersonBoxesWhileAIIsEnabled() {
        for mode in ManualReferenceGuidanceMode.allCases {
            for face in [false, true] {
                var settings = CameraDetectionSettings(faceDetectionEnabled: face, manualGuidanceMode: mode)
                settings.setAIZoomEnabled(true)
                XCTAssertTrue(settings.boxDetectionEnabled)
                XCTAssertTrue(settings.needsForegroundMask)
                settings.setManualGuidanceMode(.none)
                XCTAssertEqual(settings.manualGuidanceMode, mode, "AI disables manual selection")
                XCTAssertEqual(settings.faceDetectionEnabled, face)
                settings.setAIZoomEnabled(false)
                XCTAssertEqual(settings.manualGuidanceMode, .mask)
                XCTAssertFalse(settings.boxDetectionEnabled)
                XCTAssertEqual(settings.faceDetectionEnabled, face)
            }
        }
        for settings in [CameraDetectionSettings.frontDefault, .rearDefault] {
            XCTAssertFalse(settings.aiZoomEnabled)
            XCTAssertFalse(settings.faceDetectionEnabled)
            XCTAssertEqual(settings.manualGuidanceMode, .mask)
        }
    }

    func testReferenceLoadedWithoutMaskReloadsWhenMaskOrAIIsSelected() {
        var settings = CameraDetectionSettings(manualGuidanceMode: .box)
        let maskRequested = settings.needsForegroundMask
        XCTAssertFalse(maskRequested, "Box loads the reference without a mask")
        XCTAssertFalse(settings.requiresForegroundMaskReload(referenceMaskRequested: maskRequested))

        settings.setManualGuidanceMode(.mask)
        XCTAssertTrue(settings.requiresForegroundMaskReload(referenceMaskRequested: maskRequested))
        XCTAssertFalse(settings.requiresForegroundMaskReload(referenceMaskRequested: true))

        settings.setManualGuidanceMode(.none)
        XCTAssertFalse(settings.requiresForegroundMaskReload(referenceMaskRequested: maskRequested))
        settings.setAIZoomEnabled(true)
        XCTAssertTrue(settings.requiresForegroundMaskReload(referenceMaskRequested: maskRequested))

        // Returning to the camera resets to Mask after a Box or None session.
        var store = CameraDetectionSettingsStore()
        store.update(for: .rear) { $0.setManualGuidanceMode(.box) }
        store.reset()
        XCTAssertTrue(store.settings(for: .rear).requiresForegroundMaskReload(referenceMaskRequested: maskRequested))
    }

    func testCameraDetectionSettingsPersistPerFacingAndResetOnCameraEntry() {
        var settings = CameraDetectionSettingsStore()
        settings.update(for: .rear) { $0.setBoxDetectionEnabled(false) }
        settings.update(for: .rear) { $0.setFaceDetectionEnabled(true) }
        settings.update(for: .front) { $0.setAIZoomEnabled(true) }

        XCTAssertEqual(settings.settings(for: .rear), CameraDetectionSettings(
            faceDetectionEnabled: true, boxDetectionEnabled: false, aiZoomEnabled: false
        ))
        XCTAssertEqual(settings.settings(for: .front), CameraDetectionSettings(
            faceDetectionEnabled: false, manualGuidanceMode: .mask, aiZoomEnabled: true
        ))

        settings.reset()
        XCTAssertEqual(settings.settings(for: .rear), .rearDefault)
        XCTAssertEqual(settings.settings(for: .front), .frontDefault)
    }

    @MainActor
    func testFaceTargetsStayFixedWhenLivePeopleMoveOrDisappear() {
        let view = CameraRenderView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.layoutIfNeeded()
        view.setReferenceGuidanceVisible(true)
        view.setDetectionSettings(
            CameraDetectionSettings(faceDetectionEnabled: true, boxDetectionEnabled: false, aiZoomEnabled: false),
            facing: .front
        )
        let faces = [0.1, 0.6].map { x in
            HumanFaceFrame(boundingBox: CGRect(x: x, y: 0.2, width: 0.2, height: 0.2), imageSize: CGSize(width: 300, height: 400), confidence: 1)
        }
        view.setReferenceFaceBoxes(faces)
        let layer = view.layer.sublayers?.first { $0.name == "camera.reference.faces" } as? CAShapeLayer
        XCTAssertNotNil(layer)
        let original = layer?.path
        for x in [0.0, 0.7] {
            view.setLiveFrames([HumanFrame(boundingBox: CGRect(x: x, y: 0.1, width: 0.2, height: 0.5), imageSize: CGSize(width: 300, height: 400), framingMode: .upperBody, confidence: 1)])
            XCTAssertEqual(layer?.path, original)
        }
        view.setLiveFrames([])
        XCTAssertEqual(layer?.path, original)
        XCTAssertEqual(layer?.opacity, 1)
        for name in ["camera.live.bodies", "camera.reference.body", "camera.manual.bodies"] {
            let layers = (view.layer.sublayers ?? []) + view.subviews.flatMap { $0.layer.sublayers ?? [] }
            XCTAssertEqual(layers.first { $0.name == name }?.opacity, 0)
        }
        view.setReferenceFaceBoxes([])
        XCTAssertEqual(layer?.path?.isEmpty, true)
        view.setDetectionSettings(.frontDefault, facing: .front)
        view.setReferenceGuidanceVisible(false)
        XCTAssertEqual(layer?.opacity, 0)
    }

    @MainActor
    func testPersonAndReferenceFaceOverlaysToggleIndependently() throws {
        let view = CameraRenderView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.layoutIfNeeded()
        view.setReferenceGuidanceVisible(true)
        let reference = HumanFrame(
            boundingBox: CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.8),
            imageSize: CGSize(width: 300, height: 400),
            framingMode: .upperBody,
            confidence: 1
        )
        let face = HumanFaceFrame(
            boundingBox: CGRect(x: 0.35, y: 0.15, width: 0.3, height: 0.2),
            imageSize: CGSize(width: 300, height: 400),
            confidence: 1
        )
        view.setReferenceHuman(ReferenceHuman(
            frame: reference,
            foregroundMask: nil,
            foregroundMaskEdge: nil
        ))
        view.setReferenceFaceBoxes([face])
        view.setDetectionSettings(
            CameraDetectionSettings(faceDetectionEnabled: true, manualGuidanceMode: .none),
            facing: .rear
        )

        let layers = (view.layer.sublayers ?? []) + view.subviews.flatMap { $0.layer.sublayers ?? [] }
        let personLayer = try XCTUnwrap(layers.first { $0.name == "camera.reference.body" } as? CAShapeLayer)
        let faceLayer = try XCTUnwrap(layers.first { $0.name == "camera.reference.faces" } as? CAShapeLayer)
        XCTAssertEqual(personLayer.opacity, 0)
        XCTAssertEqual(faceLayer.opacity, 1)

        view.setDetectionSettings(
            CameraDetectionSettings(faceDetectionEnabled: false, boxDetectionEnabled: true, aiZoomEnabled: true),
            facing: .rear
        )
        XCTAssertEqual(personLayer.opacity, 1)
        XCTAssertEqual(faceLayer.opacity, 0)
    }

    func testMultiHumanMatchingDoesNotReuseLivePerson() {
        let refs = [
            CGRect(x: 0.1, y: 0.2, width: 0.2, height: 0.4),
            CGRect(x: 0.7, y: 0.2, width: 0.2, height: 0.4)
        ]
        let live = [CGRect(x: 0.1, y: 0.2, width: 0.2, height: 0.4)]
        let matches = HumanBoxMultiMatchPolicy.match(reference: refs, live: live)
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(Set(matches.map(\.liveIndex)).count, matches.count)
    }

    func testRecommendationRPCFallsBackOnlyWhenNewServerFunctionIsMissing() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RemoteMediaURLProtocol.self]
        let urlSession = URLSession(configuration: configuration)
        defer { urlSession.invalidateAndCancel(); RemoteMediaURLProtocol.handler = nil }
        let client = SupabaseClient(
            supabaseURL: URL(string: "https://recommendation-compatibility.invalid")!,
            supabaseKey: "test-key",
            options: .init(global: .init(session: urlSession))
        )
        let repository = SupabaseSocialRepository(client: client)
        var paths: [String] = []
        RemoteMediaURLProtocol.handler = { request in
            let path = request.url!.lastPathComponent
            paths.append(path)
            let legacy = path == "bookmark_recommendation_feed"
            let body = legacy ? "[]" : "{\"code\":\"PGRST202\",\"message\":\"Function missing\",\"details\":null,\"hint\":null}"
            return (HTTPURLResponse(url: request.url!, statusCode: legacy ? 200 : 404, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
        }
        _ = try await repository.fetchBookmarkRecommendations(cursor: nil)
        _ = try await repository.fetchBookmarkRecommendations(cursor: nil)
        try await repository.recordFeedSeen(postIDs: [UUID()])
        try await repository.recordFeedSeen(postIDs: [UUID()])
        XCTAssertEqual(paths, ["bookmark_recommendation_feed_v2", "bookmark_recommendation_feed", "bookmark_recommendation_feed", "record_feed_seen"])
    }

    func testRecommendationPermissionFailureDoesNotFallBack() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RemoteMediaURLProtocol.self]
        let urlSession = URLSession(configuration: configuration)
        defer { urlSession.invalidateAndCancel(); RemoteMediaURLProtocol.handler = nil }
        let client = SupabaseClient(
            supabaseURL: URL(string: "https://recommendation-permission.invalid")!, supabaseKey: "test-key",
            options: .init(global: .init(session: urlSession))
        )
        var paths: [String] = []
        RemoteMediaURLProtocol.handler = { request in
            paths.append(request.url!.lastPathComponent)
            return (HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!,
                Data("{\"code\":\"42501\",\"message\":\"Permission denied\",\"details\":null,\"hint\":null}".utf8))
        }
        do {
            _ = try await SupabaseSocialRepository(client: client).fetchBookmarkRecommendations(cursor: nil)
            XCTFail("Permission errors must be propagated")
        } catch {
            XCTAssertEqual((error as? PostgrestError)?.code, "42501")
        }
        XCTAssertEqual(paths, ["bookmark_recommendation_feed_v2"])
    }

    func testPostRetrySkipsAlreadyUploadedFilesWithoutRequiringSession() async throws {
        let configuration = try XCTUnwrap(SocialConfiguration(
            rawURL: "https://upload-retry.invalid", publishableKey: "test-key"
        ))
        let repository = SupabaseSocialRepository(client: configuration.makeClient())
        let recorder = UploadProgressRecorder()
        let progress = PostUploadProgress(totalBytes: 100, report: { await recorder.append($0) })
        // An empty ticket is valid after the server has accepted both objects.
        // This must neither require auth/network nor fail before publish-post.
        try await repository.upload(Data(count: 75), target: nil, progress: progress, kind: "full")
        try await repository.upload(Data(count: 25), target: nil, progress: progress, kind: "thumbnail")
        let values = await recorder.values
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(try XCTUnwrap(values.first), 0.7125, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(values.last), 0.95, accuracy: 0.001)
    }

    func testPostUploadProgressWeightsBytesAndIgnoresOutOfOrderCallbacks() async {
        let recorder = UploadProgressRecorder()
        let progress = PostUploadProgress(totalBytes: 100, report: { await recorder.append($0) })
        await progress.update(kind: "full", sent: 50)
        await progress.update(kind: "full", sent: 20)
        await progress.update(kind: "thumbnail", sent: 25)
        await progress.update(kind: "full", sent: 75)
        let values = await recorder.values
        XCTAssertEqual(values.count, 4)
        XCTAssertEqual(values[0], 0.475, accuracy: 0.001)
        XCTAssertEqual(values[1], values[0])
        XCTAssertEqual(values[2], 0.7125, accuracy: 0.001)
        XCTAssertEqual(values[3], 0.95, accuracy: 0.001)
    }

    func testFirstgramPageSwipeMovesOnlyToAdjacentPageWithoutWrapping() {
        XCTAssertNil(FirstgramPage.camera.adjacentPage(forHorizontalDirection: 1))
        XCTAssertEqual(
            FirstgramPage.camera.adjacentPage(forHorizontalDirection: -1),
            .home
        )
        XCTAssertEqual(
            FirstgramPage.home.adjacentPage(forHorizontalDirection: 1),
            .camera
        )
        XCTAssertEqual(
            FirstgramPage.home.adjacentPage(forHorizontalDirection: -1),
            .publish
        )
        XCTAssertEqual(
            FirstgramPage.publish.adjacentPage(forHorizontalDirection: -1),
            .flower
        )
        XCTAssertEqual(
            FirstgramPage.flower.adjacentPage(forHorizontalDirection: -1),
            .profile
        )
        XCTAssertEqual(
            FirstgramPage.profile.adjacentPage(forHorizontalDirection: 1),
            .flower
        )
        XCTAssertNil(FirstgramPage.profile.adjacentPage(forHorizontalDirection: -1))
        XCTAssertNil(FirstgramPage.home.adjacentPage(forHorizontalDirection: 0))
    }

    func testMapLocationSheetReopensLatestLocationAtHalfHeight() {
        func location(_ name: String) -> LocationSummary {
            .init(id: UUID(), stableKey: nil, kind: "mapkit", name: name,
                  latitude: 25, longitude: 121, mapKitIdentifier: nil,
                  publishedPostCount: 0)
        }
        let first = location("First")
        let second = location("Second")
        let third = location("Third")
        var sheet = MapLocationSheetState()

        sheet.select(first)
        let firstPresentationID = sheet.active?.id
        XCTAssertEqual(sheet.active?.location.id, first.id)
        sheet.detent = .large

        sheet.select(second)
        sheet.select(third)
        XCTAssertNil(sheet.active)
        XCTAssertEqual(sheet.pendingLocation?.id, third.id)

        XCTAssertTrue(sheet.didDismiss())
        XCTAssertEqual(sheet.active?.location.id, third.id)
        XCTAssertNotEqual(sheet.active?.id, firstPresentationID)
        XCTAssertEqual(sheet.detent, MapLocationSheetState.collapsedDetent)

        sheet.active = nil // The user dragged the new sheet closed.
        XCTAssertFalse(sheet.didDismiss())
        XCTAssertNil(sheet.active)
        XCTAssertNil(sheet.pendingLocation)
    }

    func testLegalDocumentURLsMapEnglishAndTraditionalChinese() {
        XCTAssertEqual(
            FirstgramLegalDocument.url(page: .privacy, preferredLocalization: "en").absoluteString,
            "https://sophieyu04.github.io/firstgram-public-docs/PRIVACY_POLICY_EN.html"
        )
        XCTAssertEqual(
            FirstgramLegalDocument.url(page: .terms, preferredLocalization: "zh-Hant").absoluteString,
            "https://sophieyu04.github.io/firstgram-public-docs/TERMS_OF_SERVICE_ZH_TW.html"
        )
        XCTAssertEqual(
            FirstgramLegalDocument.url(page: .support, preferredLocalization: "zh-TW").absoluteString,
            "https://sophieyu04.github.io/firstgram-public-docs/SUPPORT_ZH_TW.html"
        )
    }

    func testLegalDocumentURLsFallBackToEnglishForUnknownLocalization() {
        XCTAssertEqual(
            FirstgramLegalDocument.url(page: .support, preferredLocalization: "fr").absoluteString,
            "https://sophieyu04.github.io/firstgram-public-docs/SUPPORT_EN.html"
        )
        XCTAssertEqual(
            FirstgramLegalDocument.url(page: .privacy, preferredLocalization: nil).absoluteString,
            "https://sophieyu04.github.io/firstgram-public-docs/PRIVACY_POLICY_EN.html"
        )
    }

    func testMapCoverPreviewBlursOnlyUnownedViewers() {
        XCTAssertEqual(KitPreviewProtection.blurRadius(owned: false), 12)
        XCTAssertEqual(KitPreviewProtection.blurRadius(owned: true), 0)
    }

    @MainActor
    func testSocialStoreKeepsNewestMapViewportResult() async {
        let older = LocationSummary(
            id: UUID(),
            stableKey: "older",
            kind: "mapkit",
            name: "Older",
            latitude: 1,
            longitude: 1,
            mapKitIdentifier: "older",
            publishedPostCount: 0
        )
        let newer = LocationSummary(
            id: UUID(),
            stableKey: "newer",
            kind: "mapkit",
            name: "Newer",
            latitude: 2,
            longitude: 2,
            mapKitIdentifier: "newer",
            publishedPostCount: 0
        )
        let repository = SocialRepositoryStub(
            overviews: [:],
            locationsByMinLatitude: [1: [older], 2: [newer]],
            locationDelayNanosecondsByMinLatitude: [1: 50_000_000]
        )
        let store = SocialStore(repository: repository)

        let olderLoad = Task {
            await store.loadLocations(
                minLatitude: 1,
                minLongitude: 1,
                maxLatitude: 1,
                maxLongitude: 1
            )
        }
        try? await Task.sleep(for: .milliseconds(5))
        await store.loadLocations(
            minLatitude: 2,
            minLongitude: 2,
            maxLatitude: 2,
            maxLongitude: 2
        )
        await olderLoad.value

        XCTAssertEqual(store.locations, [newer])
    }

    @MainActor
    func testSocialStoreKeepsKitPreviewWhenLocationPostsFail() async {
        let locationID = UUID()
        let photo = KitMapPhoto(
            id: "kit-photo",
            kitID: UUID(),
            position: 2,
            locationID: locationID,
            locationName: "Paris Opéra House",
            latitude: 48.8719968,
            longitude: 2.3317373,
            title: "Paris",
            priceCoins: 30,
            locationNames: ["Paris Opéra House"],
            publishedAt: Date(),
            previewURL: URL(string: "https://preview.example/preview.jpg"),
            ownedThumbnailURL: nil,
            ownedFullURL: nil,
            owned: false
        )
        let repository = SocialRepositoryStub(
            overviews: [:],
            locationPostFailures: [locationID],
            kitMapPhotosByLocationID: [locationID: [photo]]
        )
        let store = SocialStore(repository: repository)

        await store.loadLocationMedia(locationID: locationID)

        XCTAssertTrue(store.locationPosts.isEmpty)
        XCTAssertEqual(store.locationKitPhotos, [photo])
    }

    @MainActor
    func testHomeFeedAppendsAllPagesAndStopsAtEnd() async throws {
        let posts = try (0..<29).map { _ in try socialPost() }
        let repository = SocialRepositoryStub(overviews: [:], explorePosts: posts, explorePageSize: 12)
        let store = SocialStore(repository: repository)
        await store.loadExplore(reset: true)
        XCTAssertEqual(store.feedPosts.map(\.id), Array(posts.prefix(12)).map(\.id))
        XCTAssertTrue(store.shouldPrefetchExplore(after: posts[11].id))
        await store.loadExplore()
        XCTAssertEqual(store.feedPosts.map(\.id), Array(posts.prefix(24)).map(\.id))
        XCTAssertTrue(store.shouldPrefetchExplore(after: posts[23].id))
        await store.loadExplore()
        XCTAssertEqual(store.feedPosts.map(\.id), posts.map(\.id))
        XCTAssertFalse(store.shouldPrefetchExplore(after: posts[28].id))
        await store.loadExplore()
        let requests = await repository.exploreRequestIDs()
        XCTAssertEqual(requests.count, 3)
        XCTAssertNil(requests[0])
        XCTAssertEqual(requests[1], posts[11].id)
        XCTAssertEqual(requests[2], posts[23].id)
        await store.loadExplore(reset: true)
        XCTAssertEqual(store.feedPosts.map(\.id), Array(posts.prefix(12)).map(\.id))
    }

    @MainActor
    func testHomeFeedRefreshReplacesOnlyFirstPage() async throws {
        let posts = try (0..<29).map { _ in try socialPost() }
        let repository = SocialRepositoryStub(overviews: [:], explorePosts: posts, explorePageSize: 12)
        let store = SocialStore(repository: repository)
        await store.loadExplore(reset: true)
        await store.loadExplore()
        await store.loadExplore()
        let refreshed = Array(posts.reversed().dropLast())
        await repository.setExplorePosts(refreshed)
        await store.loadExplore(reset: true)
        XCTAssertEqual(store.feedPosts.map(\.id), Array(refreshed.prefix(12)).map(\.id))
        XCTAssertTrue(store.shouldPrefetchExplore(after: refreshed[11].id))
    }

    @MainActor
    func testHomeFeedFailedRefreshKeepsWholeSnapshotAndCanRetry() async throws {
        let posts = try (0..<29).map { _ in try socialPost() }
        let repository = SocialRepositoryStub(overviews: [:], explorePosts: posts, explorePageSize: 12)
        let store = SocialStore(repository: repository)
        await store.loadExplore(reset: true)
        await store.loadExplore()
        let refreshed = Array(posts.reversed())
        await repository.setExplorePosts(refreshed, failingAfter: nil)
        await repository.failNextExploreRequest()
        await store.loadExplore(reset: true)
        XCTAssertEqual(store.feedPosts.map(\.id), Array(posts.prefix(24)).map(\.id))
        XCTAssertFalse(store.isLoading)
        await repository.setExplorePosts(refreshed)
        await store.loadExplore(reset: true)
        XCTAssertEqual(store.feedPosts.map(\.id), Array(refreshed.prefix(12)).map(\.id))
        await store.loadExplore()
        XCTAssertEqual(store.feedPosts.map(\.id), Array(refreshed.prefix(24)).map(\.id))
    }

    @MainActor
    func testHomeFeedRefreshAwaitsSeenAndRejectsDuplicateOrStaleExposure() async throws {
        let userID = UUID()
        let post = try socialPost()
        let repository = SocialRepositoryStub(overviews: [userID: socialOverview(id: userID)], explorePosts: [post])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.profileOverview(userID: userID) != nil && !store.isLoading }
        await store.loadExplore(reset: true)
        let generation = store.feedGeneration
        store.recordFeedSeen(postID: post.id, generation: generation)
        store.recordFeedSeen(postID: post.id, generation: generation)
        await store.loadExplore(reset: true)
        let first = await repository.seenReports()
        XCTAssertEqual(first, [[post.id]])
        let counts = await repository.seenCountsAtExploreRequest()
        XCTAssertEqual(counts.last, 1)
        store.recordFeedSeen(postID: post.id, generation: generation)
        await store.loadExplore(reset: true)
        let stale = await repository.seenReports()
        XCTAssertEqual(stale.count, 1)
        store.recordFeedSeen(postID: post.id, generation: store.feedGeneration)
        await store.loadExplore(reset: true)
        let next = await repository.seenReports()
        XCTAssertEqual(next.count, 2)
    }

    func testFeedExposureRequiresHalfOfTileOnScreen() {
        let viewport = CGRect(x: 0, y: 0, width: 100, height: 100)
        XCTAssertFalse(FeedExposurePolicy.isVisible(frame: CGRect(x: 0, y: 51, width: 100, height: 100), viewport: viewport))
        XCTAssertTrue(FeedExposurePolicy.isVisible(frame: CGRect(x: 0, y: 50, width: 100, height: 100), viewport: viewport))
        XCTAssertFalse(FeedExposurePolicy.isVisible(frame: .zero, viewport: viewport))
        XCTAssertFalse(FeedExposurePolicy.isVisible(frame: CGRect(x: 200, y: 0, width: 100, height: 100), viewport: viewport))
    }

    @MainActor
    func testSocialStoreRemovesPostOnlyAfterDeleteSucceeds() async throws {
        let authorID = UUID()
        let locationID = UUID()
        let post = try socialPost(authorID: authorID)
        let repository = SocialRepositoryStub(
            overviews: [authorID: socialOverview(id: authorID)],
            locationPostsByLocationID: [locationID: [post]],
            explorePosts: [post],
            profilePostsByUser: [authorID: [post]]
        )
        let store = SocialStore(repository: repository)

        await store.loadExplore(reset: true)
        await store.loadProfile(userID: authorID)
        await store.loadLocationMedia(locationID: locationID)

        XCTAssertEqual(store.explorePosts.map(\.id), [post.id])
        XCTAssertEqual(store.profilePosts(userID: authorID).map(\.id), [post.id])
        XCTAssertEqual(store.locationPosts.map(\.id), [post.id])

        let deleted = await store.deletePost(post)
        let deletedPostIDs = await repository.deletedPostIDs()

        XCTAssertTrue(deleted)
        XCTAssertTrue(store.explorePosts.isEmpty)
        XCTAssertTrue(store.profilePosts(userID: authorID).isEmpty)
        XCTAssertTrue(store.locationPosts.isEmpty)
        XCTAssertEqual(deletedPostIDs, [post.id])
    }

    @MainActor
    func testSocialStoreKeepsPostWhenDeleteFails() async throws {
        let authorID = UUID()
        let locationID = UUID()
        let post = try socialPost(authorID: authorID)
        let repository = SocialRepositoryStub(
            overviews: [authorID: socialOverview(id: authorID)],
            locationPostsByLocationID: [locationID: [post]],
            explorePosts: [post],
            profilePostsByUser: [authorID: [post]],
            deletePostFailure: true
        )
        let store = SocialStore(repository: repository)

        await store.loadExplore(reset: true)
        await store.loadProfile(userID: authorID)
        await store.loadLocationMedia(locationID: locationID)

        let deleted = await store.deletePost(post)
        let deletedPostIDs = await repository.deletedPostIDs()

        XCTAssertFalse(deleted)
        XCTAssertEqual(store.explorePosts.map(\.id), [post.id])
        XCTAssertEqual(store.profilePosts(userID: authorID).map(\.id), [post.id])
        XCTAssertEqual(store.locationPosts.map(\.id), [post.id])
        XCTAssertEqual(deletedPostIDs, [post.id])
    }

    @MainActor
    func testProfileUsesSixtySecondCacheAndLoadsAdditionalPage() async throws {
        let authorID = UUID()
        let posts = try (0..<25).map { _ in try socialPost(authorID: authorID) }
            .sorted { $0.id.uuidString > $1.id.uuidString }
        let repository = SocialRepositoryStub(
            overviews: [authorID: socialOverview(id: authorID)],
            profilePostsByUser: [authorID: posts]
        )
        let store = SocialStore(repository: repository)
        await store.loadProfile(userID: authorID)
        await store.loadProfile(userID: authorID)
        XCTAssertEqual(store.profilePosts(userID: authorID).count, 12)
        let initialFetches = await repository.profilePostFetchCount()
        XCTAssertEqual(initialFetches, 1)
        await store.loadMoreProfilePosts(userID: authorID)
        XCTAssertEqual(store.profilePosts(userID: authorID).count, 24)
        await store.loadProfile(userID: authorID, force: true)
        let fetchesAfterForce = await repository.profilePostFetchCount()
        XCTAssertEqual(fetchesAfterForce, 3)
    }

    func testMapAndProfileMediaGridUsesFourByFiveTiles() {
        XCTAssertEqual(
            SocialMediaGridLayout.tileAspectRatio,
            0.8,
            accuracy: 0.0001
        )
    }

    func testKitPurchasePolicyOpensFcoinStoreOnlyForInsufficientBalance() {
        let kit = KitListing(
            id: UUID(),
            title: "Kit",
            description: nil,
            priceCoins: 30,
            locationNames: [],
            previewURL: nil,
            ownedThumbnailURL: nil,
            owned: false
        )

        XCTAssertEqual(
            KitPurchasePolicy.action(
                for: kit,
                balance: 30,
                isCommerceAvailable: true,
                fcoinPurchasePresentationEnabled: true,
                kitSpendingEnabled: true,
                openRefundDebt: 0,
                activeKitCommand: nil,
                isBusy: false
            ),
            .confirm
        )
        XCTAssertEqual(
            KitPurchasePolicy.action(
                for: kit,
                balance: 29,
                isCommerceAvailable: true,
                fcoinPurchasePresentationEnabled: true,
                kitSpendingEnabled: true,
                openRefundDebt: 0,
                activeKitCommand: nil,
                isBusy: false
            ),
            .openFcoinStore
        )
        XCTAssertEqual(
            KitPurchasePolicy.action(
                for: kit,
                balance: 29,
                isCommerceAvailable: true,
                fcoinPurchasePresentationEnabled: true,
                kitSpendingEnabled: true,
                openRefundDebt: 1,
                activeKitCommand: nil,
                isBusy: false
            ),
            .unavailable
        )
        XCTAssertEqual(
            KitPurchasePolicy.action(
                for: kit,
                balance: 29,
                isCommerceAvailable: false,
                fcoinPurchasePresentationEnabled: true,
                kitSpendingEnabled: true,
                openRefundDebt: 0,
                activeKitCommand: nil,
                isBusy: false
            ),
            .unavailable
        )
    }

    func testCreatorKitMediaKeepsEveryPreviewTinyAndThumbnailsClear() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 800))
        let image = renderer.image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        }

        let cover = try SocialMediaProcessor.creatorKitMedia(from: image, isCover: true)
        let interior = try SocialMediaProcessor.creatorKitMedia(from: image, isCover: false)
        let coverPreview = try XCTUnwrap(UIImage(data: cover.previewJPEG))
        let coverThumbnail = try XCTUnwrap(UIImage(data: cover.thumbnailJPEG))
        let interiorPreview = try XCTUnwrap(UIImage(data: interior.previewJPEG))
        let interiorThumbnail = try XCTUnwrap(UIImage(data: interior.thumbnailJPEG))

        XCTAssertLessThanOrEqual(max(coverPreview.size.width, coverPreview.size.height), 24)
        XCTAssertLessThanOrEqual(max(interiorPreview.size.width, interiorPreview.size.height), 24)
        XCTAssertLessThanOrEqual(max(coverThumbnail.size.width, coverThumbnail.size.height), 640)
        XCTAssertGreaterThan(max(coverThumbnail.size.width, coverThumbnail.size.height), 24)
        XCTAssertGreaterThan(max(interiorThumbnail.size.width, interiorThumbnail.size.height), 24)
        XCTAssertNotEqual(interior.previewJPEG, interior.thumbnailJPEG)
    }

    func testOnlyDurableModerationOutcomesReleaseLocalDraft() {
        XCTAssertFalse(PostStatus.pending.releasesLocalDraft)
        XCTAssertTrue(PostStatus.published.releasesLocalDraft)
        XCTAssertTrue(PostStatus.rejected.releasesLocalDraft)
        XCTAssertFalse(PostStatus.failed.releasesLocalDraft)
        XCTAssertTrue(PostStatus.deleted.releasesLocalDraft)
    }

    func testComplianceStateOnlyPromptsForExplicitlyUnconfirmedAge() {
        let eligible = CompliancePreferences(
            age13OrOver: true,
            ageConfirmedAt: Date(),
            moderationConsent: false,
            moderationConsentUpdatedAt: nil
        )
        let state = ComplianceState.loaded(eligible)

        XCTAssertTrue(state.hasConfirmedAge)
        XCTAssertFalse(state.needsAgeConfirmation)
        XCTAssertTrue(state.needsConsent)
        XCTAssertFalse(state.isModerationEligible)
        XCTAssertFalse(ComplianceState.unavailable.needsAgeConfirmation)
        XCTAssertFalse(ComplianceState.unavailable.needsConsent)
    }

    func testCreatorKitImportPolicyCommitsOnlyCompleteBatchesWithinSixSlots() {
        XCTAssertEqual(
            CreatorKitImportPolicy.commitCount(
                selectedCount: 4,
                preparedCount: 4,
                existingCount: 2,
                maximum: 6
            ),
            4
        )
        XCTAssertEqual(
            CreatorKitImportPolicy.commitCount(
                selectedCount: 8,
                preparedCount: 8,
                existingCount: 0,
                maximum: 6
            ),
            6
        )
        XCTAssertNil(
            CreatorKitImportPolicy.commitCount(
                selectedCount: 4,
                preparedCount: 3,
                existingCount: 0,
                maximum: 6
            )
        )
        XCTAssertNil(
            CreatorKitImportPolicy.commitCount(
                selectedCount: 1,
                preparedCount: 1,
                existingCount: 6,
                maximum: 6
            )
        )
    }

    func testPostCaptionPolicyCountsAndTruncatesUnicodeScalars() {
        let count159 = String(repeating: "a", count: 159)
        let count160 = String(repeating: "a", count: 160)
        let count200 = String(repeating: "a", count: 200)
        let count201 = count200 + "b"

        XCTAssertEqual(PostCaptionPolicy.count(count159), 159)
        XCTAssertEqual(PostCaptionPolicy.count(count160), 160)
        XCTAssertEqual(PostCaptionPolicy.count(count200), 200)
        XCTAssertEqual(PostCaptionPolicy.count(PostCaptionPolicy.limited(count201)), 200)
        XCTAssertEqual(PostCaptionPolicy.limited(count201), count200)
    }

    func testPhotoImportPipelineCreatesDownsampledDraftAssets() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 4000, height: 2000))
        let image = renderer.image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4000, height: 2000))
        }
        let source = try XCTUnwrap(image.jpegData(compressionQuality: 1))

        let prepared = try await PhotoImportPipeline.prepare(source)

        XCTAssertLessThanOrEqual(max(prepared.pixelWidth, prepared.pixelHeight), 4096)
        XCTAssertFalse(prepared.fullJPEG.isEmpty)
        XCTAssertFalse(prepared.thumbnailJPEG.isEmpty)
        XCTAssertLessThanOrEqual(prepared.fullJPEG.count, 8_000_000)
        XCTAssertLessThanOrEqual(prepared.thumbnailJPEG.count, 80_000)
        let thumbnail = try XCTUnwrap(UIImage(data: prepared.thumbnailJPEG))
        XCTAssertLessThanOrEqual(max(thumbnail.size.width, thumbnail.size.height), 640)
        XCTAssertEqual(prepared.draft().fullJPEG, prepared.fullJPEG)
        XCTAssertEqual(prepared.draft().thumbnailJPEG, prepared.thumbnailJPEG)
        XCTAssertNil(prepared.sourceCoordinate)
    }

    func testPostImageCompressionBoundsDetailedLandscapeAndLowLightPortrait() throws {
        let cases: [(CGSize, UIColor)] = [
            (CGSize(width: 3200, height: 1800), .systemPink),
            (CGSize(width: 1600, height: 2400), UIColor(white: 0.04, alpha: 1)),
        ]
        for (size, background) in cases {
            let image = UIGraphicsImageRenderer(size: size).image { context in
                background.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                for offset in stride(from: 0, through: Int(size.width), by: 24) {
                    UIColor(
                        red: CGFloat(offset % 251) / 250,
                        green: CGFloat((offset * 3) % 251) / 250,
                        blue: CGFloat((offset * 7) % 251) / 250,
                        alpha: 1
                    ).setStroke()
                    context.cgContext.move(to: CGPoint(x: CGFloat(offset), y: 0))
                    context.cgContext.addLine(
                        to: CGPoint(x: size.width - CGFloat(offset), y: size.height)
                    )
                    context.cgContext.strokePath()
                }
            }
            let draft = try SocialMediaProcessor.draft(from: image, location: nil)
            let thumbnail = try XCTUnwrap(UIImage(data: draft.thumbnailJPEG))
            XCTAssertLessThanOrEqual(draft.fullJPEG.count, 8_000_000)
            XCTAssertLessThanOrEqual(draft.thumbnailJPEG.count, 80_000)
            XCTAssertLessThanOrEqual(max(draft.pixelWidth, draft.pixelHeight), 4096)
            XCTAssertLessThanOrEqual(max(thumbnail.size.width, thumbnail.size.height), 640)
            XCTAssertEqual(draft.pixelWidth > draft.pixelHeight, size.width > size.height)
            XCTAssertLessThanOrEqual(draft.recommendationTags.count, 8)
            XCTAssertTrue(Set(draft.recommendationTags).isSubset(of: RecommendationTagger.catalog))
        }
    }

    func testPhotoImportPipelineReadsGPSAndStripsItFromPreparedJPEG() async throws {
        let source = try gpsJPEG(latitude: 35.681236, longitude: 139.767125)

        let extracted = try XCTUnwrap(PhotoImportPipeline.sourceCoordinate(from: source))
        XCTAssertEqual(extracted.latitude, 35.681236, accuracy: 0.000_001)
        XCTAssertEqual(extracted.longitude, 139.767125, accuracy: 0.000_001)

        let prepared = try await PhotoImportPipeline.prepare(source)
        let preparedCoordinate = try XCTUnwrap(prepared.sourceCoordinate)
        XCTAssertEqual(preparedCoordinate.latitude, 35.681236, accuracy: 0.000_001)
        XCTAssertEqual(preparedCoordinate.longitude, 139.767125, accuracy: 0.000_001)
        XCTAssertFalse(containsGPSMetadata(prepared.fullJPEG))
        XCTAssertFalse(containsGPSMetadata(prepared.thumbnailJPEG))
    }

    func testPhotoImportPipelineAppliesSouthernAndWesternGPSReferences() throws {
        let source = try gpsJPEG(latitude: -33.8688, longitude: -151.2093)

        let extracted = try XCTUnwrap(PhotoImportPipeline.sourceCoordinate(from: source))
        XCTAssertEqual(extracted.latitude, -33.8688, accuracy: 0.000_001)
        XCTAssertEqual(extracted.longitude, -151.2093, accuracy: 0.000_001)
    }

    func testPhotoImportPipelineRejectsNonImageData() async throws {
        do {
            _ = try await PhotoImportPipeline.prepare(Data("not an image".utf8))
            XCTFail("invalid data should fail")
        } catch PhotoImportPipeline.ImportError.invalidImage {
            // Expected failure.
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testCameraCaptureLocationPolicyClassifiesPreciseCoarseAndReducedAccuracy() throws {
        let captureDate = Date(timeIntervalSince1970: 10_000)
        let precise = CameraCaptureLocationSample(
            location: makeLocation(
                accuracy: 100,
                timestamp: captureDate.addingTimeInterval(-60)
            ),
            isFullAccuracy: true
        )
        let coarse = CameraCaptureLocationSample(
            location: makeLocation(accuracy: 100.01, timestamp: captureDate),
            isFullAccuracy: true
        )
        let reducedAccuracy = CameraCaptureLocationSample(
            location: makeLocation(accuracy: 10, timestamp: captureDate),
            isFullAccuracy: false
        )

        XCTAssertTrue(try XCTUnwrap(
            CameraCaptureLocationPolicy.evidence(for: precise, at: captureDate)
        ).allowsAutomaticLandmarkSuggestion)
        XCTAssertFalse(try XCTUnwrap(
            CameraCaptureLocationPolicy.evidence(for: coarse, at: captureDate)
        ).allowsAutomaticLandmarkSuggestion)
        XCTAssertFalse(try XCTUnwrap(
            CameraCaptureLocationPolicy.evidence(for: reducedAccuracy, at: captureDate)
        ).allowsAutomaticLandmarkSuggestion)
    }

    func testCameraCaptureLocationPolicyEnforcesAgeFutureSkewAndValidity() {
        let captureDate = Date(timeIntervalSince1970: 10_000)
        let acceptedFuture = CameraCaptureLocationSample(
            location: makeLocation(
                accuracy: 10,
                timestamp: captureDate.addingTimeInterval(5)
            ),
            isFullAccuracy: true
        )
        let stale = CameraCaptureLocationSample(
            location: makeLocation(
                accuracy: 10,
                timestamp: captureDate.addingTimeInterval(-60.01)
            ),
            isFullAccuracy: true
        )
        let tooFarInFuture = CameraCaptureLocationSample(
            location: makeLocation(
                accuracy: 10,
                timestamp: captureDate.addingTimeInterval(5.01)
            ),
            isFullAccuracy: true
        )
        let invalidAccuracy = CameraCaptureLocationSample(
            location: makeLocation(accuracy: -1, timestamp: captureDate),
            isFullAccuracy: true
        )
        let invalidCoordinate = CameraCaptureLocationSample(
            location: makeLocation(
                latitude: 95,
                accuracy: 10,
                timestamp: captureDate
            ),
            isFullAccuracy: true
        )

        XCTAssertNotNil(CameraCaptureLocationPolicy.evidence(for: acceptedFuture, at: captureDate))
        XCTAssertNil(CameraCaptureLocationPolicy.evidence(for: stale, at: captureDate))
        XCTAssertNil(CameraCaptureLocationPolicy.evidence(for: tooFarInFuture, at: captureDate))
        XCTAssertNil(CameraCaptureLocationPolicy.evidence(for: invalidAccuracy, at: captureDate))
        XCTAssertNil(CameraCaptureLocationPolicy.evidence(for: invalidCoordinate, at: captureDate))
    }

    func testCameraCaptureLocationPolicyPrioritizesPreciseThenRecentThenAccuracy() throws {
        let captureDate = Date(timeIntervalSince1970: 10_000)
        let coarseNew = CameraCaptureLocationSample(
            location: makeLocation(accuracy: 180, timestamp: captureDate),
            isFullAccuracy: true
        )
        let preciseOld = CameraCaptureLocationSample(
            location: makeLocation(
                latitude: 35.1,
                accuracy: 80,
                timestamp: captureDate.addingTimeInterval(-20)
            ),
            isFullAccuracy: true
        )
        let preciseNewWorseAccuracy = CameraCaptureLocationSample(
            location: makeLocation(
                latitude: 35.2,
                accuracy: 90,
                timestamp: captureDate.addingTimeInterval(-2)
            ),
            isFullAccuracy: true
        )
        let preciseNewBetterAccuracy = CameraCaptureLocationSample(
            location: makeLocation(
                latitude: 35.3,
                accuracy: 20,
                timestamp: captureDate.addingTimeInterval(-2)
            ),
            isFullAccuracy: true
        )

        let best = try XCTUnwrap(CameraCaptureLocationPolicy.bestEvidence(
            from: [coarseNew, preciseOld, preciseNewWorseAccuracy, preciseNewBetterAccuracy],
            at: captureDate
        ))
        XCTAssertEqual(best.location.coordinate.latitude, 35.3, accuracy: 0.000_001)
    }

    @MainActor
    func testCameraCaptureLocationAccumulatorUsesImmediateCachedLocation() async throws {
        let captureDate = Date(timeIntervalSince1970: 10_000)
        let accumulator = CameraCaptureLocationAccumulator()
        accumulator.update(
            [makeLocation(accuracy: 25, timestamp: captureDate.addingTimeInterval(-1))],
            isFullAccuracy: true
        )

        let resolved = await accumulator.resolve(
            at: captureDate,
            timeoutNanoseconds: 10_000_000
        )
        let result = try XCTUnwrap(resolved)
        XCTAssertTrue(result.allowsAutomaticLandmarkSuggestion)
    }

    @MainActor
    func testCameraCaptureLocationAccumulatorAcceptsLateLocationAndCompletesOnce() async throws {
        let captureDate = Date(timeIntervalSince1970: 10_000)
        let accumulator = CameraCaptureLocationAccumulator()
        let resolution = Task {
            await accumulator.resolve(at: captureDate, timeoutNanoseconds: 500_000_000)
        }
        await Task.yield()
        accumulator.update(
            [makeLocation(latitude: 35.1, accuracy: 180, timestamp: captureDate)],
            isFullAccuracy: true
        )
        accumulator.update(
            [makeLocation(latitude: 35.2, accuracy: 10, timestamp: captureDate)],
            isFullAccuracy: true
        )

        let resolved = await resolution.value
        let result = try XCTUnwrap(resolved)
        XCTAssertEqual(result.location.coordinate.latitude, 35.1, accuracy: 0.000_001)
        XCTAssertFalse(result.allowsAutomaticLandmarkSuggestion)
    }

    @MainActor
    func testCameraCaptureLocationAccumulatorTimesOutAndCancels() async {
        let captureDate = Date(timeIntervalSince1970: 10_000)
        let timeoutAccumulator = CameraCaptureLocationAccumulator()
        let timedOut = await timeoutAccumulator.resolve(
            at: captureDate,
            timeoutNanoseconds: 1_000_000
        )
        XCTAssertNil(timedOut)

        let cancelledAccumulator = CameraCaptureLocationAccumulator()
        let resolution = Task {
            await cancelledAccumulator.resolve(
                at: captureDate,
                timeoutNanoseconds: 500_000_000
            )
        }
        await Task.yield()
        resolution.cancel()
        let cancelledResult = await resolution.value
        XCTAssertNil(cancelledResult)
    }

    func testPhotoLocationEvidenceAllowsOnlyAccurateAssetLocationsToSuggestLandmarks() throws {
        let timestamp = Date(timeIntervalSince1970: 10_000)
        let precise = try XCTUnwrap(PhotoLocationEvidence(assetLocation: makeLocation(
            accuracy: 100,
            timestamp: timestamp
        )))
        let coarse = try XCTUnwrap(PhotoLocationEvidence(assetLocation: makeLocation(
            accuracy: 100.01,
            timestamp: timestamp
        )))

        XCTAssertTrue(precise.allowsAutomaticLandmarkSuggestion)
        XCTAssertFalse(coarse.allowsAutomaticLandmarkSuggestion)
        XCTAssertEqual(precise.automaticLandmarkCoordinate, precise.coordinate)
        XCTAssertNil(coarse.automaticLandmarkCoordinate)
    }

    func testTourismAttractionCatalogReturnsNearestOfficialPlaceWithinRadius() throws {
        let catalog = TourismAttractionCatalog(attractions: [
            TourismAttraction(id: "b", name: "遠一點", latitude: 25.0008, longitude: 121),
            TourismAttraction(id: "a", name: "最近景點", latitude: 25.0002, longitude: 121),
            TourismAttraction(id: "invalid", name: "   ", latitude: 25, longitude: 121),
        ])

        let match = catalog.nearest(
            to: GeoCoordinate(latitude: 25, longitude: 121),
            within: 100
        )

        XCTAssertEqual(match?.kind, "custom")
        XCTAssertEqual(match?.name, "最近景點")
        XCTAssertEqual(match?.latitude, 25.0002)
        XCTAssertNil(catalog.nearest(
            to: GeoCoordinate(latitude: 25, longitude: 121),
            within: 10
        ))
    }

    func testTourismAttractionCatalogUsesAttractionIDToBreakDistanceTies() throws {
        let catalog = TourismAttractionCatalog(attractions: [
            TourismAttraction(id: "z", name: "後順位", latitude: 25, longitude: 121),
            TourismAttraction(id: "a", name: "先順位", latitude: 25, longitude: 121),
        ])

        let match = catalog.nearest(
            to: GeoCoordinate(latitude: 25, longitude: 121),
            within: 100
        )

        XCTAssertEqual(match?.name, "先順位")
    }

    func testBundledTourismAttractionCatalogLoadsAndResolverFallsBackToMapKitResolver() async {
        XCTAssertGreaterThan(TourismAttractionCatalog.bundled.count, 1_000)
        XCTAssertEqual(
            TourismAttractionCatalog.bundled.nearest(
                to: GeoCoordinate(latitude: 25.03361, longitude: 121.56476),
                within: 100
            )?.name,
            "台北101"
        )

        let fallbackLocation = LocationSummary.custom(
            name: "MapKit 地點",
            latitude: 24,
            longitude: 121
        )
        let resolver = TourismFirstPostPlaceResolver(
            catalog: TourismAttractionCatalog(attractions: []),
            fallbackResolver: FixedPostPlaceResolver(result: fallbackLocation)
        )
        let result = await resolver.locationSummary(
            for: GeoCoordinate(latitude: 24, longitude: 121)
        )

        XCTAssertEqual(result, fallbackLocation)
    }

    private func makeLocation(
        latitude: CLLocationDegrees = 35,
        longitude: CLLocationDegrees = 139,
        accuracy: CLLocationAccuracy,
        timestamp: Date
    ) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: 0,
            horizontalAccuracy: accuracy,
            verticalAccuracy: 10,
            timestamp: timestamp
        )
    }

    func testCreatorKitImportProvidesDownsampledSourceAndPreviewAssets() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 4000, height: 2000))
        let image = renderer.image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4000, height: 2000))
        }
        let source = try XCTUnwrap(image.jpegData(compressionQuality: 1))

        let asset = try await PhotoImportPipeline.prepareCreatorKit(source)

        XCTAssertLessThanOrEqual(asset.pixelWidth, 2048)
        XCTAssertLessThanOrEqual(asset.pixelHeight, 2048)
        XCTAssertLessThanOrEqual(
            max(asset.previewImage.size.width, asset.previewImage.size.height),
            640
        )
        XCTAssertFalse(asset.sourceJPEG.isEmpty)
        XCTAssertFalse(asset.previewJPEG.isEmpty)
    }

    func testAvatarImportDownsamplesToUploadLimit() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1200))
        let image = renderer.image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2400, height: 1200))
        }
        let source = try XCTUnwrap(image.jpegData(compressionQuality: 1))

        let avatar = try await PhotoImportPipeline.prepareAvatar(source)

        XCTAssertLessThanOrEqual(
            max(avatar.image.size.width, avatar.image.size.height),
            512
        )
        XCTAssertLessThan(avatar.jpeg.count, 1_000_000)
    }

    func testCreatorKitBatchPreservesOrderAndSkipsOneInvalidAsset() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 800))
        let first = renderer.image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        }
        let second = renderer.image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        }
        let inputs: [Data?] = [
            first.jpegData(compressionQuality: 0.9),
            Data("invalid".utf8),
            second.jpegData(compressionQuality: 0.9)
        ]

        let assets = await PhotoImportPipeline.prepareCreatorKitBatch(inputs)

        XCTAssertEqual(assets.count, 3)
        XCTAssertNotNil(assets[0])
        XCTAssertNil(assets[1])
        XCTAssertNotNil(assets[2])
        XCTAssertNotEqual(assets[0]?.sourceJPEG, assets[2]?.sourceJPEG)
    }

    func testKitDraftPhotoReusesPreparedJPEGAndReadsLegacyDrafts() throws {
        let sourceJPEG = Data([0xff, 0xd8, 0xff, 0xd9])
        let previewJPEG = Data([0xff, 0xd8, 0xff, 0xd9])
        let asset = CreatorKitImportedAsset(
            sourceJPEG: sourceJPEG,
            previewJPEG: previewJPEG,
            sourceImage: try XCTUnwrap(UIImage(systemName: "photo")),
            previewImage: try XCTUnwrap(UIImage(systemName: "photo")),
            pixelWidth: 20,
            pixelHeight: 20
        )
        let edit = KitPhotoEdit(asset: asset)
        let draftPhoto = try XCTUnwrap(KitDraftPhoto(edit: edit))

        XCTAssertEqual(draftPhoto.imageJPEG, sourceJPEG)
        XCTAssertEqual(draftPhoto.previewJPEG, previewJPEG)

        var legacyObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(draftPhoto))
                as? [String: Any]
        )
        legacyObject.removeValue(forKey: "previewJPEG")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let restored = try JSONDecoder().decode(KitDraftPhoto.self, from: legacyData)
        XCTAssertNil(restored.previewJPEG)
    }

    func testHumanDetectionRequestAlwaysUsesUpperBodySemantics() {
        XCTAssertTrue(HumanDetector.makeUpperBodyRequest().upperBodyOnly)
        let _: VNDetectFaceRectanglesRequest = HumanDetector.makeReferenceFaceRequest()
    }

    func testBundledReferencesProduceUpperBodyAlignmentAndDisplayBoxesWithAppleVision() throws {
        let poseImages = try BuiltInTemplateCatalog.poseImageNames.map {
            ($0, try XCTUnwrap(UIImage(named: $0)))
        }
        let detector = HumanDetector()
        for (name, image) in poseImages {
            do {
                let detected = try detector.detectReferenceBox(in: image)
                let reference = try XCTUnwrap(detected)
                XCTAssertEqual(reference.frame.framingMode, .upperBody)
                XCTAssertGreaterThan(reference.frame.boundingBox.width, 0)
                XCTAssertGreaterThan(reference.frame.boundingBox.height, 0)
            } catch let error as NSError
                where error.domain == "com.apple.Vision" {
                throw XCTSkip("Apple Vision is unavailable in this test runtime: \(error)")
            } catch {
                XCTFail("Vision failed for \(name): \(error)")
            }
        }
    }

    func testHumanBoxSelectionRejectsLowConfidenceCandidates() throws {
        let reliable = HumanBoxCandidate(
            boundingBox: CGRect(x: 0.2, y: 0.1, width: 0.4, height: 0.7),
            confidence: 0.8
        )
        let lowConfidence = HumanBoxCandidate(
            boundingBox: CGRect(x: 0, y: 0, width: 1, height: 1),
            confidence: HumanBoxSelectionPolicy.minimumConfidence - 0.01
        )

        XCTAssertEqual(
            HumanBoxSelectionPolicy.select(
                from: [lowConfidence, reliable],
                previousBox: nil
            ),
            reliable
        )
    }

    func testReferenceTargetSelectionPrefersContainingPersonAndUsesTolerance() {
        let frames = [
            HumanFrame(
                boundingBox: CGRect(x: 0.08, y: 0.1, width: 0.28, height: 0.72),
                imageSize: CGSize(width: 1000, height: 1500),
                framingMode: .upperBody,
                confidence: 0.8
            ),
            HumanFrame(
                boundingBox: CGRect(x: 0.58, y: 0.16, width: 0.26, height: 0.64),
                imageSize: CGSize(width: 1000, height: 1500),
                framingMode: .upperBody,
                confidence: 0.95
            )
        ]

        XCTAssertEqual(
            ReferenceTargetSelectionPolicy.index(for: CGPoint(x: 0.2, y: 0.4), in: frames),
            0
        )
        XCTAssertEqual(
            ReferenceTargetSelectionPolicy.index(for: CGPoint(x: 0.565, y: 0.4), in: frames),
            1
        )
        XCTAssertNil(
            ReferenceTargetSelectionPolicy.index(
                for: CGPoint(x: 0.5, y: 0.95),
                in: frames,
                tolerance: 0.01
            )
        )
    }

    func testReferenceAnalysisKeepsAllReliableCandidatesAndPrimaryIsLargestWeighted() {
        let candidates = [
            HumanBoxCandidate(
                boundingBox: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.4),
                confidence: 0.98
            ),
            HumanBoxCandidate(
                boundingBox: CGRect(x: 0.55, y: 0.12, width: 0.38, height: 0.72),
                confidence: 0.72
            ),
            HumanBoxCandidate(
                boundingBox: CGRect(x: 0, y: 0, width: 1, height: 1),
                confidence: HumanBoxSelectionPolicy.minimumConfidence - 0.01
            )
        ]

        let reliable = HumanBoxSelectionPolicy.reliableCandidates(from: candidates)
        XCTAssertEqual(reliable.count, 2)
        XCTAssertEqual(
            reliable.max(by: {
                HumanBoxSelectionPolicy.selectionWeight($0) < HumanBoxSelectionPolicy.selectionWeight($1)
            })?.boundingBox,
            candidates[1].boundingBox
        )
    }

    func testReferenceTargetLockStoresStableSourceCoordinates() {
        let lock = ReferenceTargetLock(
            referenceID: "reference",
            sourceAnchor: CGPoint(x: 0.62, y: 0.41),
            sourceBoundingBox: CGRect(x: 0.5, y: 0.1, width: 0.24, height: 0.62)
        )
        XCTAssertEqual(lock.referenceID, "reference")
        XCTAssertEqual(lock.sourceAnchor, CGPoint(x: 0.62, y: 0.41))
        XCTAssertEqual(lock.sourceBoundingBox.midX, 0.62, accuracy: 0.0001)
    }

    func testAspectFitHumanRectMappingPreservesNormalizedCoordinates() {
        let viewport = CGRect(x: 0, y: 0, width: 390, height: 700)
        let imageFrame = PhotoFramingGeometry.aspectFitFrame(
            imageSize: CGSize(width: 1000, height: 1500),
            in: viewport
        )
        let mapped = HumanCoordinateMapper.aspectFitRect(
            CGRect(x: 0.2, y: 0.1, width: 0.4, height: 0.6),
            imageSize: CGSize(width: 1000, height: 1500),
            viewport: imageFrame
        )
        XCTAssertEqual(mapped.midX, imageFrame.minX + imageFrame.width * 0.4, accuracy: 0.0001)
        XCTAssertEqual(mapped.midY, imageFrame.minY + imageFrame.height * 0.4, accuracy: 0.0001)
    }

    func testHumanBoxSelectionTracksPreviousPersonInsteadOfLargestPerson() throws {
        let previous = CGRect(x: 0.1, y: 0.15, width: 0.25, height: 0.6)
        let tracked = HumanBoxCandidate(
            boundingBox: CGRect(x: 0.11, y: 0.16, width: 0.25, height: 0.6),
            confidence: 0.75
        )
        let largerPerson = HumanBoxCandidate(
            boundingBox: CGRect(x: 0.55, y: 0.05, width: 0.4, height: 0.85),
            confidence: 0.95
        )

        XCTAssertEqual(
            HumanBoxSelectionPolicy.select(
                from: [largerPerson, tracked],
                previousBox: previous
            ),
            tracked
        )
    }

    func testHumanBoxSelectionDoesNotJumpToDistantPerson() {
        let previous = CGRect(x: 0.05, y: 0.1, width: 0.2, height: 0.6)
        let distantPerson = HumanBoxCandidate(
            boundingBox: CGRect(x: 0.65, y: 0.1, width: 0.3, height: 0.75),
            confidence: 0.95
        )

        XCTAssertNil(
            HumanBoxSelectionPolicy.select(
                from: [distantPerson],
                previousBox: previous
            )
        )
    }

    func testAutomaticHumanTrackingReacquiresAfterRepeatedLoss() {
        let detector = HumanDetector()
        let first = HumanBoxCandidate(boundingBox: CGRect(x: 0.05, y: 0.1, width: 0.2, height: 0.6), confidence: 0.9)
        let moved = HumanBoxCandidate(boundingBox: CGRect(x: 0.7, y: 0.1, width: 0.2, height: 0.6), confidence: 0.9)
        for _ in 0..<3 {
            XCTAssertEqual(detector.selectLiveCandidate(from: [first]), first)
            for _ in 0..<4 { XCTAssertNil(detector.selectLiveCandidate(from: [moved])) }
            XCTAssertEqual(detector.selectLiveCandidate(from: [moved]), moved)
            for _ in 0..<4 { XCTAssertNil(detector.selectLiveCandidate(from: [])) }
        }
    }

    func testManualHumanTrackingDoesNotSwitchAfterLossButAllowsRetargeting() {
        let detector = HumanDetector()
        let first = HumanBoxCandidate(boundingBox: CGRect(x: 0.05, y: 0.1, width: 0.2, height: 0.6), confidence: 0.9)
        let other = HumanBoxCandidate(boundingBox: CGRect(x: 0.7, y: 0.1, width: 0.2, height: 0.6), confidence: 0.9)
        XCTAssertEqual(detector.selectLiveCandidate(from: [first], targetPoint: CGPoint(x: 0.15, y: 0.4)), first)
        for _ in 0..<100 { XCTAssertNil(detector.selectLiveCandidate(from: [other])) }
        XCTAssertEqual(detector.selectLiveCandidate(from: [first]), first)
        XCTAssertEqual(detector.selectLiveCandidate(from: [other], targetPoint: CGPoint(x: 0.8, y: 0.4)), other)
        detector.resetTracking()
        XCTAssertEqual(detector.selectLiveCandidate(from: [first]), first)
    }

    @MainActor
    func testSavingConsecutivePhotosDoesNotRestartReferenceAnalysis() async throws {
        let defaults = UserDefaults.standard
        let keys = [ReferenceStore.selectedIDKey, "firstgram.guestSelectedReferenceID"]
        let original = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, original) { defaults.set(value, forKey: key) } }
        let references = ReferenceStore()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        let reference = try await references.makeInMemoryReference(image)
        references.select(reference)
        let camera = CameraViewController(referenceStore: references)
        camera.loadViewIfNeeded()
        let generation = camera.referenceAnalysisGeneration.current
        for _ in 0..<3 {
            let shot = try await references.makeInMemoryReference(image)
            references.updatePhotoAssetIdentifier(UUID().uuidString, for: shot.id)
            XCTAssertEqual(camera.referenceAnalysisGeneration.current, generation)
        }
        references.select(try await references.makeInMemoryReference(image))
        XCTAssertGreaterThan(camera.referenceAnalysisGeneration.current, generation)
        references.select(nil)
        XCTAssertGreaterThan(camera.referenceAnalysisGeneration.current, generation + 1)
    }

    func testLockedHumanSelectionRejectsBackgroundAndKeepsSubject() {
        let previous = CGRect(x: 0.12, y: 0.12, width: 0.28, height: 0.62)
        let subject = HumanBoxCandidate(
            boundingBox: CGRect(x: 0.13, y: 0.13, width: 0.27, height: 0.61),
            confidence: 0.7
        )
        let background = HumanBoxCandidate(
            boundingBox: CGRect(x: 0.62, y: 0.04, width: 0.34, height: 0.9),
            confidence: 0.99
        )

        XCTAssertEqual(
            HumanBoxSelectionPolicy.selectLocked(
                from: [background, subject],
                previousBox: previous
            ),
            subject
        )
        XCTAssertNil(
            HumanBoxSelectionPolicy.selectLocked(
                from: [background],
                previousBox: previous
            )
        )
    }

    func testLockedHumanSelectionPausesWhenCandidatesAreAmbiguous() {
        let previous = CGRect(x: 0.3, y: 0.15, width: 0.3, height: 0.6)
        let first = HumanBoxCandidate(
            boundingBox: CGRect(x: 0.295, y: 0.15, width: 0.3, height: 0.6),
            confidence: 0.8
        )
        let second = HumanBoxCandidate(
            boundingBox: CGRect(x: 0.305, y: 0.15, width: 0.3, height: 0.6),
            confidence: 0.79
        )

        XCTAssertNil(
            HumanBoxSelectionPolicy.selectLocked(
                from: [first, second],
                previousBox: previous
            )
        )
    }

    func testLiveHumanSelectionRequiresOneCandidateAtTappedPoint() {
        let first = HumanBoxCandidate(
            boundingBox: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.6),
            confidence: 0.8
        )
        let second = HumanBoxCandidate(
            boundingBox: CGRect(x: 0.6, y: 0.1, width: 0.25, height: 0.6),
            confidence: 0.9
        )

        XCTAssertEqual(
            HumanBoxSelectionPolicy.select(at: CGPoint(x: 0.2, y: 0.4), from: [first, second]),
            first
        )
        XCTAssertNil(
            HumanBoxSelectionPolicy.select(at: CGPoint(x: 0.5, y: 0.4), from: [first, second])
        )
    }

    func testHumanBoxTemporalFilterSmoothsJitterAndResetsWhenModeChanges() {
        var filter = HumanBoxTemporalFilter()
        let initial = CGRect(x: 0.2, y: 0.1, width: 0.4, height: 0.7)
        let jittered = CGRect(x: 0.22, y: 0.12, width: 0.42, height: 0.68)

        XCTAssertEqual(filter.consume(initial, mode: .upperBody), initial)
        let smoothed = filter.consume(jittered, mode: .upperBody)
        XCTAssertEqual(smoothed.minX, 0.207, accuracy: 0.0001)
        XCTAssertEqual(smoothed.minY, 0.107, accuracy: 0.0001)
        XCTAssertEqual(smoothed.width, 0.407, accuracy: 0.0001)
        XCTAssertEqual(smoothed.height, 0.693, accuracy: 0.0001)

        let replacement = CGRect(x: 0.15, y: 0.05, width: 0.5, height: 0.9)
        XCTAssertEqual(filter.consume(replacement, mode: .fullBody), replacement)
    }

    func testUpperBodyReferenceZoomsInWhenLivePersonShowsMoreOfFrame() throws {
        let referenceUpperBody = CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.8)
        let liveUpperBodyWhileFullPersonIsVisible = CGRect(
            x: 0.35,
            y: 0.2,
            width: 0.3,
            height: 0.4
        )
        let result = try XCTUnwrap(HumanBoxAlignment.compare(
            live: liveUpperBodyWhileFullPersonIsVisible,
            reference: referenceUpperBody
        ))

        XCTAssertEqual(result.scaleRatio, 2, accuracy: 0.0001)
        XCTAssertGreaterThan(AlignmentStateMachine().consume(result: result, at: 0).zoomMultiplier, 1)
    }

    func testHumanBoxAlignmentMatchesIdenticalBoxes() throws {
        let box = CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.8)
        let result = try XCTUnwrap(HumanBoxAlignment.compare(live: box, reference: box))
        XCTAssertEqual(result.score, 1, accuracy: 0.0001)
        XCTAssertEqual(result.scaleRatio, 1, accuracy: 0.0001)
        XCTAssertEqual(result.centerOffset, 0, accuracy: 0.0001)
    }

    func testHumanBoxScaleRatioDrivesZoomTowardReference() throws {
        let live = CGRect(x: 0.35, y: 0.3, width: 0.3, height: 0.4)
        let reference = CGRect(x: 0.25, y: 0.1, width: 0.5, height: 0.8)
        let result = try XCTUnwrap(HumanBoxAlignment.compare(live: live, reference: reference))
        XCTAssertEqual(result.scaleRatio, 2, accuracy: 0.0001)
    }

    func testLargeSizeMismatchStillStartsAutomaticZoom() throws {
        let state = AlignmentStateMachine()
        let result = try XCTUnwrap(HumanBoxAlignment.compare(
            live: CGRect(x: 0.45, y: 0.42, width: 0.1, height: 0.16),
            reference: CGRect(x: 0.25, y: 0.1, width: 0.5, height: 0.8)
        ))
        XCTAssertLessThan(result.score, 0.35)
        let correction = state.consume(result: result, at: 0)
        XCTAssertGreaterThan(correction.zoomMultiplier, 1)
        XCTAssertLessThanOrEqual(correction.zoomMultiplier, 1.05 + 0.0001)
    }

    func testAutomaticZoomOutWorksForOversizedLiveHuman() throws {
        let state = AlignmentStateMachine()
        let result = try XCTUnwrap(HumanBoxAlignment.compare(
            live: CGRect(x: 0.1, y: 0.02, width: 0.8, height: 0.96),
            reference: CGRect(x: 0.35, y: 0.3, width: 0.3, height: 0.4)
        ))
        XCTAssertLessThan(state.consume(result: result, at: 0).zoomMultiplier, 1)
    }

    func testAlignedStateReturnsToBoxesAfterLargePhoneMovement() throws {
        let state = AlignmentStateMachine()
        let aligned = try XCTUnwrap(HumanBoxAlignment.compare(
            live: CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.8),
            reference: CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.8)
        ))
        for time in [0.0, 0.15, 0.3, 0.45] { _ = state.consume(result: aligned, at: time) }
        XCTAssertEqual(state.phase, .aligned)

        let shifted = try XCTUnwrap(HumanBoxAlignment.compare(
            live: CGRect(x: 0.42, y: 0.1, width: 0.5, height: 0.8),
            reference: CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.8)
        ))
        _ = state.consume(result: shifted, at: 0.6)
        XCTAssertEqual(state.phase, .acquiring)
    }

    func testMaskOpacityContract() {
        XCTAssertEqual(AlignmentOverlayConstants.maskAlpha, 0.2, accuracy: 0.0001)
        XCTAssertEqual(AlignmentOverlayConstants.maskEdgeAlpha, 1, accuracy: 0.0001)
        XCTAssertFalse(AlignmentOverlayConstants.maskEdgeDashPattern.isEmpty)
    }

    @MainActor
    func testFrontAndRearAlignmentReplaceBoxesWithMaskAndNotifyOnce() throws {
        let frame = HumanFrame(boundingBox: CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.8), imageSize: CGSize(width: 300, height: 400), framingMode: .upperBody, confidence: 1)
        let mask = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
        let human = ReferenceHuman(frame: frame, foregroundMask: mask, foregroundMaskEdge: mask)
        for front in [false, true] {
            let view = CameraRenderView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
            view.layoutIfNeeded()
            view.setDetectionSettings(
                CameraDetectionSettings(faceDetectionEnabled: false, boxDetectionEnabled: true, aiZoomEnabled: true),
                facing: front ? .front : .rear
            )
            if front { view.setReferenceHumans([human]) } else { view.setReferenceHuman(human) }
            view.setLiveFrames([frame])
            var cues = 0
            view.onAlignmentMaskPresented = { cues += 1 }
            let layers = (view.layer.sublayers ?? []) + view.subviews.flatMap { $0.layer.sublayers ?? [] }
            let boxes = layers.filter { ["camera.live.bodies", "camera.reference.body"].contains($0.name ?? "") }
            XCTAssertEqual(boxes.count, 2)
            XCTAssertTrue(boxes.allSatisfy { $0.opacity == 1 })
            func align(_ aligned: Bool) {
                view.updateAlignmentOverlay(phase: aligned ? .aligned : .acquiring, score: nil, alignmentAvailable: true, at: 1)
            }
            align(true)
            XCTAssertTrue(boxes.allSatisfy { $0.opacity == 0 })
            let maskViews = view.subviews.compactMap { $0 as? UIImageView }
            XCTAssertTrue(maskViews.contains { abs($0.alpha - AlignmentOverlayConstants.maskAlpha) < 0.0001 })
            XCTAssertEqual(cues, 1)
            view.setLiveFrames([frame])
            view.setOverlayPeekActive(true)
            view.setOverlayPeekActive(false)
            align(true)
            XCTAssertEqual(cues, 1)
            align(false)
            XCTAssertTrue(boxes.allSatisfy { $0.opacity == 1 })
            XCTAssertTrue(maskViews.allSatisfy { $0.alpha == 0 })
            align(true)
            XCTAssertEqual(cues, 2)
            view.resetAlignmentOverlay()
            XCTAssertTrue(boxes.allSatisfy { $0.opacity == 1 })
            XCTAssertTrue(maskViews.allSatisfy { $0.alpha == 0 })
            XCTAssertEqual(cues, 2)
        }
    }

    @MainActor
    func testAlignedBoxesStayVisibleUntilMaskArrives() {
        let frame = HumanFrame(boundingBox: CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.8), imageSize: CGSize(width: 300, height: 400), framingMode: .upperBody, confidence: 1)
        let view = CameraRenderView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setDetectionSettings(CameraDetectionSettings(faceDetectionEnabled: false, boxDetectionEnabled: true, aiZoomEnabled: true), facing: .rear)
        view.setReferenceHuman(ReferenceHuman(frame: frame, foregroundMask: nil, foregroundMaskEdge: nil))
        view.updateAlignmentOverlay(phase: .aligned, score: nil, alignmentAvailable: true, at: 1)
        let boxes = (view.layer.sublayers ?? []).filter { $0.name == "camera.reference.body" }
        XCTAssertEqual(boxes.count, 1)
        XCTAssertEqual(boxes.first?.opacity, 1)
        let mask = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
        view.setReferenceHuman(ReferenceHuman(frame: frame, foregroundMask: mask, foregroundMaskEdge: mask))
        XCTAssertEqual(boxes.first?.opacity, 0)
        XCTAssertTrue(view.subviews.compactMap { $0 as? UIImageView }.contains { abs($0.alpha - AlignmentOverlayConstants.maskAlpha) < 0.0001 })
    }

    @MainActor
    func testAIOffShowsSelectedReferenceWithoutPinkOrAlignmentEffects() throws {
        for facing: CameraFacing in [.rear, .front] {
            let view = CameraRenderView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
            view.layoutIfNeeded()
            view.setReferenceHorizonAngle(0)
            let frames = [0.1, 0.6].map { x in
                HumanFrame(boundingBox: CGRect(x: x, y: 0.2, width: 0.2, height: 0.4), imageSize: CGSize(width: 300, height: 400), framingMode: .upperBody, confidence: 1)
            }
            let mask = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
            view.setReferenceFrames(frames)
            view.setReferenceHuman(ReferenceHuman(frame: frames[1], foregroundMask: mask, foregroundMaskEdge: mask))
            view.setLiveFrames(frames)
            var cues = 0; view.onAlignmentMaskPresented = { cues += 1 }
            view.setDetectionSettings(CameraDetectionSettings(faceDetectionEnabled: false, boxDetectionEnabled: true, aiZoomEnabled: true), facing: facing)
            let layers = (view.layer.sublayers ?? []) + view.subviews.flatMap { $0.layer.sublayers ?? [] }
            let green = try XCTUnwrap(layers.first { $0.name == "camera.reference.body" } as? CAShapeLayer)
            let pink = try XCTUnwrap(layers.first { $0.name == "camera.live.bodies" } as? CAShapeLayer)
            let single = try XCTUnwrap(green.path).boundingBoxOfPath
            view.updateAlignmentOverlay(phase: .aligned, score: nil, alignmentAvailable: true, at: 1)
            XCTAssertEqual(cues, 1)
            view.flashAlignmentGuides()
            view.setDetectionSettings(CameraDetectionSettings(faceDetectionEnabled: false, boxDetectionEnabled: true, aiZoomEnabled: false), facing: facing)
            view.flashAlignmentGuides()
            XCTAssertTrue(layers.allSatisfy { $0.animation(forKey: "camera.alignment.topEdgeFlash") == nil })
            XCTAssertEqual(pink.opacity, 0)
            XCTAssertEqual(pink.path?.isEmpty, true)
            XCTAssertEqual(green.opacity, 1)
            XCTAssertEqual(try XCTUnwrap(green.path).boundingBoxOfPath, single)
            XCTAssertTrue(view.subviews.compactMap { $0 as? UIImageView }.allSatisfy { $0.alpha == 0 })
            view.updateAlignmentOverlay(phase: .aligned, score: nil, alignmentAvailable: true, at: 2)
            XCTAssertEqual(cues, 1, "AI-off cannot emit a success cue from stale alignment")
            view.setDetectionSettings(CameraDetectionSettings(faceDetectionEnabled: false, boxDetectionEnabled: true, aiZoomEnabled: true), facing: facing)
            XCTAssertEqual(cues, 1)
            view.resetAlignmentOverlay()
            XCTAssertEqual(green.path?.boundingBoxOfPath, single)
        }
    }

    @MainActor
    func testManualGuidanceModesKeepOnePersonMaskAndNeverEmitSuccess() throws {
        for facing: CameraFacing in [.front, .rear] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 568))
            let view = CameraRenderView(frame: window.bounds)
            window.addSubview(view)
            view.layoutIfNeeded()
            let frames = [0.1, 0.6].map { x in
                HumanFrame(boundingBox: CGRect(x: x, y: 0.2, width: 0.2, height: 0.5), imageSize: CGSize(width: 320, height: 568), framingMode: .upperBody, confidence: 1)
            }
            let mask = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
            var cues = 0
            view.onAlignmentMaskPresented = { cues += 1 }
            view.setReferenceFrames(frames)
            view.setReferenceHuman(ReferenceHuman(frame: frames[1], foregroundMask: mask, foregroundMaskEdge: mask))
            let layers = (view.layer.sublayers ?? []) + view.subviews.flatMap { $0.layer.sublayers ?? [] }
            let pink = try XCTUnwrap(layers.first { $0.name == "camera.live.bodies" })
            let green = try XCTUnwrap(layers.first { $0.name == "camera.reference.body" } as? CAShapeLayer)
            let images = view.subviews.compactMap { $0 as? UIImageView }
            for mode in ManualReferenceGuidanceMode.allCases {
                view.setDetectionSettings(CameraDetectionSettings(manualGuidanceMode: mode), facing: facing)
                view.setLiveFrames(frames)
                view.updateAlignmentOverlay(phase: .aligned, score: nil, alignmentAvailable: true, at: 1)
                XCTAssertEqual(pink.opacity, 0)
                XCTAssertEqual(green.opacity, mode == .box ? 1 : 0)
                XCTAssertEqual(try XCTUnwrap(images.first).alpha, mode == .mask ? AlignmentOverlayConstants.maskAlpha : 0, accuracy: 0.0001)
                XCTAssertEqual(cues, 0)
            }
            view.setDetectionSettings(.rearDefault, facing: facing)
            XCTAssertNotNil(images.first?.layer.animation(forKey: "maskPulse"))
            view.setOverlayPeekActive(true)
            XCTAssertEqual(images.first?.alpha, 0)
            view.setOverlayPeekActive(false)
            XCTAssertEqual(cues, 0)
            view.setReferenceHuman(nil)
            XCTAssertTrue(images.allSatisfy { $0.image == nil && $0.alpha == 0 })
            view.setReferenceHuman(ReferenceHuman(frame: frames[0], foregroundMask: nil, foregroundMaskEdge: nil))
            XCTAssertTrue(images.allSatisfy { $0.alpha == 0 })
            XCTAssertEqual(green.opacity, 0, "Missing mask never falls back to box")
            view.setReferenceHuman(ReferenceHuman(frame: frames[0], foregroundMask: mask, foregroundMaskEdge: mask))
            XCTAssertEqual(try XCTUnwrap(images.first).alpha, AlignmentOverlayConstants.maskAlpha, accuracy: 0.0001)
            XCTAssertEqual(cues, 0)
        }
    }

    @MainActor
    func testSinglePersonMaskImagesAreReusedAcrossLiveUpdates() throws {
        let view = CameraRenderView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.layoutIfNeeded()
        let frame = HumanFrame(boundingBox: CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.8), imageSize: CGSize(width: 300, height: 400), framingMode: .upperBody, confidence: 1)
        let mask = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
        view.setReferenceHuman(ReferenceHuman(frame: frame, foregroundMask: mask, foregroundMaskEdge: mask))
        let maskViews = view.subviews.compactMap { $0 as? UIImageView }
        let originals = try maskViews.map { try XCTUnwrap($0.image) }
        for _ in 0..<30 { view.setLiveFrame(frame) }
        for (maskView, original) in zip(maskViews, originals) { XCTAssertTrue(maskView.image === original) }
    }

    func testAspectFillHumanRectMapping() {
        let mapped = HumanCoordinateMapper.aspectFillRect(
            CGRect(x: 0.25, y: 0.1, width: 0.5, height: 0.8),
            imageSize: CGSize(width: 1000, height: 2000),
            viewport: CGRect(x: 0, y: 0, width: 400, height: 800)
        )
        XCTAssertEqual(mapped, CGRect(x: 100, y: 80, width: 200, height: 640))
    }

    func testAspectFillPointMappingReturnsSourceCoordinatesAndRejectsLetterbox() {
        let viewport = CGRect(x: 0, y: 0, width: 400, height: 400)
        let imageSize = CGSize(width: 1000, height: 500)
        XCTAssertEqual(
            HumanCoordinateMapper.aspectFillNormalizedPoint(
                CGPoint(x: 200, y: 200),
                imageSize: imageSize,
                viewport: viewport
            ),
            CGPoint(x: 0.5, y: 0.5)
        )
        XCTAssertNil(
            HumanCoordinateMapper.aspectFillNormalizedPoint(
                CGPoint(x: -201, y: 200),
                imageSize: imageSize,
                viewport: viewport
            )
        )
    }

    func testAutomaticZoomPolicyClampsAndIgnoresTinyChanges() {
        XCTAssertEqual(AutomaticZoomPolicy.targetZoom(current: 0.5, multiplier: 0.8, minimum: 0.5, maximum: 12), 0.5)
        XCTAssertEqual(AutomaticZoomPolicy.targetZoom(current: 4.9, multiplier: 1.03, minimum: 0.5, maximum: 12), 5)
        XCTAssertFalse(AutomaticZoomPolicy.shouldApply(current: 2, target: 2.01))
        XCTAssertTrue(AutomaticZoomPolicy.shouldApply(current: 2, target: 2.03))
    }

    func testSelfieZoomUsesOneConservativeScaleForAllReferencePeople() throws {
        let matches = [
            HumanBoxMatch(referenceIndex: 0, liveIndex: 0, alignment: .init(scaleRatio: 1.5, score: 0.8, centerOffset: 0)),
            HumanBoxMatch(referenceIndex: 1, liveIndex: 1, alignment: .init(scaleRatio: 0.8, score: 0.8, centerOffset: 0))
        ]
        let result = try XCTUnwrap(SelfieAutomaticZoomPolicy.alignment(matches: matches, referenceCount: 2))
        let correction = AlignmentStateMachine().consume(result: result, at: 1)
        XCTAssertLessThan(correction.zoomMultiplier, 1)
        XCTAssertGreaterThanOrEqual(correction.zoomMultiplier, 1 / 1.05)
        XCTAssertNil(SelfieAutomaticZoomPolicy.alignment(matches: Array(matches.prefix(1)), referenceCount: 2))
        XCTAssertNil(SelfieAutomaticZoomPolicy.alignment(matches: [], referenceCount: 0))
    }

    func testSelfieZoomRejectsInvalidScalesAndRespectsManualOverride() throws {
        for scale: CGFloat in [.nan, .infinity, 0, -1] {
            let match = HumanBoxMatch(referenceIndex: 0, liveIndex: 0, alignment: .init(scaleRatio: scale, score: 0, centerOffset: 0))
            XCTAssertNil(SelfieAutomaticZoomPolicy.alignment(matches: [match], referenceCount: 1))
        }
        let match = HumanBoxMatch(referenceIndex: 0, liveIndex: 0, alignment: .init(scaleRatio: 2, score: 0.5, centerOffset: 0))
        let result = try XCTUnwrap(SelfieAutomaticZoomPolicy.alignment(matches: [match], referenceCount: 1))
        let state = AlignmentStateMachine()
        XCTAssertGreaterThan(state.consume(result: result, at: 1).zoomMultiplier, 1)
        XCTAssertEqual(state.consume(result: result, at: 2, allowsZoom: false).zoomMultiplier, 1)
    }

    func testVisionOrientationAndImageSize() {
        XCTAssertEqual(HumanDetector.visionOrientation(bufferIsPortraitRotated: true), .up)
        XCTAssertEqual(HumanDetector.visionOrientation(bufferIsPortraitRotated: false), .right)
        XCTAssertEqual(
            HumanDetector.orientedImageSize(pixelBufferSize: CGSize(width: 1920, height: 1440), bufferIsPortraitRotated: false),
            CGSize(width: 1440, height: 1920)
        )
    }

    func testCameraGuideUsesDesignatedBrandColors() {
        XCTAssertNotNil(CameraRenderView.brandPink)
        XCTAssertNotNil(CameraRenderView.brandGreen)
    }

    func testLegacyReferenceDecodesAsHumanBoxes() throws {
        let data = try XCTUnwrap("""
        {
          "id": "legacy",
          "source": "local",
          "displayName": "Legacy",
          "imageLocation": "/tmp/legacy.jpg",
          "isSaved": false,
          "createdAt": 0
        }
        """.data(using: .utf8))
        let item = try JSONDecoder().decode(ReferenceItem.self, from: data)
        XCTAssertEqual(item.analysisMode, .humanBoxes)
    }

    func testReferenceAnalysisModeSurvivesEncoding() throws {
        let original = ReferenceItem(
            id: "table",
            source: .saved,
            displayName: "Table",
            imageLocation: "bundle:table-template-01.jpg",
            isSaved: true,
            createdAt: Date(timeIntervalSinceReferenceDate: 10),
            analysisMode: .noAnalysis
        )
        let decoded = try JSONDecoder().decode(
            ReferenceItem.self,
            from: JSONEncoder().encode(original)
        )
        XCTAssertEqual(decoded.analysisMode, .noAnalysis)
    }

    func testLegacyFoodSemanticModeMigratesToNoAnalysis() throws {
        let data = try XCTUnwrap("""
        {
          "id": "food",
          "source": "saved",
          "displayName": "Food",
          "imageLocation": "bundle:table-template-02.jpg",
          "isSaved": true,
          "createdAt": 0,
          "analysisMode": "foodReferenceMask"
        }
        """.data(using: .utf8))
        let item = try JSONDecoder().decode(ReferenceItem.self, from: data)
        XCTAssertEqual(item.analysisMode, .noAnalysis)
    }

    func testStaleReferenceAnalysisGenerationIsRejected() {
        var generation = ReferenceAnalysisGeneration()
        let first = generation.advance()
        XCTAssertTrue(generation.accepts(first))
        let second = generation.advance()
        XCTAssertFalse(generation.accepts(first))
        XCTAssertTrue(generation.accepts(second))
    }

    func testTableDisablesAnalysisAndHasNoShapeGuide() {
        XCTAssertFalse(
            ReferenceAnalysisPolicy.runsLiveHumanDetection(for: .noAnalysis)
        )
        XCTAssertFalse(
            ReferenceAnalysisPolicy.runsAutomaticAlignment(for: .noAnalysis)
        )
    }

    func testCameraFacingTogglesBetweenRearAndFront() {
        XCTAssertEqual(CameraFacing.rear.toggled, .front)
        XCTAssertEqual(CameraFacing.front.toggled, .rear)
        XCTAssertTrue(CameraFacing.rear.showsReferenceGuidance)
        XCTAssertFalse(CameraFacing.front.showsReferenceGuidance)
    }

    func testFrontCameraRunsBoxDetectionIndependentlyOfAIAndAnalysisMode() {
        for mode in ReferenceAnalysisMode.allCases {
            XCTAssertEqual(
                CameraModePolicy.effectiveAnalysisMode(
                    selectedMode: mode,
                    facing: .front
                ),
                mode
            )
            XCTAssertTrue(
                CameraModePolicy.runsFeatureExtraction(
                    facing: .front,
                    analysisMode: mode,
                    boxDetectionEnabled: true
                )
            )
            XCTAssertFalse(CameraModePolicy.runsFeatureExtraction(
                facing: .front,
                analysisMode: mode,
                boxDetectionEnabled: false
            ))
        }
    }

    func testRearCameraRunsFeatureExtractionForBoxDetectionWithoutAI() {
        XCTAssertEqual(
            CameraModePolicy.effectiveAnalysisMode(
                selectedMode: nil,
                facing: .rear
            ),
            .humanBoxes
        )
        XCTAssertTrue(
            CameraModePolicy.runsFeatureExtraction(
                facing: .rear,
                analysisMode: .humanBoxes,
                boxDetectionEnabled: true
            )
        )
        XCTAssertFalse(
            CameraModePolicy.runsFeatureExtraction(
                facing: .rear,
                analysisMode: .humanBoxes,
                boxDetectionEnabled: false
            )
        )
        XCTAssertFalse(
            CameraModePolicy.runsFeatureExtraction(
                facing: .rear,
                analysisMode: .noAnalysis,
                boxDetectionEnabled: true
            )
        )
    }

    func testCameraControlsAreAvailableOnlyWhenCaptureIsReady() {
        func state(
            active: Bool = true,
            configured: Bool = true,
            running: Bool = true,
            capturing: Bool = false,
            preview: Bool = false,
            switching: Bool = false,
            presenting: Bool = false
        ) -> CameraControlState {
            CameraControlState(
                isCameraActive: active,
                isSessionConfigured: configured,
                isSessionRunning: running,
                isCapturingPhoto: capturing,
                isPreviewActive: preview,
                isSwitchingCamera: switching,
                isPresentingOverlay: presenting
            )
        }

        XCTAssertTrue(state().allowsCapture)
        XCTAssertTrue(state().allowsCameraFlip)
        XCTAssertFalse(state(active: false).allowsCapture)
        XCTAssertFalse(state(configured: false).allowsCapture)
        XCTAssertFalse(state(running: false).allowsCapture)
        XCTAssertFalse(state(capturing: true).allowsCapture)
        XCTAssertFalse(state(preview: true).allowsCapture)
        XCTAssertFalse(state(switching: true).allowsCameraFlip)
        XCTAssertFalse(state(presenting: true).allowsCapture)
    }

    func testHardwareCaptureTriggersOnlyWhenButtonPressEnds() {
        XCTAssertFalse(CameraHardwareCapturePhase.began.triggersCapture)
        XCTAssertTrue(CameraHardwareCapturePhase.ended.triggersCapture)
        XCTAssertFalse(CameraHardwareCapturePhase.cancelled.triggersCapture)
    }

    @MainActor
    func testManualGuidanceControlFitsNarrowScreenAndDisablesDuringAI() throws {
        for width: CGFloat in [320, 390] {
            let controller = CameraViewController(referenceStore: ReferenceStore())
            controller.loadViewIfNeeded()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 844))
            window.rootViewController = controller
            window.isHidden = false
            defer { window.isHidden = true; window.rootViewController = nil }
            controller.view.frame = window.bounds
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            let control = try XCTUnwrap(controller.view.descendant(withAccessibilityIdentifier: "camera.manual.guidance") as? UISegmentedControl)
            let ai = try XCTUnwrap(controller.view.descendant(withAccessibilityIdentifier: "camera.ai_alignment") as? UIButton)
            let face = try XCTUnwrap(controller.view.descendant(withAccessibilityIdentifier: "camera.face_detection") as? UIButton)
            let grid = try XCTUnwrap(controller.view.descendant(withAccessibilityIdentifier: "camera.grid") as? UIButton)
            let library = try XCTUnwrap(controller.view.descendant(withAccessibilityIdentifier: CameraSpotlightTarget.library))
            let shutter = try XCTUnwrap(controller.view.descendant(withAccessibilityIdentifier: "camera.shutter"))
            let shutterHit = try XCTUnwrap(controller.view.descendant(withAccessibilityIdentifier: "camera.shutter.hit"))
            // Top row: face, guidance, grid, then the ratio button.
            // UIKit rounds the segmented control's rendered height to whole points.
            XCTAssertEqual(face.frame.midY, control.frame.midY, accuracy: 0.5)
            XCTAssertEqual(grid.frame.midY, control.frame.midY, accuracy: 0.5)
            XCTAssertLessThan(face.frame.maxX, control.frame.minX)
            XCTAssertLessThan(control.frame.maxX, grid.frame.minX)
            XCTAssertTrue(controller.view.bounds.contains(grid.frame))
            // Bottom row: AI between the reference library and the shutter.
            XCTAssertEqual(ai.frame.midY, shutter.frame.midY, accuracy: 0.5)
            XCTAssertLessThanOrEqual(library.frame.maxX, ai.frame.minX)
            XCTAssertLessThanOrEqual(ai.frame.maxX, shutterHit.frame.minX)
            XCTAssertEqual(control.numberOfSegments, 3)
            XCTAssertEqual(control.selectedSegmentIndex, ManualReferenceGuidanceMode.mask.rawValue)
            XCTAssertTrue(controller.view.bounds.contains(control.frame))
            for other in controller.view.subviews.compactMap({ $0 as? UIControl }) where other !== control {
                XCTAssertFalse(control.frame.intersects(other.frame), "Guidance control overlaps another control at width \(width)")
            }
            for index in 0..<3 { XCTAssertNotNil(control.imageForSegment(at: index)) }
            let image = UIGraphicsImageRenderer(bounds: controller.view.bounds).image { _ in
                controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "camera-guidance-\(Int(width))pt"
            attachment.lifetime = .keepAlways
            add(attachment)
            control.selectedSegmentIndex = ManualReferenceGuidanceMode.none.rawValue
            control.sendActions(for: .valueChanged)
            face.sendActions(for: .touchUpInside)
            let faceValue = face.accessibilityValue
            var changes: [Bool] = []
            controller.onAIAlignmentChanged = { changes.append($0) }
            ai.sendActions(for: .touchUpInside)
            XCTAssertFalse(control.isEnabled)
            XCTAssertEqual(face.accessibilityValue, faceValue)
            controller.setOnboardingPresented(true)
            XCTAssertEqual(ai.accessibilityValue, "On", "Tutorial must not reset AI")
            controller.setOnboardingPresented(false)
            ai.sendActions(for: .touchUpInside)
            XCTAssertTrue(control.isEnabled)
            XCTAssertEqual(control.selectedSegmentIndex, ManualReferenceGuidanceMode.mask.rawValue)
            XCTAssertEqual(face.accessibilityValue, faceValue)
            XCTAssertEqual(changes, [true, false])
        }
    }

    @MainActor
    func testCameraFlipControlAndDoubleTapFitCompactAndModernScreens() throws {
        for size in [CGSize(width: 320, height: 568), CGSize(width: 390, height: 844)] {
            let controller = CameraViewController(referenceStore: ReferenceStore())
            controller.loadViewIfNeeded()
            controller.view.frame = CGRect(origin: .zero, size: size)
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()

            let flip = try XCTUnwrap(
                controller.view.descendant(withAccessibilityIdentifier: "camera.flip")
            )
            let flipButton = try XCTUnwrap(flip as? UIButton)
            let shutterHit = try XCTUnwrap(
                controller.view.descendant(withAccessibilityIdentifier: "camera.shutter.hit")
            )
            let comparison = try XCTUnwrap(
                controller.view.descendant(withAccessibilityIdentifier: "camera.comparison")
            )
            let preview = try XCTUnwrap(
                controller.view.descendant(withAccessibilityIdentifier: "camera.preview")
            )

            XCTAssertGreaterThanOrEqual(flip.bounds.width, 44)
            XCTAssertGreaterThanOrEqual(flip.bounds.height, 44)
            XCTAssertFalse(flipButton.allTargets.isEmpty)
            XCTAssertFalse(flip.frame.intersects(shutterHit.frame))
            XCTAssertFalse(flip.frame.intersects(comparison.frame))
            XCTAssertLessThanOrEqual(flip.frame.maxY, controller.view.bounds.maxY)
            XCTAssertTrue(
                preview.gestureRecognizers?.contains(where: {
                    ($0 as? UITapGestureRecognizer)?.numberOfTapsRequired == 2
                }) == true
            )
        }
    }

    @MainActor
    func testBuiltInTemplatesStaySeparateAndUseExpectedAnalysisModes() {
        let store = ReferenceStore()
        XCTAssertEqual(store.poseTemplateItems.count, 6)
        XCTAssertEqual(store.tableTemplateItems.count, 6)
        XCTAssertEqual(store.hitTemplateItems.count, 12)
        XCTAssertEqual(
            store.poseTemplateItems.map(\.imageLocation),
            BuiltInTemplateCatalog.poseImageNames.map { "bundle:\($0)" }
        )
        XCTAssertEqual(
            store.tableTemplateItems.map(\.imageLocation),
            BuiltInTemplateCatalog.tableImageNames.map { "bundle:\($0)" }
        )
        XCTAssertTrue(store.poseTemplateItems.allSatisfy { $0.analysisMode == .humanBoxes })
        XCTAssertTrue(store.tableTemplateItems.allSatisfy { $0.analysisMode == .noAnalysis })
        XCTAssertEqual(store.poseTemplateItems.map(\.id), BuiltInTemplateCatalog.poseReferenceIDs)
        XCTAssertEqual(store.tableTemplateItems.map(\.id), BuiltInTemplateCatalog.tableReferenceIDs)
        XCTAssertEqual(BuiltInTemplateCatalog.poseCoverImageName, BuiltInTemplateCatalog.poseImageNames[5])
        XCTAssertEqual(BuiltInTemplateCatalog.tableCoverImageName, BuiltInTemplateCatalog.tableImageNames[4])
    }

    @MainActor
    func testRetiredBuiltInReferencesAreNotRestoredFromPersistence() throws {
        let data = try XCTUnwrap("""
        [{
          "id": "saved-hit-whole-body",
          "source": "saved",
          "displayName": "Whole Body",
          "imageLocation": "bundle:pose-whole-body.jpg",
          "isSaved": true,
          "createdAt": 0
        }]
        """.data(using: .utf8))
        let decoded = try JSONDecoder().decode([ReferenceItem].self, from: data)
        XCTAssertTrue(decoded.allSatisfy(\.isSaved))
        XCTAssertTrue(decoded.contains { $0.id == "saved-hit-whole-body" })
        XCTAssertTrue(BuiltInTemplateCatalog.retiredReferenceIDs.contains("hit-whole-body"))
    }

    @MainActor
    func testDeletingInMemoryReferenceRemovesOnlyMemoryAndSelection() async throws {
        let store = ReferenceStore()
        let originalSelection = store.selected
        defer { store.select(originalSelection) }

        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let item = try await store.importLocalImage(image)
        store.select(item)

        store.delete(item)

        XCTAssertFalse(store.localItems.contains { $0.id == item.id })
        XCTAssertFalse(store.libraryItems.contains { $0.id == item.id })
        XCTAssertNil(store.image(for: item))
        XCTAssertNil(store.selected)
    }

    @MainActor
    func testPhotosPickerReferenceStaysInMemoryUntilExplicitlySaved() async throws {
        let store = ReferenceStore()
        let originalSelection = store.selected
        defer { store.select(originalSelection) }

        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let item = try await store.makeInMemoryReference(image)
        store.select(item)

        XCTAssertTrue(item.imageLocation.hasPrefix("memory:"))
        XCTAssertFalse(store.localItems.contains { $0.id == item.id })
        XCTAssertTrue(store.libraryItems.contains { $0.id == item.id })
        XCTAssertNotNil(store.image(for: item))
    }

    @MainActor
    func testInMemoryLibraryCapsAtTenAndPreservesCurrentReference() async throws {
        let store = ReferenceStore()
        let originalSelection = store.selected
        let originalLocalItems = UserDefaults.standard.data(forKey: "firstgram.localReferenceItems")
        defer {
            store.select(originalSelection)
            if let originalLocalItems {
                UserDefaults.standard.set(originalLocalItems, forKey: "firstgram.localReferenceItems")
            } else {
                UserDefaults.standard.removeObject(forKey: "firstgram.localReferenceItems")
            }
        }
        UserDefaults.standard.removeObject(forKey: "firstgram.localReferenceItems")

        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let first = try await store.makeInMemoryReference(image)
        store.select(first)
        var items = [first]
        for _ in 0..<10 {
            items.append(try await store.makeInMemoryReference(image))
        }

        XCTAssertEqual(store.libraryItems.count, ReferenceStore.maxInMemoryLibraryItems)
        XCTAssertTrue(store.libraryItems.contains { $0.id == first.id })
        XCTAssertFalse(store.libraryItems.contains { $0.id == items[1].id })
        XCTAssertEqual(store.selected?.id, first.id)
    }

    @MainActor
    func testSavedPhotoPersistsOnlyPhotoAssetIdentifier() async throws {
        let originalOwner = UserDefaults.standard.object(forKey: "firstgram.localReferenceOwnerID")
        defer { UserDefaults.standard.set(originalOwner, forKey: "firstgram.localReferenceOwnerID") }
        let originalLocalItems = UserDefaults.standard.data(forKey: "firstgram.localReferenceItems")
        defer {
            if let originalLocalItems {
                UserDefaults.standard.set(originalLocalItems, forKey: "firstgram.localReferenceItems")
            } else {
                UserDefaults.standard.removeObject(forKey: "firstgram.localReferenceItems")
            }
        }
        UserDefaults.standard.removeObject(forKey: "firstgram.localReferenceItems")

        let store = ReferenceStore()
        store.updateSocialBookmarkSession(userID: UUID())
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let item = try await store.makeInMemoryReference(
            image,
            photoAssetLocalIdentifier: "asset-library-id"
        )
        store.toggleSaved(item)

        XCTAssertEqual(store.savedItems.count, 1)
        XCTAssertEqual(store.savedItems.first?.imageLocation, "photo:asset-library-id")
        XCTAssertTrue(store.libraryItems.isEmpty)
        XCTAssertEqual(
            try? JSONDecoder().decode(
                [ReferenceItem].self,
                from: XCTUnwrap(UserDefaults.standard.data(forKey: "firstgram.localReferenceItems"))
            ).first?.imageLocation,
            "photo:asset-library-id"
        )
    }

    @MainActor
    func testSavedSharedReferencePersistsOnlySupabasePhotoIdentifier() async throws {
        let originalLocalItems = UserDefaults.standard.data(forKey: "firstgram.localReferenceItems")
        defer {
            if let originalLocalItems {
                UserDefaults.standard.set(originalLocalItems, forKey: "firstgram.localReferenceItems")
            } else {
                UserDefaults.standard.removeObject(forKey: "firstgram.localReferenceItems")
            }
        }
        UserDefaults.standard.removeObject(forKey: "firstgram.localReferenceItems")

        let store = ReferenceStore()
        store.updateSocialBookmarkSession(userID: UUID())
        let postID = UUID()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.systemPurple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let item = try await store.cacheSocialReference(
            image,
            postID: postID,
            templateRevision: 2
        )
        store.toggleSaved(item)

        let saved = try XCTUnwrap(store.savedItems.first)
        XCTAssertEqual(saved.sourcePostID, postID)
        XCTAssertEqual(saved.sourceTemplateRevision, 2)
        XCTAssertEqual(saved.imageLocation, "social:\(postID.uuidString.lowercased())")
        XCTAssertNil(store.image(for: saved))
    }

    @MainActor
    func testSavedSharedReferenceKeepsIDWhenImageProviderFails() async throws {
        let originalLocalItems = UserDefaults.standard.data(forKey: "firstgram.localReferenceItems")
        defer {
            if let originalLocalItems {
                UserDefaults.standard.set(originalLocalItems, forKey: "firstgram.localReferenceItems")
            } else {
                UserDefaults.standard.removeObject(forKey: "firstgram.localReferenceItems")
            }
        }
        UserDefaults.standard.removeObject(forKey: "firstgram.localReferenceItems")

        let store = ReferenceStore()
        store.updateSocialBookmarkSession(userID: UUID())
        let postID = UUID()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let item = try await store.cacheSocialReference(
            image,
            postID: postID,
            templateRevision: 1
        )
        store.toggleSaved(item)
        let saved = try XCTUnwrap(store.savedItems.first)
        store.socialReferenceImageProvider = { _, _ in .failed }

        let result = await store.loadImage(for: saved)

        if case .failed = result {
            XCTAssertTrue(true)
        } else {
            XCTFail("A failed image provider must not be treated as an unavailable photo")
        }
        XCTAssertTrue(store.savedItems.contains { $0.id == saved.id })
    }

    func testLocationBuildingAndPersonDisablesAnalysis() {
        XCTAssertFalse(
            ReferenceAnalysisPolicy.runsLiveHumanDetection(
                for: .locationBuildingAndPerson
            )
        )
        XCTAssertFalse(
            ReferenceAnalysisPolicy.runsAutomaticAlignment(
                for: .locationBuildingAndPerson
            )
        )
    }

    func testPhotoAspectOptionsContainFiveCommonRatios() {
        XCTAssertEqual(PhotoAspectOption.allCases.count, 5)
        XCTAssertEqual(
            PhotoAspectOption.allCases.map(\.title),
            ["16:9", "4:3", "3:2", "5:4", "1:1"]
        )
    }

    func testReferenceAspectUsesExactImageRatioAndFallsBackToPortraitFourThree() {
        XCTAssertEqual(
            PhotoFramingGeometry.referenceAspectRatio(
                imageSize: CGSize(width: 1117, height: 1409)
            ),
            1117 / 1409,
            accuracy: 0.000001
        )
        XCTAssertEqual(
            PhotoFramingGeometry.referenceAspectRatio(imageSize: nil),
            3 / 4,
            accuracy: 0.000001
        )
    }

    func testManualRatiosResolveForPortraitCapture() {
        XCTAssertEqual(
            PhotoAspectOption.ratio16x9.resolvedAspectRatio(),
            9 / 16,
            accuracy: 0.000001
        )
        XCTAssertEqual(
            PhotoAspectOption.ratio4x3.resolvedAspectRatio(),
            3 / 4,
            accuracy: 0.000001
        )
        XCTAssertEqual(
            PhotoAspectOption.ratio3x2.resolvedAspectRatio(),
            2 / 3,
            accuracy: 0.000001
        )
        XCTAssertEqual(
            PhotoAspectOption.ratio5x4.resolvedAspectRatio(),
            4 / 5,
            accuracy: 0.000001
        )
        XCTAssertEqual(
            PhotoAspectOption.square.resolvedAspectRatio(),
            1,
            accuracy: 0.000001
        )
    }

    func testOutputFrameIsCenteredAndUsesRequestedRatio() {
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let square = PhotoFramingGeometry.outputFrame(in: bounds, aspectRatio: 1)
        XCTAssertEqual(square, CGRect(x: 0, y: 227, width: 390, height: 390))

        let portrait = PhotoFramingGeometry.outputFrame(
            in: bounds,
            aspectRatio: 9 / 16
        )
        XCTAssertEqual(portrait.midX, bounds.midX, accuracy: 0.0001)
        XCTAssertEqual(portrait.midY, bounds.midY, accuracy: 0.0001)
        XCTAssertEqual(portrait.width / portrait.height, 9 / 16, accuracy: 0.0001)

        let landscape = PhotoFramingGeometry.outputFrame(
            in: bounds,
            aspectRatio: 16 / 9
        )
        XCTAssertEqual(landscape.width / landscape.height, 16 / 9, accuracy: 0.0001)
    }

    func testCropEditorFitsTheWholeSourceBeforeApplyingCropShade() {
        let available = CGRect(x: 16, y: 120, width: 358, height: 600)
        let fitted = PhotoFramingGeometry.aspectFitFrame(
            imageSize: CGSize(width: 1600, height: 1200),
            in: available
        )
        XCTAssertEqual(fitted.width, available.width, accuracy: 0.0001)
        XCTAssertEqual(fitted.height, available.width * 3 / 4, accuracy: 0.0001)
        XCTAssertEqual(fitted.midX, available.midX, accuracy: 0.0001)
        XCTAssertEqual(fitted.midY, available.midY, accuracy: 0.0001)

        let crop = PhotoFramingGeometry.outputFrame(
            in: fitted,
            aspectRatio: 1
        )
        XCTAssertTrue(fitted.contains(crop))
        XCTAssertEqual(crop.width, crop.height, accuracy: 0.0001)
    }

    func testCenteredCropUsesMaximumSourceAreaAtTargetRatio() {
        XCTAssertEqual(
            PhotoFramingGeometry.centeredCropRect(
                imageSize: CGSize(width: 1200, height: 1600),
                outputAspectRatio: 1
            ),
            CGRect(x: 0, y: 0.125, width: 1, height: 0.75)
        )
        XCTAssertEqual(
            PhotoFramingGeometry.centeredCropRect(
                imageSize: CGSize(width: 1600, height: 1200),
                outputAspectRatio: 1
            ),
            CGRect(x: 0.125, y: 0, width: 0.75, height: 1)
        )
    }

    func testCropRectClampsWithoutExposingEmptyPixels() {
        XCTAssertEqual(
            PhotoFramingGeometry.clampedCropRect(
                CGRect(x: -0.2, y: 0.8, width: 0.6, height: 0.4)
            ),
            CGRect(x: 0, y: 0.6, width: 0.6, height: 0.4)
        )
    }

    func testReferenceFramingPersistsPerReferenceAndRatio() throws {
        let suiteName = "ReferenceFramingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let storageKey = "framing"
        let crop = CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.56)

        let writer = ReferenceFramingStore(defaults: defaults, storageKey: storageKey)
        writer.setCrop(crop, referenceKey: "photo-a", option: .ratio5x4)
        writer.setSelection(ReferenceCropSelection(cropRect: crop, angle: 37.5), referenceKey: "photo-a", option: .ratio5x4)

        let reader = ReferenceFramingStore(defaults: defaults, storageKey: storageKey)
        XCTAssertEqual(
            reader.storedCrop(referenceKey: "photo-a", option: .ratio5x4),
            crop
        )
        XCTAssertNil(
            reader.storedCrop(referenceKey: "photo-a", option: .square)
        )
        XCTAssertNil(
            reader.storedCrop(referenceKey: "photo-b", option: .ratio5x4)
        )
        XCTAssertEqual(
            reader.selection(referenceKey: "photo-a", option: .ratio5x4, imageSize: CGSize(width: 1200, height: 1600), outputAspectRatio: 4 / 5).angle,
            37.5
        )
        XCTAssertEqual(
            reader.selection(referenceKey: "photo-a", option: .square, imageSize: CGSize(width: 1200, height: 1200), outputAspectRatio: 1).angle,
            0
        )
    }

    func testReferenceRotationCoordinateMappingRoundTrips() {
        let imageSize = CGSize(width: 1600, height: 900)
        for angle: CGFloat in [-180, -90, -10, 0, 10, 90, 180] {
            let source = CGPoint(x: 0.37, y: 0.61)
            let rotated = PhotoFramingGeometry.rotatedCanvasPoint(fromSourcePoint: source, imageSize: imageSize, angle: angle)
            let restored = PhotoFramingGeometry.sourcePoint(fromRotatedCanvasPoint: rotated, imageSize: imageSize, angle: angle)
            XCTAssertEqual(restored.x, source.x, accuracy: 0.00001, "angle=\(angle)")
            XCTAssertEqual(restored.y, source.y, accuracy: 0.00001, "angle=\(angle)")
        }
    }

    func testReferenceCropSelectionMapsEffectivePointsThroughRotation() throws {
        let imageSize = CGSize(width: 1600, height: 2400)
        let selection = ReferenceCropSelection(cropRect: CGRect(x: 0.12, y: 0.08, width: 0.76, height: 0.84), angle: 37)
        let effective = CGPoint(x: 0.43, y: 0.58)
        let source = PhotoFramingGeometry.sourcePoint(fromEffectivePoint: effective, framing: selection, imageSize: imageSize)
        let restored = try XCTUnwrap(PhotoFramingGeometry.effectivePoint(fromSourcePoint: source, framing: selection, imageSize: imageSize))
        XCTAssertEqual(restored.x, effective.x, accuracy: 0.00001)
        XCTAssertEqual(restored.y, effective.y, accuracy: 0.00001)
    }

    func testReferenceFramingLegacyArchiveDefaultsToZeroRotation() throws {
        let suiteName = "ReferenceFramingLegacyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let crop = CGRect(x: 0.15, y: 0.2, width: 0.65, height: 0.6)
        let encoded = try JSONEncoder().encode(ReferenceFramingArchive(
            cropsByReference: ["photo": [PhotoAspectOption.square.rawValue: crop]]
        ))
        var legacyObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyObject.removeValue(forKey: "anglesByReference")
        defaults.set(try JSONSerialization.data(withJSONObject: legacyObject), forKey: "framing")

        let reader = ReferenceFramingStore(defaults: defaults, storageKey: "framing")
        let selection = reader.selection(
            referenceKey: "photo",
            option: .square,
            imageSize: CGSize(width: 1000, height: 1000),
            outputAspectRatio: 1
        )
        XCTAssertEqual(selection.cropRect, crop)
        XCTAssertEqual(selection.angle, 0)
    }

    func testReferenceImageRotationExpandsCanvasWithoutEmptyCorners() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 60)).image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 60))
        }
        let rotated = try XCTUnwrap(ReferenceImageCropper.rotated(image, angle: 90))
        XCTAssertEqual(rotated.size.width, 60, accuracy: 1)
        XCTAssertEqual(rotated.size.height, 120, accuracy: 1)
        let alphaInfo = try XCTUnwrap(rotated.cgImage).alphaInfo
        XCTAssertNotEqual(alphaInfo, .none)
        XCTAssertNotEqual(alphaInfo, .noneSkipFirst)
        XCTAssertNotEqual(alphaInfo, .noneSkipLast)
    }

    func testManualReferenceFramePersistsPerAccountAndReference() throws {
        let suiteName = "ManualReferenceFrameTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let storageKey = "frames"
        let firstAccount = UUID()
        let secondAccount = UUID()
        let frame = CGRect(x: 0.12, y: 0.2, width: 0.45, height: 0.6)
        let anchor = CGPoint(x: 0.37, y: 0.49)

        let writer = ManualReferenceFrameStore(defaults: defaults, storageKey: storageKey)
        writer.setFrame(frame, referenceID: "photo-a", userID: firstAccount, angle: 37.5, anchor: anchor)
        writer.setFrame(CGRect(x: -0.2, y: 0.8, width: 0.7, height: 0.4), referenceID: "photo-b", userID: secondAccount)

        let reader = ManualReferenceFrameStore(defaults: defaults, storageKey: storageKey)
        XCTAssertEqual(reader.frame(referenceID: "photo-a", userID: firstAccount), frame)
        XCTAssertEqual(reader.angle(referenceID: "photo-a", userID: firstAccount), 37.5)
        XCTAssertEqual(reader.anchor(referenceID: "photo-a", userID: firstAccount), anchor)
        XCTAssertEqual(reader.angle(referenceID: "photo-a", userID: secondAccount), 0)
        XCTAssertNil(reader.frame(referenceID: "photo-a", userID: secondAccount))
        XCTAssertEqual(
            reader.frame(referenceID: "photo-b", userID: secondAccount),
            CGRect(x: 0, y: 0.6, width: 0.7, height: 0.4)
        )

        reader.clearFrame(referenceID: "photo-a", userID: firstAccount)
        XCTAssertNil(reader.frame(referenceID: "photo-a", userID: firstAccount))
        XCTAssertNil(reader.anchor(referenceID: "photo-a", userID: firstAccount))
        XCTAssertEqual(reader.angle(referenceID: "photo-a", userID: firstAccount), 0)
    }

    func testLegacyManualReferenceFrameArchiveDefaultsAngleToZero() throws {
        struct LegacyArchive: Encodable {
            let framesByAccount: [String: [String: CGRect]]
        }
        let suiteName = "LegacyManualReferenceFrameTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let userID = UUID()
        let frame = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        let data = try JSONEncoder().encode(LegacyArchive(
            framesByAccount: [userID.uuidString.lowercased(): ["photo": frame]]
        ))
        defaults.set(data, forKey: "legacy")

        let store = ManualReferenceFrameStore(defaults: defaults, storageKey: "legacy")
        XCTAssertEqual(store.frame(referenceID: "photo", userID: userID), frame)
        XCTAssertEqual(store.angle(referenceID: "photo", userID: userID), 0)
    }

    func testRotatedReferenceFrameFitsImageAndUsesTrueCorners() {
        let rect = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.5)
        let imageSize = CGSize(width: 1200, height: 1600)
        let fitted = PhotoFramingGeometry.fittingRotatedFrame(rect, angle: 45, imageSize: imageSize)
        let corners = PhotoFramingGeometry.rotatedCorners(
            for: fitted, angle: .pi / 4, imageSize: imageSize
        )
        XCTAssertGreaterThanOrEqual(fitted.minX, 0)
        XCTAssertGreaterThanOrEqual(fitted.minY, 0)
        XCTAssertLessThanOrEqual(fitted.maxX, 1)
        XCTAssertLessThanOrEqual(fitted.maxY, 1)
        XCTAssertTrue(corners.allSatisfy { (0...1).contains($0.x) && (0...1).contains($0.y) })
        XCTAssertNotEqual(corners[0], corners[1])
    }

    func testReferenceImageCropProducesRequestedAspect() throws {
        let source = UIGraphicsImageRenderer(
            size: CGSize(width: 1200, height: 1600)
        ).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 1600))
        }
        let cropRect = PhotoFramingGeometry.centeredCropRect(
            imageSize: source.size,
            outputAspectRatio: 1
        )
        let output = try XCTUnwrap(
            ReferenceImageCropper.crop(source, normalizedRect: cropRect)
        )
        XCTAssertEqual(output.size.width / output.size.height, 1, accuracy: 0.001)
    }

    func testPostPreparationPreservesCameraResolutionAcrossBothImportPaths() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let source = UIGraphicsImageRenderer(
            size: CGSize(width: 3024, height: 4032), format: format
        ).image { context in
            UIColor.gray.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 3024, height: 4032))
        }
        let data = try XCTUnwrap(source.jpegData(compressionQuality: 1))
        let imported = try await PhotoImportPipeline.prepare(data)
        let draft = try SocialMediaProcessor.draft(from: source, location: nil)
        for (jpeg, width, height) in [
            (imported.fullJPEG, imported.pixelWidth, imported.pixelHeight),
            (draft.fullJPEG, draft.pixelWidth, draft.pixelHeight)
        ] {
            let decoded = try XCTUnwrap(UIImage(data: jpeg)?.cgImage)
            XCTAssertEqual(width, 3024)
            XCTAssertEqual(height, 4032)
            XCTAssertEqual(decoded.width, width)
            XCTAssertEqual(decoded.height, height)
            XCTAssertLessThan(jpeg.count, 15_000_000)
        }
    }

    func testCapturedLibraryResourcePreservesUneditedCameraBytes() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 800), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 800))
        }
        let original = try XCTUnwrap(image.jpegData(compressionQuality: 0.97))
        let resource = try XCTUnwrap(CapturedPhotoResource.make(from: original, outputAspectRatio: 0.75))
        XCTAssertEqual(resource.data, original)
    }

    func testTallPreviewDoesNotCropFourByThreeCameraPhoto() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 800), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 800))
        }
        let original = try XCTUnwrap(image.jpegData(compressionQuality: 0.95))
        let resource = try XCTUnwrap(CapturedPhotoResource.make(from: original, outputAspectRatio: 3 / 4))
        XCTAssertEqual(resource.data, original)
        XCTAssertEqual(resource.image.cgImage?.width, 600)
        XCTAssertEqual(resource.image.cgImage?.height, 800)
    }

    func testSavedPhotoOrientationMatchesPreviewForEveryExifOrientation() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sourceImage = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 80), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 30, height: 80))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 30, y: 0, width: 30, height: 80))
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 20))
        }
        // Render both UIKit's oriented source and the saved file into the same
        // RGBA bitmap; the asymmetry detects reflections and double rotations.
        func samples(_ image: UIImage) throws -> [UInt8] {
            let rendered = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80), format: format).image { _ in
                let scale = max(80 / image.size.width, 80 / image.size.height)
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                image.draw(in: CGRect(x: (80 - size.width) / 2, y: (80 - size.height) / 2, width: size.width, height: size.height))
            }
            var bytes = [UInt8](repeating: 0, count: 80 * 80 * 4)
            let pixels = try XCTUnwrap(rendered.cgImage)
            bytes.withUnsafeMutableBytes { buffer in
                let context = CGContext(data: buffer.baseAddress, width: 80, height: 80, bitsPerComponent: 8,
                                        bytesPerRow: 80 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.draw(pixels, in: CGRect(x: 0, y: 0, width: 80, height: 80))
            }
            // Sample solid interiors, not color boundaries whose interpolation
            // differs between UIKit downsampling and Core Image cropping.
            return [(8, 8), (72, 8), (8, 72), (72, 72)].flatMap { x, y in
                Array(bytes[((y * 80 + x) * 4)..<((y * 80 + x) * 4 + 4)])
            }
        }
        for orientation in 1...8 {
            let data = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(sourceImage.cgImage),
                                      [kCGImagePropertyOrientation: orientation,
                                       kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let expected = try XCTUnwrap(UIImage(data: data as Data))
            for cropped in [false, true] {
                let ratio = cropped ? 1 : expected.size.width / expected.size.height
                let resource = try XCTUnwrap(CapturedPhotoResource.make(from: data as Data, outputAspectRatio: ratio))
                let saved = try XCTUnwrap(UIImage(data: resource.data))
                let expectedBytes = try samples(expected)
                let savedBytes = try samples(saved)
                let previewBytes = try samples(resource.image)
                for index in expectedBytes.indices {
                    XCTAssertEqual(Double(savedBytes[index]), Double(expectedBytes[index]), accuracy: 16,
                                   "EXIF \(orientation), cropped \(cropped), sample \(index)")
                    XCTAssertEqual(previewBytes[index], savedBytes[index])
                }
            }
        }
    }

    func testCapturedLibraryResourceKeepsFullCroppedResolutionLosslessly() throws {
        let source = CIImage(color: CIColor(red: 0.25, green: 0.5, blue: 0.75))
            .cropped(to: CGRect(x: 0, y: 0, width: 4500, height: 6000))
        let pixels = try XCTUnwrap(CIContext().createCGImage(source, from: source.extent))
        let original = try XCTUnwrap(UIImage(cgImage: pixels).pngData())
        let resource = try XCTUnwrap(CapturedPhotoResource.make(from: original, outputAspectRatio: 1))
        XCTAssertEqual(Array(resource.data.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
        let decoded = try XCTUnwrap(UIImage(data: resource.data)?.cgImage)
        XCTAssertEqual(decoded.width, 4500)
        XCTAssertEqual(decoded.height, 4500)
        XCTAssertEqual(decoded.dataProvider?.data as Data?, resource.image.cgImage?.dataProvider?.data as Data?)
    }

    func testPhotoTransformerProducesSelectedOutputRatio() throws {
        let source = CIImage(
            color: CIColor(red: 1, green: 0, blue: 0)
        ).cropped(to: CGRect(x: 0, y: 0, width: 1200, height: 1600))
        let ratios: [CGFloat] = [
            CGFloat(9) / 16,
            CGFloat(3) / 4,
            CGFloat(2) / 3,
            CGFloat(4) / 5,
            1
        ]
        for ratio in ratios {
            let output = try XCTUnwrap(PhotoTransformer.crop(orientedImage: source, outputAspectRatio: ratio))
            XCTAssertEqual(
                CGFloat(output.width) / CGFloat(output.height),
                ratio,
                accuracy: 0.002
            )
        }
    }

    func testPhotoTransformerCropsOnlyToSelectedRatio() throws {
        let source = CIImage(
            color: CIColor(red: 1, green: 0, blue: 0)
        ).cropped(to: CGRect(x: 0, y: 0, width: 3000, height: 4000))
        let output = try XCTUnwrap(PhotoTransformer.crop(orientedImage: source, outputAspectRatio: 1))
        XCTAssertEqual(output.width, output.height)
        XCTAssertEqual(output.width, 3000)
    }

    func testLiveBoxMappingUsesCompositionFrameCoordinates() {
        let preview = CGRect(x: 0, y: 0, width: 390, height: 844)
        let composition = PhotoFramingGeometry.outputFrame(
            in: preview,
            aspectRatio: 1
        )
        let normalized = PhotoFramingGeometry.normalizedRect(
            composition,
            relativeTo: composition
        )
        XCTAssertEqual(
            normalized,
            CGRect(x: 0, y: 0, width: 1, height: 1)
        )
    }

    func testInstagramPermalinkCanonicalizesAndDropsTrackingParameters() throws {
        let permalink = try XCTUnwrap(
            InstagramPermalink(
                "https://instagram.com/reel/Ab_12-z/?utm_source=share"
            )
        )
        XCTAssertEqual(
            permalink.url.absoluteString,
            "https://www.instagram.com/reel/Ab_12-z/"
        )
    }

    func testInstagramPermalinkRejectsLookalikeHostsAndProfiles() {
        XCTAssertNil(
            InstagramPermalink("https://instagram.com.example.com/p/Abc/")
        )
        XCTAssertNil(
            InstagramPermalink("https://www.instagram.com/example/")
        )
    }

    func testInstagramEmbedUsesOfficialCaptionedEmbed() throws {
        let permalink = try XCTUnwrap(
            InstagramPermalink("https://www.instagram.com/p/Abc123/")
        )
        XCTAssertTrue(
            permalink.embedHTML.contains(
                "https://www.instagram.com/embed.js"
            )
        )
        XCTAssertTrue(permalink.embedHTML.contains("data-instgrm-captioned"))
        XCTAssertTrue(
            permalink.embedHTML.contains(
                "data-instgrm-permalink=\"\(permalink.url.absoluteString)\""
            )
        )
    }

    func testInstagramHumanBoxesConvertToTopLeftAndDiscardTinyDuplicates() {
        let large = CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.7)
        let duplicate = CGRect(x: 0.21, y: 0.11, width: 0.49, height: 0.69)
        let tiny = CGRect(x: 0.01, y: 0.01, width: 0.05, height: 0.05)
        let retained = InstagramHumanBoxMapper.retainedRectangles(
            fromVisionRects: [duplicate, tiny, large]
        )

        XCTAssertEqual(retained.count, 1)
        XCTAssertEqual(retained[0].minX, 0.2, accuracy: 0.0001)
        XCTAssertEqual(retained[0].minY, 0.2, accuracy: 0.0001)
        XCTAssertEqual(retained[0].width, 0.5, accuracy: 0.0001)
        XCTAssertEqual(retained[0].height, 0.7, accuracy: 0.0001)
    }

    func testSocialProfileOverviewDecodesRealCounts() throws {
        let data = try XCTUnwrap(
            """
            [{
              "id":"11111111-1111-1111-1111-111111111111",
              "handle":"camera.user",
              "display_name":"Camera User",
              "bio":"Real profile",
              "avatar_path":null,
              "post_count":4,
              "flower_count":27,
              "follower_count":9,
              "viewer_following":true
            }]
            """.data(using: .utf8)
        )
        let overview = try XCTUnwrap(
            JSONDecoder().decode([SocialProfileOverview].self, from: data).first
        )

        XCTAssertEqual(overview.profile.handle, "camera.user")
        XCTAssertEqual(overview.postCount, 4)
        XCTAssertEqual(overview.flowerCount, 27)
        XCTAssertEqual(overview.followerCount, 9)
        XCTAssertTrue(overview.viewerFollowing)
    }

    func testSocialProfileOverviewDecodesProfileLinkAndOldRows() throws {
        let data = try XCTUnwrap(
            """
            [{
              "id":"11111111-1111-1111-1111-111111111111",
              "handle":"linked","display_name":null,"bio":null,"avatar_path":null,
              "post_count":0,"flower_count":0,"follower_count":0,"viewer_following":false,
              "link_title":"Portfolio","link_url":"https://example.com/work"
            },{
              "id":"22222222-2222-2222-2222-222222222222",
              "handle":"legacy","display_name":null,"bio":null,"avatar_path":null,
              "post_count":0,"flower_count":0,"follower_count":0,"viewer_following":false
            }]
            """.data(using: .utf8)
        )
        let overviews = try JSONDecoder().decode([SocialProfileOverview].self, from: data)

        XCTAssertEqual(overviews[0].linkTitle, "Portfolio")
        XCTAssertEqual(overviews[0].link?.absoluteString, "https://example.com/work")
        XCTAssertNil(overviews[1].linkTitle)
        XCTAssertNil(overviews[1].link)
    }

    func testProfileLinkPolicyMatchesBackendCases() throws {
        // Same fixture as supabase/tests/edge_helpers_node.test.mjs.
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("supabase/tests/fixtures/profile_link_url_cases.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture))
        let cases = try XCTUnwrap((object as? [String: Any])?["cases"] as? [[String: String]])
        XCTAssertGreaterThanOrEqual(cases.count, 40)
        for testCase in cases {
            let input = try XCTUnwrap(testCase["input"])
            let expected = try XCTUnwrap(testCase["expected"])
            let actual = ProfileLinkPolicy.normalizedURL(input)?.absoluteString
            let label = String(input.prefix(80))
            switch expected {
            case "invalid", "empty":
                XCTAssertNil(actual, label)
            default:
                XCTAssertEqual(actual, expected, label)
                XCTAssertEqual(
                    ProfileLinkPolicy.normalizedURL(expected)?.absoluteString, expected,
                    "idempotent \(label)"
                )
            }
        }
    }

    func testProfileLinkPolicyDisplayAndTitleLimits() {
        XCTAssertEqual(
            ProfileLinkPolicy.displayText(for: URL(string: "https://www.example.com/work/")!),
            "example.com/work"
        )
        XCTAssertEqual(
            ProfileLinkPolicy.limitedTitle(String(repeating: "字", count: 51)),
            String(repeating: "字", count: 50)
        )
    }

    func testActivityTimestampShowsEnglishDateAndTimeRegardlessOfRegion() throws {
        let date = Date(timeIntervalSince1970: 1_792_641_120) // 2026-10-22 03:52 UTC
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))

        XCTAssertEqual(ActivityCopy.timestamp(date, timeZone: taipei), "10.22.2026 11:52 AM")
        XCTAssertEqual(
            ActivityCopy.timestamp(date.addingTimeInterval(6 * 3600), timeZone: taipei),
            "10.22.2026 5:52 PM"
        )
    }

    func testFollowResultDecodesServerReconciliation() throws {
        let data = try XCTUnwrap(
            #"{"active":false,"count":12}"#.data(using: .utf8)
        )
        let result = try JSONDecoder().decode(FollowResult.self, from: data)

        XCTAssertFalse(result.active)
        XCTAssertEqual(result.count, 12)
    }

    func testSupabasePostIdentifierUsesLowercaseUUIDs() throws {
        let id = try XCTUnwrap(UUID(uuidString: "84A38A6D-C3A6-4493-8313-37C79562A60D"))

        XCTAssertEqual(
            SupabasePostIdentifier.storageComponent(id),
            "84a38a6d-c3a6-4493-8313-37c79562a60d"
        )
    }

    func testPostDraftDiskStoreSeparatesUsersAndDeletesLegacyFiles() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let store = PostDraftDiskStore(baseDirectoryURL: rootURL)
        let firstUserID = UUID()
        let secondUserID = UUID()
        let firstDraft = postDraft()
        let secondDraft = postDraft()

        store.save([firstDraft], for: firstUserID)
        store.save([secondDraft], for: secondUserID)

        XCTAssertEqual(store.load(for: firstUserID).map(\.id), [firstDraft.id])
        XCTAssertEqual(store.load(for: secondUserID).map(\.id), [secondDraft.id])
        XCTAssertNotEqual(
            store.fileURL(for: firstUserID),
            store.fileURL(for: secondUserID)
        )
        let firstFileURL = try XCTUnwrap(store.fileURL(for: firstUserID))
        let resourceValues = try firstFileURL
            .deletingLastPathComponent()
            .resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        let legacyURL = rootURL.appendingPathComponent("firstgram-post-drafts.json")
        let backupURL = rootURL.appendingPathComponent("firstgram-post-drafts.json.backup")
        try Data([1]).write(to: legacyURL)
        try Data([2]).write(to: backupURL)
        store.deleteLegacyFiles()

        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))
        XCTAssertEqual(store.load(for: firstUserID).map(\.id), [firstDraft.id])
    }

    func testPostDraftDiskStoreUpgradesLegacyArrayJSON() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let store = PostDraftDiskStore(baseDirectoryURL: rootURL)
        let userID = UUID()
        let draft = postDraft()
        store.save([draft], for: userID)
        let fileURL = try XCTUnwrap(store.fileURL(for: userID))
        try JSONEncoder().encode([draft]).write(to: fileURL, options: .atomic)

        let state = store.loadState(for: userID)

        XCTAssertEqual(state.version, PostDraftDiskState.currentVersion)
        XCTAssertEqual(state.drafts.map(\.id), [draft.id])
        XCTAssertTrue(state.serverAcceptedDraftIDs.isEmpty)
    }

    func testPostDraftDiskStorePersistsAcceptedIDsPerUser() {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let store = PostDraftDiskStore(baseDirectoryURL: rootURL)
        let firstUserID = UUID()
        let secondUserID = UUID()
        let firstDraft = postDraft()
        let secondDraft = postDraft()

        store.save(
            PostDraftDiskState(
                drafts: [firstDraft],
                serverAcceptedDraftIDs: [firstDraft.id, UUID()]
            ),
            for: firstUserID
        )
        store.save(
            PostDraftDiskState(drafts: [secondDraft]),
            for: secondUserID
        )

        XCTAssertEqual(
            store.loadState(for: firstUserID).serverAcceptedDraftIDs,
            [firstDraft.id]
        )
        XCTAssertTrue(
            store.loadState(for: secondUserID).serverAcceptedDraftIDs.isEmpty
        )
    }

    func testKitDraftDiskStoreStaysLocalSeparatesUsersAndDeletesDrafts() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let store = KitDraftDiskStore(baseDirectoryURL: rootURL)
        let firstUserID = UUID()
        let secondUserID = UUID()
        let firstDraft = kitDraft(title: "First")
        let secondDraft = kitDraft(title: "Second")

        store.save([firstDraft], for: firstUserID)
        store.save([secondDraft], for: secondUserID)

        XCTAssertEqual(store.load(for: firstUserID).map(\.title), ["First"])
        XCTAssertEqual(store.load(for: secondUserID).map(\.title), ["Second"])

        XCTAssertNotEqual(store.fileURL(for: firstUserID), store.fileURL(for: secondUserID))

        let firstFileURL = try XCTUnwrap(store.fileURL(for: firstUserID))
        let resourceValues = try firstFileURL
            .deletingLastPathComponent()
            .resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        store.save([], for: firstUserID)
        XCTAssertTrue(store.load(for: firstUserID).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstFileURL.path))
        XCTAssertEqual(store.load(for: secondUserID).map(\.title), ["Second"])

        store.save([firstDraft], for: firstUserID)
        store.delete(for: firstUserID)
        XCTAssertTrue(store.load(for: firstUserID).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstFileURL.path))
        XCTAssertEqual(store.load(for: secondUserID).map(\.title), ["Second"])
    }

    @MainActor
    func testBoundedRemoteMediaLoaderNormalizesJPEGAndRejectsUnsafeResponses() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: 3200, height: 1600),
            format: format
        ).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(origin: .zero, size: CGSize(width: 3200, height: 1600)))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 1))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RemoteMediaURLProtocol.self]
        let loader = BoundedRemoteMediaLoader(
            allowedHost: "media.example",
            sessionConfiguration: configuration
        )
        let url = URL(string: "https://media.example/photo.jpg")!

        RemoteMediaURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "image/jpeg"]
            )!
            return (response, jpeg)
        }
        defer { RemoteMediaURLProtocol.handler = nil }

        let displayed = try await loader.loadImage(from: url)
        let original = try XCTUnwrap(UIImage(data: jpeg))
        XCTAssertEqual(displayed.cgImage?.width, 3200)
        XCTAssertEqual(displayed.cgImage?.height, 1600)
        XCTAssertEqual(displayed.pngData(), original.pngData(), "Displaying a downloaded photo must not re-encode or discard source pixels")

        let normalized = try await loader.loadNormalizedJPEG(from: url)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(normalized as CFData, nil))
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?
        )
        XCTAssertLessThanOrEqual(
            (properties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue ?? .max,
            RemoteMediaLimits.firstgram.maximumDimension
        )

        RemoteMediaURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "text/html"]
            )!
            return (response, Data("not an image".utf8))
        }
        do {
            _ = try await loader.loadNormalizedJPEG(from: url)
            XCTFail("text response must be rejected")
        } catch {
            XCTAssertEqual(error as? RemoteMediaLoadError, .unacceptableContentType)
        }

        do {
            _ = try await loader.loadNormalizedJPEG(
                from: URL(string: "http://media.example/photo.jpg")!
            )
            XCTFail("non-HTTPS response must be rejected")
        } catch {
            XCTAssertEqual(error as? RemoteMediaLoadError, .invalidURL)
        }
    }

    func testRemoteMediaLimitsMatchApprovedBoundaries() {
        let limits = RemoteMediaLimits.firstgram
        XCTAssertEqual(limits.maximumResponseBytes, 15_000_000)
        XCTAssertEqual(limits.maximumWidth, 4_096)
        XCTAssertEqual(limits.maximumHeight, 4_096)
        XCTAssertEqual(limits.maximumPixels, 16_777_216)
        XCTAssertEqual(limits.maximumDimension, 4_096)
    }

    @MainActor
    func testReferenceStoreClearPrivateContentKeepsBuiltInTemplates() async throws {
        let store = ReferenceStore()
        let image = try XCTUnwrap(UIImage(systemName: "photo"))
        let privateItem = try await store.makeInMemoryReference(image)
        store.select(privateItem)

        store.clearPrivateContent()

        XCTAssertTrue(store.libraryItems.isEmpty)
        XCTAssertNil(store.selected)
        XCTAssertFalse(store.hitTemplateItems.isEmpty)
        XCTAssertTrue(store.hitTemplateItems.allSatisfy { $0.imageLocation.hasPrefix("bundle:") })
    }

    @MainActor
    func testPrivateReferencesRequireMatchingOwnerAfterColdStart() throws {
        let defaults = UserDefaults.standard
        let keys = ["firstgram.localReferenceItems", "firstgram.localReferenceOwnerID", ReferenceStore.selectedIDKey,
                    "firstgram.guestReferenceItems", "firstgram.guestSelectedReferenceID"]
        let original = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, original) { defaults.set(value, forKey: key) }
        }
        defaults.removeObject(forKey: keys[3])
        defaults.removeObject(forKey: keys[4])
        let owner = UUID()
        let item = ReferenceItem(id: "private-owner-reference", source: .saved,
                                 displayName: "private", imageLocation: "photo:owner-only",
                                 isSaved: true, createdAt: Date())
        let kitRelativePath = "\(UUID().uuidString)/0.jpg"
        let kitFile = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("KitReferences/\(kitRelativePath)")
        let kitItem = ReferenceItem(id: "private-kit-reference", source: .saved,
                                    displayName: "kit", imageLocation: "kit:\(kitRelativePath)",
                                    isSaved: true, createdAt: Date())
        for restoredOwner in [owner.uuidString, UUID().uuidString, nil] {
            try FileManager.default.createDirectory(at: kitFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: kitFile)
            defaults.set(try JSONEncoder().encode([item, kitItem]), forKey: keys[0])
            defaults.set(restoredOwner, forKey: keys[1])
            defaults.set(item.id, forKey: keys[2])
            let store = ReferenceStore()
            XCTAssertTrue(store.savedItems.isEmpty)
            XCTAssertNil(store.selected)
            store.updateSocialBookmarkSession(userID: nil)
            XCTAssertTrue(store.savedItems.isEmpty)
            store.updateSocialBookmarkSession(userID: owner)
            XCTAssertEqual(store.savedItems.map(\.id), restoredOwner == owner.uuidString ? [item.id, kitItem.id] : [])
            if restoredOwner == owner.uuidString {
                XCTAssertEqual(store.savedItems.first { $0.id == kitItem.id }?.brandOwnerID, owner)
                let jpeg = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
                    UIColor.white.setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
                }.jpegData(compressionQuality: 0.8))
                let imported = try XCTUnwrap(store.importKitReference(imageData: jpeg, kitID: UUID(), position: 1,
                    displayName: "", analysisMode: .humanBoxes))
                XCTAssertEqual(imported.brandOwnerID, owner)
                XCTAssertTrue(store.savedItems.contains { $0.id == imported.id })
                let batch = try XCTUnwrap(store.importKitReferences((1...6).map { (position: $0, data: jpeg, displayName: "") },
                    kitID: UUID(), analysisMode: .humanBoxes))
                XCTAssertTrue(batch.allSatisfy { $0.brandOwnerID == owner })
                XCTAssertEqual(Set(store.savedItems.map(\.id)).intersection(Set(batch.map(\.id))).count, 6)
            }
            XCTAssertEqual(FileManager.default.fileExists(atPath: kitFile.path), restoredOwner == owner.uuidString)
            XCTAssertEqual(store.selected?.id, restoredOwner == owner.uuidString ? item.id : nil)
            store.updateSocialBookmarkSession(userID: UUID())
            XCTAssertTrue(store.savedItems.isEmpty)
            XCTAssertNil(store.selected)
            XCTAssertFalse(FileManager.default.fileExists(atPath: kitFile.path))
        }
    }

    @MainActor
    func testGuestReferencesSurviveRestartWithoutLoadingAccountReferences() {
        let defaults = UserDefaults.standard
        let keys = ["firstgram.guestReferenceItems", "firstgram.guestSelectedReferenceID"]
        let original = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, original) { defaults.set(value, forKey: key) }
        }
        keys.forEach { defaults.removeObject(forKey: $0) }
        let guest = ReferenceStore()
        guest.toggleSaved(guest.hitTemplateItems[0])
        let restored = ReferenceStore()
        XCTAssertEqual(restored.savedItems.map(\.id), guest.savedItems.map(\.id))
        XCTAssertEqual(restored.savedItems.count, 1)
    }

    func testCreatorKitRightsAcceptanceIsVersionedAndUserScoped() throws {
        let suiteName = "CreatorKitRightsAcceptanceStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = CreatorKitRightsAcceptanceStore(defaults: defaults)
        let firstUserID = UUID()
        let secondUserID = UUID()

        XCTAssertFalse(store.hasAccepted(agreementVersion: "v1", for: firstUserID))
        store.accept(agreementVersion: "v1", for: firstUserID)

        XCTAssertTrue(store.hasAccepted(agreementVersion: "v1", for: firstUserID))
        XCTAssertFalse(store.hasAccepted(agreementVersion: "v1", for: secondUserID))
        XCTAssertFalse(store.hasAccepted(agreementVersion: "v2", for: firstUserID))
    }

    func testCreatorKitPublishRequiresSixImagesButNotLocations() throws {
        let image = try XCTUnwrap(UIImage(systemName: "photo"))
        let photos = (0..<6).map { _ -> KitPhotoEdit in
            var photo = KitPhotoEdit()
            photo.image = image
            return photo
        }

        XCTAssertTrue(CreatorKitPublishPolicy.canPublish(
            title: "Taipei kit",
            photos: photos,
            requiredPhotoCount: 6,
            hasAcceptedRights: true,
            isModerationEligible: true
        ))

        var oneMissingImage = photos
        oneMissingImage[0].image = nil
        XCTAssertFalse(CreatorKitPublishPolicy.canPublish(
            title: "Taipei kit",
            photos: oneMissingImage,
            requiredPhotoCount: 6,
            hasAcceptedRights: true,
            isModerationEligible: true
        ))
    }

    func testKitCardTapUsesOrBuysBasedOnOwnership() {
        XCTAssertEqual(
            KitCardInteraction.tapAction(owned: true),
            .use
        )
        XCTAssertEqual(
            KitCardInteraction.tapAction(owned: false),
            .buy
        )
    }

    func testKitCardUsesOneSecondExclusiveLongPressThreshold() {
        XCTAssertEqual(KitCardInteraction.longPressMinimumDuration, 1.0)
        XCTAssertEqual(KitCardInteraction.maximumDistance, 18)

        XCTAssertEqual(
            KitCardInteraction.action(for: .tap, owned: true),
            .use
        )
        XCTAssertEqual(
            KitCardInteraction.action(for: .tap, owned: false),
            .buy
        )
        XCTAssertEqual(
            KitCardInteraction.action(for: .longPress, owned: true),
            .preview
        )
        XCTAssertEqual(
            KitCardInteraction.action(for: .longPress, owned: false),
            .preview
        )
    }

    func testCreatorKitPublishReadinessExplainsMissingRequirements() throws {
        let empty = CreatorKitPublishReadiness.evaluate(
            title: "",
            photos: [],
            requiredPhotoCount: 6,
            hasAcceptedRights: false,
            isModerationEligible: false
        )
        XCTAssertEqual(
            empty.requirements,
            [
                .title,
                .photos(actual: 0, required: 6),
                .rights,
                .moderationConsent
            ]
        )

        let image = try XCTUnwrap(UIImage(systemName: "photo"))
        let photos = (0..<6).map { _ -> KitPhotoEdit in
            var photo = KitPhotoEdit()
            photo.image = image
            return photo
        }
        let ready = CreatorKitPublishReadiness.evaluate(
            title: "Kit",
            photos: photos,
            requiredPhotoCount: 6,
            hasAcceptedRights: true,
            isModerationEligible: true
        )
        XCTAssertTrue(ready.isReady)

        var processing = photos
        processing[2].image = nil
        XCTAssertEqual(
            CreatorKitPublishReadiness.evaluate(
                title: "Kit",
                photos: processing,
                requiredPhotoCount: 6,
                hasAcceptedRights: true,
                isModerationEligible: true
            ).requirements,
            [.photoProcessing]
        )
    }

    @MainActor
    func testActualModelBindsAccountAndForwardsTemplateAndLifecycleEvents() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(overviews: [userID: socialOverview(id: userID)])
        let store = SocialStore(repository: repository)
        let model = FirstgramModel(social: store)
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }
        let analytics = BehaviorAnalytics.shared
        XCTAssertEqual(analytics.userID, userID)
        analytics.collectionEnabled = true // Inert test bundle; production flag stays NO.
        defer {
            model.foregroundChanged(false)
            analytics.collectionEnabled = false
            analytics.eraseAccount(userID)
        }
        model.open(.pose)
        model.foregroundChanged(false)
        model.foregroundChanged(true)
        XCTAssertTrue(analytics.queuedEvents.contains { $0.event_name == "template_library_opened" && $0.template_kind == "pose" })
        XCTAssertTrue(analytics.queuedEvents.contains { $0.event_name == "foreground_started" })
        model.foregroundChanged(false)
        let count = analytics.queuedEvents.count
        model.foregroundChanged(false)
        XCTAssertEqual(analytics.queuedEvents.count, count)
    }

    @MainActor
    func testActualStoreAnalyticsToggleNeverRemovesPublishingConsent() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(overviews: [userID: socialOverview(id: userID)])
        await repository.setCompliancePreferences(age13OrOver: true, moderationConsent: true)
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }
        let granted = await store.updateAnalyticsPreferences(allowed: true)
        XCTAssertTrue(granted)
        XCTAssertTrue(store.compliancePreferences?.hasAnalyticsConsent == true)
        let withdrawn = await store.updateAnalyticsPreferences(allowed: false)
        XCTAssertTrue(withdrawn)
        XCTAssertTrue(store.isModerationEligible)
        XCTAssertFalse(store.needsComplianceConsent)
        XCTAssertFalse(store.compliancePreferences?.hasAnalyticsConsent == true)
        let grantedAgain = await store.updateAnalyticsPreferences(allowed: true)
        XCTAssertTrue(grantedAgain)
        await repository.failCombinedConsentRequests()
        let offlineWithdrawal = await store.updateAnalyticsPreferences(allowed: false)
        XCTAssertFalse(offlineWithdrawal)
        XCTAssertFalse(BehaviorAnalytics.shared.collectionEnabled)
        XCTAssertTrue(store.isModerationEligible)
        XCTAssertTrue(BehaviorAnalytics.shared.hasPendingAnalyticsWithdrawal(for: userID))
        await repository.recoverConsentRequests()
        await store.refreshCompliancePreferences()
        XCTAssertFalse(BehaviorAnalytics.shared.hasPendingAnalyticsWithdrawal(for: userID))
        XCTAssertFalse(store.compliancePreferences?.hasAnalyticsConsent == true)
        XCTAssertTrue(store.isModerationEligible)
        BehaviorAnalytics.shared.eraseAccount(userID)
    }

    func testLegacyPostDraftDefaultsTemplatePermissionOff() throws {
        let encoded = try JSONEncoder().encode(postDraft())
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object["isPublic"] = true
        object.removeValue(forKey: "allowsTemplateUse")
        let legacyData = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(PostDraft.self, from: legacyData)

        XCTAssertFalse(decoded.isPublic)
        XCTAssertFalse(decoded.allowsTemplateUse)
    }

    @MainActor
    func testModerationOnlyAllowsPublishingAndMissingReadStillShowsNotice() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(overviews: [userID: socialOverview(id: userID)])
        await repository.setCompliancePreferences(age13OrOver: true, moderationConsent: true)
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }
        XCTAssertFalse(store.needsComplianceConsent)
        XCTAssertTrue(store.isModerationEligible)
        XCTAssertFalse(store.compliancePreferences?.hasAnalyticsConsent == true)
        XCTAssertEqual(BehaviorAnalytics.shared.userID, userID)
        await repository.failCombinedConsentRequests()
        await store.refreshCompliancePreferences()
        XCTAssertEqual(store.complianceState, .unavailable)
        XCTAssertTrue(store.needsComplianceConsent)
        let saved = await store.updateCompliancePreferences(age13OrOver: true, moderationConsent: true)
        XCTAssertTrue(saved)
        // Refresh failure remains fail closed for posting until read succeeds.
        XCTAssertFalse(store.isModerationEligible)
    }

    @MainActor
    func testSocialStoreRequiresActiveModerationConsentToPublish() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(overviews: [
            userID: socialOverview(id: userID)
        ])
        await repository.setCompliancePreferences(
            age13OrOver: true,
            moderationConsent: false
        )
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        XCTAssertTrue(store.hasConfirmedAge)
        XCTAssertFalse(store.isModerationEligible)
        let blockedStatus = await store.publish(postDraft())
        let blockedCallCount = await repository.createPostCount()
        XCTAssertNil(blockedStatus)
        XCTAssertEqual(blockedCallCount, 0)

        let consentSaved = await store.updateCompliancePreferences(
            age13OrOver: true,
            moderationConsent: true
        )
        let publishedStatus = await store.publish(postDraft())
        let publishedCallCount = await repository.createPostCount()
        XCTAssertTrue(consentSaved)
        XCTAssertEqual(publishedStatus, .published)
        XCTAssertEqual(publishedCallCount, 1)
    }

    @MainActor
    func testBookmarkAuthoritySurvivesLateProfileAndAllPageReloads() async throws {
        let viewer = UUID(), author = UUID(), location = UUID()
        let post = try socialPost(authorID: author)
        let repository = SocialRepositoryStub(overviews: [
            viewer: socialOverview(id: viewer), author: socialOverview(id: author)],
            locationPostsByLocationID: [location: [post]], explorePosts: [post],
            profilePostsByUser: [author: [post]])
        await repository.setActivityEvents([socialDebugEvent(post)])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: viewer))
        await waitUntil { store.profileOverview(userID: viewer) != nil }
        await store.loadLocationMedia(locationID: location)
        let gate = SocialDebugRequestGate()
        await repository.setDebugGate(gate, operation: "profile")
        let delayedProfile = Task { await store.loadProfile(userID: author) }
        await fulfillment(of: [gate.entered], timeout: 2)
        await store.toggleBookmark(post)
        await gate.release()
        await delayedProfile.value
        XCTAssertTrue(store.currentPost(post).viewerBookmarked)
        XCTAssertTrue(store.profilePosts(userID: author)[0].viewerBookmarked)
        // Every server payload still carries the old false flag.
        await store.loadExplore()
        await store.loadLocationMedia(locationID: location)
        await store.loadActivity(scope: .all, reset: true)
        XCTAssertTrue(store.currentPost(post).viewerBookmarked)
        XCTAssertTrue(store.feedPosts[0].viewerBookmarked)
        XCTAssertTrue(store.activityState(for: .all).events[0].post.viewerBookmarked)
        let removed = await store.toggleBookmark(postID: post.id, templateRevision: 1)
        XCTAssertEqual(removed, false)
        XCTAssertFalse(store.currentPost(post).viewerBookmarked)
        XCTAssertFalse(store.profilePosts(userID: author)[0].viewerBookmarked)
        XCTAssertFalse(store.feedPosts[0].viewerBookmarked)
    }

    @MainActor
    func testBookmarkAuthorityUsesSnapshotInsteadOfConflictingPostPayload() async throws {
        let viewer = UUID()
        var post = try socialPost()
        let repository = SocialRepositoryStub(overviews: [viewer: socialOverview(id: viewer)],
            bookmarkReferences: [.init(postID: post.id, templateRevision: 1, createdAt: Date())])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: viewer))
        await waitUntil { store.profileOverview(userID: viewer) != nil }
        XCTAssertTrue(store.currentPost(post).viewerBookmarked)
        await store.toggleBookmark(post)
        post.viewerBookmarked = true
        XCTAssertFalse(store.currentPost(post).viewerBookmarked)
    }

    @MainActor
    func testBookmarkOldSnapshotCannotRemoveNewerAddition() async throws {
        try await verifyBookmarkSnapshotOrder(initiallySaved: false)
    }

    @MainActor
    func testBookmarkOldSnapshotCannotRestoreNewerRemoval() async throws {
        try await verifyBookmarkSnapshotOrder(initiallySaved: true)
    }

    @MainActor
    private func verifyBookmarkSnapshotOrder(initiallySaved: Bool) async throws {
        let viewer = UUID()
        let a = try socialPost(), b = try socialPost()
        let initial: [SocialBookmarkReference] = initiallySaved
            ? [a, b].map { .init(postID: $0.id, templateRevision: 1, createdAt: Date()) } : []
        let repository = SocialRepositoryStub(overviews: [viewer: socialOverview(id: viewer)],
            bookmarkReferences: initial)
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: viewer))
        await waitUntil { store.profileOverview(userID: viewer) != nil }
        let gate = SocialDebugRequestGate()
        await repository.setDebugGate(gate, operation: "bookmarks")
        let first = Task { await store.toggleBookmark(a) }
        await fulfillment(of: [gate.entered], timeout: 2)
        await repository.setDebugGate(nil, operation: "bookmarks")
        // A different entry point mutates B and finishes its newer snapshot first.
        let active = await store.toggleBookmark(postID: b.id, templateRevision: 1)
        XCTAssertEqual(active, !initiallySaved)
        await gate.release()
        await first.value
        let expected: Set<UUID> = initiallySaved ? [] : [a.id, b.id]
        XCTAssertEqual(Set(store.bookmarkReferences?.map(\.postID) ?? []), expected)
        XCTAssertEqual(store.currentPost(a).viewerBookmarked, !initiallySaved)
        XCTAssertEqual(store.currentPost(b).viewerBookmarked, !initiallySaved)
    }

    @MainActor
    func testBookmarkFailedCommandRollsBackCentralState() async throws {
        let viewer = UUID()
        let post = try socialPost()
        let repository = SocialRepositoryStub(overviews: [viewer: socialOverview(id: viewer)])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: viewer))
        await waitUntil { store.profileOverview(userID: viewer) != nil }
        await repository.setDebugBookmarkFailure(true)
        let gate = SocialDebugRequestGate()
        await repository.setDebugGate(gate, operation: "bookmarkCommand")
        let command = Task { await store.toggleBookmark(postID: post.id, templateRevision: 1) }
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertTrue(store.currentPost(post).viewerBookmarked)
        await gate.release()
        let result = await command.value
        XCTAssertNil(result)
        XCTAssertFalse(store.currentPost(post).viewerBookmarked)
        XCTAssertTrue(store.bookmarkReferences?.isEmpty == true)
    }

    @MainActor
    func testBookmarkOldSnapshotCannotLeakIntoNextAccount() async throws {
        let firstUser = UUID(), secondUser = UUID()
        let post = try socialPost()
        let repository = SocialRepositoryStub(overviews: [
            firstUser: socialOverview(id: firstUser), secondUser: socialOverview(id: secondUser)])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: firstUser))
        await waitUntil { store.profileOverview(userID: firstUser) != nil }
        let gate = SocialDebugRequestGate()
        await repository.setDebugGate(gate, operation: "bookmarks")
        let command = Task { await store.toggleBookmark(post) }
        await fulfillment(of: [gate.entered], timeout: 2)
        await repository.setDebugGate(nil, operation: "bookmarks")
        await repository.setDebugBookmarks([])
        await repository.emit(session(userID: secondUser))
        await waitUntil { store.profileOverview(userID: secondUser) != nil }
        await gate.release()
        await command.value
        XCTAssertFalse(store.currentPost(post).viewerBookmarked)
        XCTAssertTrue(store.bookmarkReferences?.isEmpty == true)
    }

    @MainActor
    func testSocialDebugMapPreviewUsesLiveBookmarkState() async throws {
        let viewer = UUID(), location = UUID()
        let post = try socialPost()
        let repository = SocialRepositoryStub(overviews: [viewer: socialOverview(id: viewer)],
            locationPostsByLocationID: [location: [post]])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: viewer))
        await waitUntil { store.profileOverview(userID: viewer) != nil }
        await store.loadLocationMedia(locationID: location)
        await store.toggleBookmark(post)
        XCTAssertTrue(store.currentPost(post).viewerBookmarked)
        await store.toggleBookmark(store.currentPost(post))
        XCTAssertFalse(store.currentPost(post).viewerBookmarked)
    }

    @MainActor
    func testSocialDebugActivityPreviewUsesLiveBookmarkState() async throws {
        let viewer = UUID()
        let post = try socialPost()
        let repository = SocialRepositoryStub(overviews: [viewer: socialOverview(id: viewer)])
        await repository.setActivityEvents([socialDebugEvent(post)])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: viewer))
        await waitUntil { store.profileOverview(userID: viewer) != nil }
        await store.loadActivity(scope: .all, reset: true)
        await store.toggleBookmark(post)
        XCTAssertTrue(store.currentPost(post).viewerBookmarked)
        XCTAssertTrue(store.activityState(for: .all).events[0].post.viewerBookmarked)
    }

    @MainActor
    func testSocialDebugDiscardsProfileResponseAfterAccountSwitch() async {
        let first = UUID(), second = UUID(), author = UUID()
        let repository = SocialRepositoryStub(overviews: [
            first: socialOverview(id: first), second: socialOverview(id: second),
            author: socialOverview(id: author, bio: "old session")])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: first))
        await waitUntil { store.profileOverview(userID: first) != nil }
        let gate = SocialDebugRequestGate()
        await repository.setDebugGate(gate, operation: "profile")
        let request = Task { await store.loadProfile(userID: author) }
        await fulfillment(of: [gate.entered], timeout: 2)
        await repository.setDebugGate(nil, operation: "profile")
        await repository.emit(session(userID: second))
        await waitUntil { store.profileOverview(userID: second) != nil }
        await gate.release()
        await request.value
        XCTAssertNil(store.profileOverview(userID: author))
        XCTAssertTrue(store.profilePosts(userID: author).isEmpty)
    }

    @MainActor
    func testSocialDebugNewestProfileRequestWins() async {
        let author = UUID()
        let repository = SocialRepositoryStub(overviews: [author: socialOverview(id: author, bio: "old")])
        let store = SocialStore(repository: repository)
        let gate = SocialDebugRequestGate()
        await repository.setDebugGate(gate, operation: "profile")
        let oldRequest = Task { await store.loadProfile(userID: author) }
        await fulfillment(of: [gate.entered], timeout: 2)
        await repository.setDebugGate(nil, operation: "profile")
        await repository.setDebugOverview(socialOverview(id: author, bio: "new"), userID: author)
        await store.loadProfile(userID: author, force: true)
        await gate.release()
        await oldRequest.value
        XCTAssertEqual(store.profileOverview(userID: author)?.bio, "new")
    }

    @MainActor
    func testSocialDebugCoalescesFlowerAndFollowTaps() async throws {
        let viewer = UUID(), author = UUID()
        let post = try socialPost(authorID: author)
        let repository = SocialRepositoryStub(overviews: [
            viewer: socialOverview(id: viewer), author: socialOverview(id: author)], explorePosts: [post])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: viewer))
        await waitUntil { store.profileOverview(userID: viewer) != nil }
        await store.loadExplore()
        await store.loadProfile(userID: author)
        for operation in ["flower", "follow"] {
            let gate = SocialDebugRequestGate()
            await repository.setDebugGate(gate, operation: operation)
            let first = Task {
                if operation == "flower" { await store.toggleFlower(post) }
                else { await store.toggleFollow(userID: author) }
            }
            await fulfillment(of: [gate.entered], timeout: 2)
            let duplicateCompleted = expectation(description: "duplicate returns without another request")
            let second = Task {
                if operation == "flower" { await store.toggleFlower(post) }
                else { await store.toggleFollow(userID: author) }
                duplicateCompleted.fulfill()
            }
            await fulfillment(of: [duplicateCompleted], timeout: 2)
            await gate.release()
            await first.value
            await second.value
            let calls = await repository.debugCallCount(operation)
            XCTAssertEqual(calls, operation == "flower" ? 2 : 1)
            if operation == "flower" {
                XCTAssertFalse(store.currentPost(post).viewerFlowered)
                let confirmed = await repository.confirmedFlower(postID: post.id)
                XCTAssertFalse(confirmed)
            }
            await repository.setDebugGate(nil, operation: operation)
        }
    }

    @MainActor
    func testSixRapidFlowerTapsPersistTheFinalCancellation() async throws {
        let viewer = UUID(), author = UUID()
        let post = try socialPost(authorID: author)
        let repository = SocialRepositoryStub(overviews: [viewer: socialOverview(id: viewer)], explorePosts: [post])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: viewer))
        await waitUntil { store.profileOverview(userID: viewer) != nil }
        await store.loadExplore()
        let gate = SocialDebugRequestGate()
        await repository.setDebugGate(gate, operation: "flower")
        let first = Task { await store.toggleFlower(post) }
        await fulfillment(of: [gate.entered], timeout: 2)
        for _ in 0..<5 { await store.toggleFlower(post) }
        XCTAssertFalse(store.currentPost(post).viewerFlowered)
        XCTAssertTrue(store.flowerToggleInFlight.contains(post.id))
        await gate.release()
        await first.value
        let confirmed = await repository.confirmedFlower(postID: post.id)
        XCTAssertFalse(confirmed)
        XCTAssertFalse(store.flowerToggleInFlight.contains(post.id))
        XCTAssertEqual(store.currentPost(post).flowerCount, 0)
    }

    @MainActor
    func testLostFlowerResponseRetriesTheSameStateWithoutReversingIt() async throws {
        let viewer = UUID(), author = UUID()
        let post = try socialPost(authorID: author)
        let repository = SocialRepositoryStub(overviews: [viewer: socialOverview(id: viewer)], explorePosts: [post])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: viewer))
        await waitUntil { store.profileOverview(userID: viewer) != nil }
        await store.loadExplore()
        await repository.loseFlowerResponses(1)
        await store.toggleFlower(post)
        let confirmed = await repository.confirmedFlower(postID: post.id)
        XCTAssertTrue(confirmed)
        XCTAssertTrue(store.currentPost(post).viewerFlowered)
        XCTAssertEqual(store.currentPost(post).flowerCount, 1)
        XCTAssertFalse(store.flowerToggleInFlight.contains(post.id))
    }

    @MainActor
    func testSocialDebugOldFlowerResponseCannotChangeNewSession() async throws {
        let first = UUID(), second = UUID(), author = UUID()
        let post = try socialPost(authorID: author)
        let repository = SocialRepositoryStub(overviews: [
            first: socialOverview(id: first), second: socialOverview(id: second)], explorePosts: [post])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: first))
        await waitUntil { store.profileOverview(userID: first) != nil }
        await store.loadExplore()
        let gate = SocialDebugRequestGate()
        await repository.setDebugGate(gate, operation: "flower")
        let request = Task { await store.toggleFlower(post) }
        await fulfillment(of: [gate.entered], timeout: 2)
        await repository.emit(session(userID: second))
        await waitUntil { store.profileOverview(userID: second) != nil }
        await store.loadExplore()
        await gate.release()
        await request.value
        XCTAssertEqual(store.currentPost(post).flowerCount, post.flowerCount)
        XCTAssertEqual(store.currentPost(post).viewerFlowered, post.viewerFlowered)
    }

    @MainActor
    func testSocialDebugOldFollowFailureCannotRestorePreviousAccountState() async {
        let first = UUID(), second = UUID(), author = UUID()
        let repository = SocialRepositoryStub(overviews: [
            first: socialOverview(id: first), second: socialOverview(id: second),
            author: socialOverview(id: author, followerCount: 4)])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: first))
        await waitUntil { store.profileOverview(userID: first) != nil }
        await store.loadProfile(userID: author)
        let gate = SocialDebugRequestGate()
        await repository.setDebugGate(gate, operation: "follow")
        await repository.setFollowFailure(true)
        let request = Task { await store.toggleFollow(userID: author) }
        await fulfillment(of: [gate.entered], timeout: 2)
        await repository.emit(session(userID: second))
        await waitUntil { store.profileOverview(userID: second) != nil }
        await repository.setDebugOverview(socialOverview(id: author, followerCount: 20), userID: author)
        await store.loadProfile(userID: author)
        await gate.release()
        await request.value
        XCTAssertEqual(store.profileOverview(userID: author)?.followerCount, 20)
    }

    @MainActor
    func testSocialDebugBlockFailurePreservesAllSurfacesThenSuccessRemovesThem() async throws {
        let viewer = UUID(), author = UUID(), location = UUID()
        let post = try socialPost(authorID: author)
        let repository = SocialRepositoryStub(overviews: [
            viewer: socialOverview(id: viewer), author: socialOverview(id: author)],
            locationPostsByLocationID: [location: [post]], explorePosts: [post],
            profilePostsByUser: [author: [post]])
        await repository.setActivityEvents([socialDebugEvent(post)])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: viewer))
        await waitUntil { store.profileOverview(userID: viewer) != nil }
        await store.loadExplore()
        await store.loadLocationMedia(locationID: location)
        await store.loadActivity(scope: .all, reset: true)
        await store.loadProfile(userID: author)
        await repository.setDebugBlockFailure(true)
        let failed = await store.block(post)
        XCTAssertFalse(failed)
        XCTAssertEqual(store.explorePosts.map(\.id), [post.id])
        XCTAssertEqual(store.locationPosts.map(\.id), [post.id])
        XCTAssertEqual(store.activityState(for: .all).events.map { $0.post.id }, [post.id])
        XCTAssertEqual(store.profilePosts(userID: author).map(\.id), [post.id])
        await repository.setDebugBlockFailure(false)
        let succeeded = await store.block(post)
        XCTAssertTrue(succeeded)
        XCTAssertTrue(store.explorePosts.isEmpty)
        XCTAssertTrue(store.locationPosts.isEmpty)
        XCTAssertTrue(store.activityState(for: .all).events.isEmpty)
        XCTAssertTrue(store.profilePosts(userID: author).isEmpty)
    }

    @MainActor
    func testSocialDebugAppleSignInReturnsFailureAndSuccess() async {
        let repository = SocialRepositoryStub(overviews: [:])
        let store = SocialStore(repository: repository)
        await repository.setSignInFailure(true)
        let failed = await store.signInWithApple(identityToken: "test", nonce: "nonce", fullName: nil)
        XCTAssertFalse(failed)
        await repository.setSignInFailure(false)
        let succeeded = await store.signInWithApple(identityToken: "test", nonce: "nonce", fullName: nil)
        XCTAssertTrue(succeeded)
    }

    private func socialDebugEvent(_ post: SocialPost) -> ActivityEvent {
        .init(id: UUID().uuidString, kind: .postPublished, occurredAt: Date(),
              actor: .init(id: post.authorID, handle: "author", displayName: nil, avatarPath: nil),
              recipientID: nil, recipientHandle: nil, recipientDisplayName: nil, post: post)
    }

    @MainActor
    func testSocialStoreReconcilesAndRollsBackFollowMutation() async {
        let viewerID = UUID()
        let authorID = UUID()
        let repository = SocialRepositoryStub(overviews: [
            authorID: socialOverview(id: authorID, followerCount: 4)
        ])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: viewerID))
        await waitUntil { store.session?.userID == viewerID }
        await store.loadProfile(userID: authorID)

        await repository.setFollowResult(.init(active: true, count: 7))
        await store.toggleFollow(userID: authorID)
        XCTAssertEqual(store.profileOverview(userID: authorID)?.followerCount, 7)
        XCTAssertEqual(store.profileOverview(userID: authorID)?.viewerFollowing, true)

        await repository.setFollowFailure(true)
        await store.toggleFollow(userID: authorID)
        XCTAssertEqual(store.profileOverview(userID: authorID)?.followerCount, 7)
        XCTAssertEqual(store.profileOverview(userID: authorID)?.viewerFollowing, true)
    }

    @MainActor
    func testSocialStoreBioUpdateReloadsAndRejectRollsBack() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(overviews: [
            userID: socialOverview(id: userID, bio: "Before")
        ])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.profileOverview(userID: userID) != nil }

        await repository.setBioAccepted(false)
        let rejected = await store.updateBio("Rejected")
        XCTAssertFalse(rejected)
        XCTAssertEqual(store.profileOverview(userID: userID)?.bio, "Before")

        await repository.setBioAccepted(true)
        let accepted = await store.updateBio("After")
        XCTAssertTrue(accepted)
        XCTAssertEqual(store.profileOverview(userID: userID)?.bio, "After")
    }

    @MainActor
    func testProfileUpdateSendsPreparedAvatarAndReloadsOverview() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(overviews: [
            userID: socialOverview(id: userID, bio: "Before")
        ])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.profileOverview(userID: userID) != nil }

        let avatar = Data([0xff, 0xd8, 0xff, 0xd9])
        let accepted = await store.updateProfile(bio: "After", avatarJPEG: avatar)

        XCTAssertTrue(accepted)
        let request = await repository.requestedProfileUpdate()
        XCTAssertEqual(request.bio, "After")
        XCTAssertEqual(request.avatarJPEG, avatar)
        XCTAssertEqual(store.profileOverview(userID: userID)?.bio, "After")
        XCTAssertNotNil(store.profileOverview(userID: userID)?.avatarPath)
    }

    @MainActor
    func testProfileLinkUpdateRoundTripsAndRejectRollsBack() async {
        let userID = UUID()
        var original = socialOverview(id: userID, bio: "Bio")
        original.linkTitle = "Old"
        original.linkURL = "https://old.example/"
        let repository = SocialRepositoryStub(overviews: [userID: original])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.profileOverview(userID: userID) != nil }

        await repository.setBioAccepted(false)
        let rejected = await store.updateProfile(
            bio: "Bio", link: .init(title: "New", url: "https://new.example/"), avatarJPEG: nil
        )
        XCTAssertFalse(rejected)
        XCTAssertEqual(store.profileOverview(userID: userID)?.linkURL, "https://old.example/")

        await repository.setBioAccepted(true)
        let bioOnly = await store.updateProfile(bio: "Bio 2", avatarJPEG: nil)
        XCTAssertTrue(bioOnly)
        let bioOnlyLink = await repository.requestedLinkUpdate()
        XCTAssertNil(bioOnlyLink)
        XCTAssertEqual(store.profileOverview(userID: userID)?.linkTitle, "Old")

        let removed = await store.updateProfile(
            bio: "Bio 2", link: .init(title: "ignored", url: nil), avatarJPEG: nil
        )
        XCTAssertTrue(removed)
        XCTAssertNil(store.profileOverview(userID: userID)?.linkURL)
        XCTAssertNil(store.profileOverview(userID: userID)?.linkTitle)
    }

    @MainActor
    func testSelfPostModerationAndFlowerActionsAreIgnored() async throws {
        let userID = UUID()
        let repository = SocialRepositoryStub(overviews: [
            userID: socialOverview(id: userID)
        ])
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }
        let ownPost = try socialPost(authorID: userID)

        await store.toggleFlower(ownPost)
        await store.block(ownPost)
        let reported = await store.report(ownPost, reason: .other)
        XCTAssertFalse(reported)

        let calls = await repository.selfActionCallCounts()
        XCTAssertEqual(calls.flower, 0)
        XCTAssertEqual(calls.block, 0)
        XCTAssertEqual(calls.report, 0)
    }

    @MainActor
    func testSocialAuthStateDistinguishesUnresolvedFromSignedOut() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(overviews: [
            userID: socialOverview(id: userID)
        ])
        let store = SocialStore(repository: repository)

        XCTAssertEqual(store.authState, .unresolved)
        await repository.emit(session(userID: userID))
        await waitUntil { store.authState == .signedIn(userID) }
        XCTAssertEqual(store.authState.session?.userID, userID)

        await repository.emit(nil)
        await waitUntil { store.authState == .signedOut }
        XCTAssertNil(store.authState.session)
    }

    @MainActor
    func testSocialStoreClearsProfilesWhenSessionSwitches() async {
        let firstID = UUID()
        let secondID = UUID()
        let repository = SocialRepositoryStub(overviews: [
            firstID: socialOverview(id: firstID),
            secondID: socialOverview(id: secondID)
        ])
        let store = SocialStore(repository: repository)

        await repository.emit(session(userID: firstID))
        await waitUntil { store.profileOverview(userID: firstID) != nil }
        await repository.emit(session(userID: secondID))
        await waitUntil { store.profileOverview(userID: secondID) != nil }

        XCTAssertNil(store.profileOverview(userID: firstID))
        XCTAssertEqual(store.session?.userID, secondID)
    }

    @MainActor
    func testSocialStoreReportsSuccessfulMagicLinkRequest() async {
        let repository = SocialRepositoryStub(overviews: [:])
        let store = SocialStore(repository: repository)

        let sent = await store.sendMagicLink(email: "person@example.com")

        XCTAssertTrue(sent)
        let requestedEmail = await repository.requestedMagicLinkEmail()
        XCTAssertEqual(requestedEmail, "person@example.com")
    }

    @MainActor
    func testSocialStoreReportsFailedMagicLinkRequest() async {
        let repository = SocialRepositoryStub(overviews: [:])
        await repository.setMagicLinkFailure(true)
        let store = SocialStore(repository: repository)

        let sent = await store.sendMagicLink(email: "person@example.com")

        XCTAssertFalse(sent)
    }

    @MainActor
    func testSocialStoreNormalizesEmailForPasswordSignIn() async {
        let repository = SocialRepositoryStub(overviews: [:])
        let store = SocialStore(repository: repository)
        let testPassword = UUID().uuidString

        let signedIn = await store.signIn(
            email: "  REVIEW@Example.COM ",
            password: testPassword
        )

        XCTAssertTrue(signedIn)
        let credentials = await repository.requestedSignInCredentials()
        XCTAssertEqual(credentials.email, "review@example.com")
        XCTAssertEqual(credentials.password, testPassword)
    }

    @MainActor
    func testSocialStoreRejectsEmptyPasswordSignIn() async {
        let repository = SocialRepositoryStub(overviews: [:])
        let store = SocialStore(repository: repository)

        let signedIn = await store.signIn(
            email: "review@example.com",
            password: ""
        )

        XCTAssertFalse(signedIn)
        let credentials = await repository.requestedSignInCredentials()
        XCTAssertNil(credentials.email)
        XCTAssertNil(credentials.password)
    }

    @MainActor
    func testSocialStoreReportsFailedPasswordSignIn() async {
        let repository = SocialRepositoryStub(overviews: [:])
        await repository.setSignInFailure(true)
        let store = SocialStore(repository: repository)

        let signedIn = await store.signIn(
            email: "review@example.com",
            password: UUID().uuidString
        )

        XCTAssertFalse(signedIn)
    }

    func testProfileIDPolicyNormalizesApprovedCharacters() {
        XCTAssertEqual(
            ProfileIDPolicy.normalized(" Camera.ID-_1/ "),
            "camera.id-_1"
        )
        XCTAssertTrue(ProfileIDPolicy.isValid("camera.id-_1"))
        XCTAssertFalse(ProfileIDPolicy.isValid("ab"))
        XCTAssertFalse(ProfileIDPolicy.isValid("camera/id"))
        XCTAssertEqual(
            ProfileIDPolicy.normalized(String(repeating: "a", count: 31)),
            String(repeating: "a", count: 30)
        )
    }

    @MainActor
    func testSocialStoreRequiresAndClaimsProfileIDOnce() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(
            overviews: [userID: socialOverview(id: userID)],
            profileIDClaimed: false
        )
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.profileIDState == .unclaimed }

        XCTAssertFalse(store.hasClaimedProfileID)
        let firstClaimAccepted = await store.claimProfileID("Camera.ID-1")
        XCTAssertTrue(firstClaimAccepted)
        XCTAssertEqual(store.profileIDState, .claimed("camera.id-1"))

        let secondClaimAccepted = await store.claimProfileID("different.id")
        XCTAssertFalse(secondClaimAccepted)
        XCTAssertEqual(store.profileIDState, .claimed("camera.id-1"))
    }

    @MainActor
    func testNewAccountConfirmsAgeBeforeClaimingProfileID() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(
            overviews: [userID: socialOverview(id: userID)],
            profileIDClaimed: false
        )
        await repository.setCompliancePreferences(age13OrOver: false, moderationConsent: false)
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.profileIDState == .unclaimed && store.session != nil }

        XCTAssertTrue(store.needsAgeConfirmation)
        let blocked = await store.claimProfileID("camera.id-1")
        XCTAssertFalse(blocked)
        XCTAssertEqual(store.profileIDState, .unclaimed)

        let saved = await store.updateCompliancePreferences(age13OrOver: true, moderationConsent: false)
        XCTAssertTrue(saved)
        XCTAssertFalse(store.needsAgeConfirmation)
        let claimed = await store.claimProfileID("camera.id-1")
        XCTAssertTrue(claimed)
        XCTAssertEqual(store.profileIDState, .claimed("camera.id-1"))
    }

    @MainActor
    func testRejectedProfileIDClaimExplainsWhy() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(
            overviews: [userID: socialOverview(id: userID)],
            profileIDClaimed: false
        )
        await repository.setCompliancePreferences(age13OrOver: true, moderationConsent: false)
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.profileIDState == .unclaimed && store.session != nil }

        let taken = await store.claimProfileID("taken.id")
        XCTAssertFalse(taken)
        XCTAssertEqual(store.profileIDClaimError, .taken)

        let claimed = await store.claimProfileID("free.id")
        XCTAssertTrue(claimed)
        XCTAssertNil(store.profileIDClaimError)
    }

    func testProfileIDClaimErrorMapsServerMessages() {
        XCTAssertEqual(ProfileIDClaimError(serverMessage: "profile-id:taken"), .taken)
        XCTAssertEqual(ProfileIDClaimError(serverMessage: "profile-id:invalid"), .invalid)
        XCTAssertEqual(ProfileIDClaimError(serverMessage: "profile-id:immutable"), .alreadySet)
        XCTAssertEqual(ProfileIDClaimError(serverMessage: "compliance:age-required"), .ageRequired)
        XCTAssertEqual(ProfileIDClaimError(serverMessage: "boom"), .unknown)
    }

    @MainActor
    func testRejectedProfileIDClaimReloadsStaleAgeConfirmation() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(
            overviews: [userID: socialOverview(id: userID)],
            profileIDClaimed: false
        )
        await repository.setCompliancePreferences(age13OrOver: true, moderationConsent: false)
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.profileIDState == .unclaimed && store.session != nil }
        XCTAssertFalse(store.needsAgeConfirmation)

        await repository.setCompliancePreferences(age13OrOver: false, moderationConsent: false)
        let claimed = await store.claimProfileID("camera.id-1")

        XCTAssertFalse(claimed)
        XCTAssertTrue(store.needsAgeConfirmation)
        XCTAssertEqual(store.profileIDClaimError, .ageRequired)
    }

    @MainActor
    func testSocialActionsWaitForProfileIDAndStopAfterSignOut() async throws {
        let userID = UUID()
        let post = try socialPost(authorID: UUID())
        let repository = SocialRepositoryStub(
            overviews: [userID: socialOverview(id: userID)],
            profileIDClaimed: false
        )
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        XCTAssertFalse(store.canUseSocialFeatures)
        await store.toggleFlower(post)
        let blockedBookmark = await store.toggleBookmark(postID: post.id, templateRevision: post.templateRevision)
        XCTAssertNil(blockedBookmark)
        let blockedCalls = await repository.selfActionCallCounts()
        XCTAssertEqual(blockedCalls.flower, 0)

        let claimed = await store.claimProfileID("camera.id-1")
        XCTAssertTrue(claimed)
        XCTAssertTrue(store.canUseSocialFeatures)
        await store.signOut()
        XCTAssertFalse(store.canUseSocialFeatures)
        await store.toggleFlower(post)
        let signedOutBookmark = await store.toggleBookmark(postID: post.id, templateRevision: post.templateRevision)
        XCTAssertNil(signedOutBookmark)
        let signedOutCalls = await repository.selfActionCallCounts()
        XCTAssertEqual(signedOutCalls.flower, 0)
    }

    func testSupabaseAuthCallbackOnlyAcceptsFirstgramAuthDeepLink() {
        XCTAssertTrue(
            SupabaseAuthCallback.accepts(
                URL(string: "firstgram://auth-callback")!
            )
        )
        XCTAssertTrue(
            SupabaseAuthCallback.accepts(
                URL(string: "FIRSTGRAM://AUTH-CALLBACK/")!
            )
        )
        XCTAssertFalse(
            SupabaseAuthCallback.accepts(
                URL(string: "https://auth-callback")!
            )
        )
        XCTAssertFalse(
            SupabaseAuthCallback.accepts(
                URL(string: "firstgram://other")!
            )
        )
        XCTAssertFalse(
            SupabaseAuthCallback.accepts(
                URL(string: "firstgram://auth-callback/unexpected")!
            )
        )
    }

    @MainActor
    func testSocialStoreForwardsAppleCredentials() async {
        let repository = SocialRepositoryStub(overviews: [:])
        let store = SocialStore(repository: repository)

        await store.signInWithApple(
            identityToken: "identity-token",
            nonce: "nonce",
            fullName: "Camera User"
        )

        let credentials = await repository.receivedAppleCredentials()
        XCTAssertEqual(credentials?.identityToken, "identity-token")
        XCTAssertEqual(credentials?.nonce, "nonce")
        XCTAssertEqual(credentials?.fullName, "Camera User")
    }

    @MainActor
    func testDeletingAccountClearsSessionAndPendingDrafts() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(overviews: [
            userID: socialOverview(id: userID)
        ])
        let pending = PostDraft(
            id: UUID(),
            fullJPEG: Data([0xff, 0xd8, 0xff]),
            thumbnailJPEG: Data([0xff, 0xd8, 0xff]),
            pixelWidth: 10,
            pixelHeight: 20,
            caption: nil,
            location: nil,
            preciseCoordinate: nil
        )
        let store = SocialStore(
            repository: repository,
            pendingDrafts: [pending],
            draftUserID: userID
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        let deleted = await store.deleteAccount()
        XCTAssertTrue(deleted)
        XCTAssertNil(store.session)
        XCTAssertTrue(store.pendingDrafts.isEmpty)
    }

    @MainActor
    func testFailedAccountDeletionKeepsSessionAndDraftsForRetry() async {
        let userID = UUID()
        let repository = SocialRepositoryStub(overviews: [userID: socialOverview(id: userID)])
        await repository.setAccountDeletionFailure(true)
        let store = SocialStore(repository: repository, pendingDrafts: [postDraft()], draftUserID: userID)
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        let deleted = await store.deleteAccount()
        XCTAssertFalse(deleted)
        XCTAssertEqual(store.session?.userID, userID)
        XCTAssertEqual(store.pendingDrafts.count, 1)
    }

    @MainActor
    func testSocialStoreLimitsPendingDraftPublishConcurrency() async {
        let userID = UUID()
        let drafts = (0..<8).map { _ in postDraft() }
        let repository = SocialRepositoryStub(
            overviews: [:],
            createPostDelayNanoseconds: 30_000_000
        )
        let store = SocialStore(
            repository: repository,
            pendingDrafts: drafts,
            draftUserID: userID
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        await store.retryPendingDrafts()

        let maximum = await repository.maximumConcurrentCreatePostCount()
        let total = await repository.createPostCount()
        XCTAssertLessThanOrEqual(maximum, 3)
        XCTAssertEqual(total, drafts.count)
        XCTAssertTrue(store.pendingDrafts.isEmpty)
    }

    @MainActor
    func testSocialStoreDoesNotDuplicateInFlightDraftRetry() async {
        let userID = UUID()
        let draft = postDraft()
        let repository = SocialRepositoryStub(
            overviews: [:],
            createPostDelayNanoseconds: 40_000_000
        )
        let store = SocialStore(
            repository: repository,
            pendingDrafts: [draft],
            draftUserID: userID
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        store.retryPendingDraft(draft.id)
        store.retryPendingDraft(draft.id)
        await store.retryPendingDrafts()

        let total = await repository.createPostCount()
        XCTAssertEqual(total, 1)
        XCTAssertTrue(store.pendingDrafts.isEmpty)
    }

    @MainActor
    func testSocialStoreKeepsFailedDraftRetryable() async {
        let userID = UUID()
        let draft = postDraft()
        let repository = SocialRepositoryStub(
            overviews: [:],
            createPostFailure: true
        )
        let store = SocialStore(
            repository: repository,
            pendingDrafts: [draft],
            draftUserID: userID
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        await store.retryPendingDrafts()

        XCTAssertEqual(store.pendingDrafts.map(\.id), [draft.id])
        XCTAssertTrue(store.failedDraftIDs.contains(draft.id))
    }

    @MainActor
    func testSocialStoreRestoredDraftIsDeletableBeforeRetry() async {
        let userID = UUID()
        let draft = postDraft()
        let repository = SocialRepositoryStub(overviews: [:])
        let store = SocialStore(
            repository: repository,
            pendingDrafts: [draft],
            draftUserID: userID
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        XCTAssertTrue(store.failedDraftIDs.contains(draft.id))
        store.discardFailedDraft(draft.id)

        XCTAssertTrue(store.pendingDrafts.isEmpty)
        let total = await repository.createPostCount()
        XCTAssertEqual(total, 0)
    }

    @MainActor
    func testSocialStoreReleasesDraftWhenServerPostWasDeleted() async {
        let userID = UUID()
        let draft = postDraft()
        let repository = SocialRepositoryStub(
            overviews: [:],
            createPostStatus: .deleted
        )
        let store = SocialStore(
            repository: repository,
            pendingDrafts: [draft],
            draftUserID: userID
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        await store.retryPendingDrafts()

        XCTAssertTrue(store.pendingDrafts.isEmpty)
        XCTAssertTrue(store.profilePendingDrafts.isEmpty)
        XCTAssertFalse(store.failedDraftIDs.contains(draft.id))
    }

    @MainActor
    func testSocialStoreDiscardsFailedDraftFromMemoryAndDisk() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let draftStore = PostDraftDiskStore(baseDirectoryURL: rootURL)
        let userID = UUID()
        let draft = postDraft()
        draftStore.save([draft], for: userID)
        let repository = SocialRepositoryStub(
            overviews: [:],
            createPostFailure: true
        )
        let store = SocialStore(
            repository: repository,
            pendingDrafts: [draft],
            draftUserID: userID,
            draftStore: draftStore
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }
        await store.retryPendingDrafts()

        store.discardFailedDraft(draft.id)

        XCTAssertTrue(store.pendingDrafts.isEmpty)
        XCTAssertFalse(store.failedDraftIDs.contains(draft.id))
        XCTAssertTrue(draftStore.load(for: userID).isEmpty)
    }

    @MainActor
    func testSocialStoreKeepsBackendPendingDraftRecoverable() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let draftStore = PostDraftDiskStore(baseDirectoryURL: rootURL)
        let userID = UUID()
        let draft = postDraft()
        let repository = SocialRepositoryStub(
            overviews: [:],
            createPostStatus: .pending
        )
        let store = SocialStore(
            repository: repository,
            pendingDrafts: [draft],
            draftUserID: userID,
            draftStore: draftStore
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        let status = await store.publish(draft)

        XCTAssertEqual(status, .pending)
        XCTAssertEqual(store.pendingDrafts.map(\.id), [draft.id])
        XCTAssertTrue(store.profilePendingDrafts.isEmpty)
        XCTAssertFalse(store.failedDraftIDs.contains(draft.id))
        XCTAssertEqual(
            draftStore.loadState(for: userID).serverAcceptedDraftIDs,
            [draft.id]
        )
    }

    @MainActor
    func testSocialStoreRestoresAcceptedDraftAndClearsItWhenPublished() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let draftStore = PostDraftDiskStore(baseDirectoryURL: rootURL)
        let userID = UUID()
        let draft = postDraft()
        draftStore.save(
            PostDraftDiskState(
                drafts: [draft],
                serverAcceptedDraftIDs: [draft.id]
            ),
            for: userID
        )
        let repository = SocialRepositoryStub(
            overviews: [userID: socialOverview(id: userID)],
            createPostStatus: .published
        )
        let store = SocialStore(
            repository: repository,
            draftStore: draftStore
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        XCTAssertEqual(store.pendingDrafts.map(\.id), [draft.id])
        XCTAssertTrue(store.profilePendingDrafts.isEmpty)

        await store.retryPendingDrafts()

        XCTAssertTrue(store.pendingDrafts.isEmpty)
        XCTAssertTrue(store.serverAcceptedDraftIDs.isEmpty)
        XCTAssertTrue(draftStore.loadState(for: userID).drafts.isEmpty)
    }

    @MainActor
    func testSocialStorePublishesDifferentDraftsWithTheSameMedia() async {
        let userID = UUID()
        let firstDraft = postDraft()
        let secondDraft = postDraft()
        let repository = SocialRepositoryStub(overviews: [:])
        let store = SocialStore(
            repository: repository,
            pendingDrafts: [firstDraft, secondDraft],
            draftUserID: userID
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        await store.retryPendingDrafts()

        let createPostCount = await repository.createPostCount()
        XCTAssertEqual(createPostCount, 2)
        XCTAssertTrue(store.pendingDrafts.isEmpty)
    }

    @MainActor
    func testSocialStoreDeduplicatesPostsByStableID() throws {
        let id = UUID()
        let first = try socialPost(id: id)
        let duplicate = try socialPost(id: id, pixelWidth: 300)
        let second = try socialPost()

        let posts = SocialStore.deduplicatedPosts([first, duplicate, second])

        XCTAssertEqual(posts.map(\.id), [id, second.id])
        XCTAssertEqual(posts.first?.pixelWidth, first.pixelWidth)
    }

    @MainActor
    func testSocialStoreRemovesPublishedDraftWithoutDuplicateUpload() async {
        let userID = UUID()
        let draft = postDraft()
        let repository = SocialRepositoryStub(
            overviews: [:],
            createPostStatus: .published
        )
        let store = SocialStore(
            repository: repository,
            pendingDrafts: [draft],
            draftUserID: userID
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        let status = await store.publish(draft)
        let createPostCount = await repository.createPostCount()

        XCTAssertEqual(status, .published)
        XCTAssertTrue(store.pendingDrafts.isEmpty)
        XCTAssertFalse(store.failedDraftIDs.contains(draft.id))
        XCTAssertEqual(createPostCount, 1)
    }

    @MainActor
    func testSocialStoreRotatesTerminallyFailedDraftID() async {
        let userID = UUID()
        let draft = postDraft(recommendationTags: ["cafe", "travel"])
        let repository = SocialRepositoryStub(
            overviews: [:],
            createPostStatus: .failed
        )
        let store = SocialStore(
            repository: repository,
            pendingDrafts: [draft],
            draftUserID: userID
        )
        await repository.emit(session(userID: userID))
        await waitUntil { store.session?.userID == userID }

        let status = await store.publish(draft)

        let retryDraft = try? XCTUnwrap(store.pendingDrafts.first)
        XCTAssertEqual(status, .failed)
        XCTAssertNotEqual(retryDraft?.id, draft.id)
        XCTAssertEqual(retryDraft?.fullJPEG, draft.fullJPEG)
        XCTAssertEqual(retryDraft?.thumbnailJPEG, draft.thumbnailJPEG)
        XCTAssertEqual(retryDraft?.recommendationTags, draft.recommendationTags)
    }

    @MainActor
    func testAccountSwitchRejectsStalePublishCompletion() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let draftStore = PostDraftDiskStore(baseDirectoryURL: rootURL)
        let firstUserID = UUID()
        let secondUserID = UUID()
        let firstDraft = postDraft()
        let secondDraft = postDraft()
        draftStore.save([secondDraft], for: secondUserID)
        let repository = SocialRepositoryStub(
            overviews: [
                firstUserID: socialOverview(id: firstUserID),
                secondUserID: socialOverview(id: secondUserID),
            ],
            createPostDelayNanoseconds: 500_000_000,
            createPostIgnoresCancellation: true
        )
        let store = SocialStore(
            repository: repository,
            pendingDrafts: [firstDraft],
            draftUserID: firstUserID,
            draftStore: draftStore
        )
        await repository.emit(session(userID: firstUserID))
        await waitUntil { store.session?.userID == firstUserID }
        store.enqueuePublish(firstDraft)
        for _ in 0..<100 {
            if await repository.createPostCount() == 1 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        await repository.emit(session(userID: secondUserID))
        await waitUntil { store.authState == .signedIn(secondUserID) }
        await waitUntil { store.session?.userID == secondUserID }
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(store.pendingDrafts.map(\.id), [secondDraft.id])
        XCTAssertEqual(
            draftStore.load(for: firstUserID).map(\.id),
            [firstDraft.id]
        )
        XCTAssertEqual(
            draftStore.load(for: secondUserID).map(\.id),
            [secondDraft.id]
        )
    }

    @MainActor
    func testSocialStoreCoalescesInFlightMediaURLRequests() async throws {
        let post = try socialPost()
        let repository = SocialRepositoryStub(
            overviews: [:],
            mediaURLDelayNanoseconds: 30_000_000
        )
        let store = SocialStore(repository: repository)

        async let first = store.mediaURL(for: post, thumbnail: true)
        async let second = store.mediaURL(for: post, thumbnail: true)
        let urls = await [first, second]

        XCTAssertEqual(urls[0], urls[1])
        let count = await repository.authorizedMediaURLCount()
        XCTAssertEqual(count, 1)
    }

    func testSocialFeedDisplayAspectRatioPreservesPhotosAndCapsTallImages() {
        XCTAssertEqual(
            SocialFeedLayout.displayAspectRatio(pixelWidth: 100, pixelHeight: 100),
            1,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            SocialFeedLayout.displayAspectRatio(pixelWidth: 160, pixelHeight: 90),
            16 / 9,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            SocialFeedLayout.displayAspectRatio(pixelWidth: 9, pixelHeight: 16),
            9 / 16,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            SocialFeedLayout.displayAspectRatio(pixelWidth: 1, pixelHeight: 2),
            9 / 16,
            accuracy: 0.0001
        )
    }

    func testSocialFeedColumnsAppendToShortestColumn() throws {
        let first = try socialPost(pixelWidth: 100, pixelHeight: 100)
        let second = try socialPost(pixelWidth: 200, pixelHeight: 100)
        let third = try socialPost(pixelWidth: 100, pixelHeight: 200)
        let fourth = try socialPost(pixelWidth: 100, pixelHeight: 100)

        let columns = SocialFeedLayout.columns(for: [first, second, third, fourth])

        XCTAssertEqual(columns.count, 2)
        XCTAssertEqual(columns[0].map(\.id), [first.id, fourth.id])
        XCTAssertEqual(columns[1].map(\.id), [second.id, third.id])
        XCTAssertEqual(
            Set(columns.flatMap { $0.map(\.id) }),
            Set([first.id, second.id, third.id, fourth.id])
        )
    }

    func testSocialBookmarkReferenceDecodesServerSnapshot() throws {
        let postID = UUID()
        let data = Data(
            """
            {
              "post_id": "\(postID.uuidString)",
              "template_revision": 4,
              "created_at": "2026-09-05T08:00:00Z"
            }
            """.utf8
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let reference = try decoder.decode(SocialBookmarkReference.self, from: data)

        XCTAssertEqual(reference.postID, postID)
        XCTAssertEqual(reference.templateRevision, 4)
        XCTAssertEqual(
            reference.createdAt,
            ISO8601DateFormatter().date(from: "2026-09-05T08:00:00Z")
        )
    }

    @MainActor
    func testReferenceStoreReconcilesBookmarksAndClearsThemOnAccountSwitch() {
        let originalLocalItems = UserDefaults.standard.data(
            forKey: "firstgram.localReferenceItems"
        )
        let originalSelectedID = UserDefaults.standard.string(
            forKey: ReferenceStore.selectedIDKey
        )
        defer {
            if let originalLocalItems {
                UserDefaults.standard.set(
                    originalLocalItems,
                    forKey: "firstgram.localReferenceItems"
                )
            } else {
                UserDefaults.standard.removeObject(
                    forKey: "firstgram.localReferenceItems"
                )
            }
            if let originalSelectedID {
                UserDefaults.standard.set(
                    originalSelectedID,
                    forKey: ReferenceStore.selectedIDKey
                )
            } else {
                UserDefaults.standard.removeObject(
                    forKey: ReferenceStore.selectedIDKey
                )
            }
        }
        UserDefaults.standard.removeObject(forKey: "firstgram.localReferenceItems")
        UserDefaults.standard.removeObject(forKey: ReferenceStore.selectedIDKey)

        let firstUserID = UUID()
        let secondUserID = UUID()
        let firstPostID = UUID()
        let secondPostID = UUID()
        let store = ReferenceStore()
        store.updateSocialBookmarkSession(userID: firstUserID)
        store.reconcileSocialBookmarks(
            [
                .init(
                    postID: firstPostID,
                    templateRevision: 3,
                    createdAt: Date(timeIntervalSince1970: 100)
                )
            ],
            userID: firstUserID
        )

        XCTAssertEqual(store.savedItems.map(\.sourcePostID), [firstPostID])
        XCTAssertEqual(store.savedItems.first?.sourceTemplateRevision, 3)

        store.updateSocialBookmarkSession(userID: secondUserID)
        XCTAssertTrue(store.savedItems.isEmpty)

        store.reconcileSocialBookmarks(
            [
                .init(
                    postID: secondPostID,
                    templateRevision: 1,
                    createdAt: Date(timeIntervalSince1970: 200)
                )
            ],
            userID: secondUserID
        )
        XCTAssertEqual(store.savedItems.map(\.sourcePostID), [secondPostID])
    }

    @MainActor
    func testSocialStoreLoadsAndTogglesBookmarkSnapshots() async throws {
        let userID = UUID()
        let existingPostID = UUID()
        let existingReference = SocialBookmarkReference(
            postID: existingPostID,
            templateRevision: 2,
            createdAt: Date(timeIntervalSince1970: 100)
        )
        let post = try socialPost()
        let repository = SocialRepositoryStub(
            overviews: [userID: socialOverview(id: userID)],
            explorePosts: [post],
            bookmarkReferences: [existingReference]
        )
        let store = SocialStore(repository: repository)
        await repository.emit(session(userID: userID))
        await waitUntil { store.bookmarkReferences == [existingReference] }

        await store.toggleBookmark(post)

        XCTAssertEqual(
            Set(store.bookmarkReferences?.map(\.postID) ?? []),
            Set([existingPostID, post.id])
        )

        let removed = await store.toggleBookmark(
            postID: post.id,
            templateRevision: post.templateRevision
        )

        XCTAssertEqual(removed, false)
        XCTAssertEqual(store.bookmarkReferences?.map(\.postID), [existingPostID])
    }

    private func socialOverview(
        id: UUID,
        bio: String? = nil,
        followerCount: Int = 0
    ) -> SocialProfileOverview {
        .init(
            id: id,
            handle: "camera.user",
            displayName: nil,
            bio: bio,
            avatarPath: nil,
            postCount: 0,
            flowerCount: 0,
            followerCount: followerCount,
            viewerFollowing: false
        )
    }

    private func session(userID: UUID) -> AuthSession {
        .init(userID: userID)
    }

    private func postDraft(id: UUID = UUID(), recommendationTags: [String] = []) -> PostDraft {
        .init(
            id: id,
            fullJPEG: Data([0xff, 0xd8, 0xff]),
            thumbnailJPEG: Data([0xff, 0xd8, 0xff]),
            pixelWidth: 10,
            pixelHeight: 20,
            caption: nil,
            location: nil,
            preciseCoordinate: nil,
            recommendationTags: recommendationTags
        )
    }

    private func kitDraft(title: String) -> KitDraft {
        KitDraft(
            id: UUID(),
            title: title,
            description: "",
            price: 30,
            photos: [],
            updatedAt: Date()
        )
    }

    private func socialPost(
        id: UUID = UUID(),
        authorID: UUID = UUID(),
        pixelWidth: Int = 100,
        pixelHeight: Int = 200
    ) throws -> SocialPost {
        let data = Data(
            """
            {
              "id": "\(id.uuidString)",
              "author_id": "\(authorID.uuidString)",
              "handle": "firstgram",
              "display_name": null,
              "avatar_path": null,
              "location_id": null,
              "location_name": null,
              "latitude": null,
              "longitude": null,
              "caption": null,
              "full_path": "full.jpg",
              "thumbnail_path": "thumb.jpg",
              "pixel_width": \(pixelWidth),
              "pixel_height": \(pixelHeight),
              "flower_count": 1,
              "published_at": "2026-07-30T00:00:00Z",
              "score": 0.5,
              "viewer_flowered": false,
              "viewer_bookmarked": false,
              "is_public": true
            }
            """.utf8
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SocialPost.self, from: data)
    }

    private func gpsJPEG(latitude: Double, longitude: Double) throws -> Data {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image {
            UIColor.systemPink.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            output,
            "public.jpeg" as CFString,
            1,
            nil
        ))
        let gps: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: abs(latitude),
            kCGImagePropertyGPSLatitudeRef: latitude < 0 ? "S" : "N",
            kCGImagePropertyGPSLongitude: abs(longitude),
            kCGImagePropertyGPSLongitudeRef: longitude < 0 ? "W" : "E",
        ]
        let metadata: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: gps,
            kCGImageDestinationLossyCompressionQuality: 1,
        ]
        CGImageDestinationAddImage(destination, cgImage, metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func containsGPSMetadata(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any]
        else { return false }
        return properties[kCGImagePropertyGPSDictionary] != nil
    }

    @MainActor
    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for social state")
    }
}

private struct FixedPostPlaceResolver: PostPlaceResolving {
    let result: LocationSummary?

    func locationSummary(for coordinate: GeoCoordinate) async -> LocationSummary? {
        result
    }
}

private actor UploadProgressRecorder {
    var values: [Double] = []
    func append(_ value: Double) { values.append(value) }
}

private final class RemoteMediaURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let (response, data) = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor SocialDebugRequestGate {
    nonisolated let entered = XCTestExpectation(description: "request entered")
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    func wait() async {
        guard !isReleased else { return }
        entered.fulfill()
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        isReleased = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor SocialRepositoryStub: SocialRepository {
    private var debugGates: [String: SocialDebugRequestGate] = [:]
    private var debugFollowCalls = 0
    private var debugBlockFailure = false
    private var debugBookmarkFailure = false
    private var activityEvents: [ActivityEvent] = []

    func setDebugGate(_ gate: SocialDebugRequestGate?, operation: String) { debugGates[operation] = gate }
    func setDebugOverview(_ overview: SocialProfileOverview, userID: UUID) { overviews[userID] = overview }
    func setDebugBlockFailure(_ value: Bool) { debugBlockFailure = value }
    func setActivityEvents(_ events: [ActivityEvent]) { activityEvents = events }
    func setDebugBookmarkFailure(_ value: Bool) { debugBookmarkFailure = value }
    func setDebugBookmarks(_ references: [SocialBookmarkReference]) { bookmarkReferences = references }
    func debugCallCount(_ operation: String) -> Int { operation == "flower" ? flowerCalls : debugFollowCalls }

    nonisolated let sessionStream: AsyncStream<AuthSession?>
    private let sessionContinuation: AsyncStream<AuthSession?>.Continuation
    private var currentUserID: UUID?
    private var overviews: [UUID: SocialProfileOverview]
    private let createPostDelayNanoseconds: UInt64
    private let createPostFailure: Bool
    private let createPostIgnoresCancellation: Bool
    private let createPostStatus: PostStatus
    private let mediaURLDelayNanoseconds: UInt64
    private let locationsByMinLatitude: [Double: [LocationSummary]]
    private let locationDelayNanosecondsByMinLatitude: [Double: UInt64]
    private var locationPostsByLocationID: [UUID: [SocialPost]]
    private let locationPostFailures: Set<UUID>
    private let kitMapPhotosByLocationID: [UUID: [KitMapPhoto]]
    private let kitMapPhotoFailures: Set<UUID>
    private var explorePosts: [SocialPost]
    private let explorePageSize: Int?
    private var exploreRequests: [UUID?] = []
    private var failingExploreCursor: UUID?
    private var failNextExplore = false
    private var feedSeenReports: [[UUID]] = []
    private var exploreSeenCounts: [Int] = []
    private var profilePostsByUser: [UUID: [SocialPost]]
    private var profilePostFetches = 0
    func profilePostFetchCount() -> Int { profilePostFetches }
    private let deletePostFailure: Bool
    private var createPostCalls = 0
    private var currentCreatePostCalls = 0
    private var maximumConcurrentCreatePosts = 0
    private var authorizedMediaURLCalls = 0
    private var followResult = FollowResult(active: false, count: 0)
    private var followFailure = false
    private var bioAccepted = true
    private var requestedProfileBio: String?
    private var requestedAvatarJPEG: Data?
    private var requestedProfileLink: ProfileLinkUpdate?
    private var flowerLostResponses = 0
    func loseFlowerResponses(_ count: Int) { flowerLostResponses = count }
    private var flowerStates: [UUID: Bool] = [:]
    private var flowerCalls = 0
    private var blockCalls = 0
    private var reportCalls = 0
    private var deletePostCalls: [UUID] = []
    private var signInEmail: String?
    private var signInPassword: String?
    private var signInFailure = false
    private var accountDeletionFailure = false
    private var magicLinkEmail: String?
    private var magicLinkFailure = false
    private var appleCredentials: AppleCredentials?
    private var profileIDStatus: ProfileIDStatus
    private var bookmarkReferences: [SocialBookmarkReference]
    private var compliancePreferences = CompliancePreferences(
        age13OrOver: true,
        ageConfirmedAt: Date(),
        moderationConsent: true,
        moderationConsentUpdatedAt: Date(),
        analyticsConsent: true,
        privacyNoticeVersion: CompliancePreferences.combinedNoticeVersion,
        analyticsConsentUpdatedAt: Date()
    )
    private var combinedConsentRequestsFail = false
    func failCombinedConsentRequests() { combinedConsentRequestsFail = true }
    func recoverConsentRequests() { combinedConsentRequestsFail = false }

    func fetchCombinedPrivacyPreferences() async throws -> CompliancePreferences {
        if combinedConsentRequestsFail { throw URLError(.unsupportedURL) }
        return compliancePreferences
    }

    func updateCombinedPrivacyPreferences(age13OrOver: Bool, allowed: Bool, noticeVersion: String) async throws -> CompliancePreferences {
        if combinedConsentRequestsFail { throw URLError(.unsupportedURL) }
        compliancePreferences = .init(age13OrOver: age13OrOver, ageConfirmedAt: Date(),
                                      moderationConsent: allowed, moderationConsentUpdatedAt: Date(),
                                      analyticsConsent: allowed, privacyNoticeVersion: noticeVersion,
                                      analyticsConsentUpdatedAt: Date())
        return compliancePreferences
    }

    func updateAnalyticsPreferences(allowed: Bool, noticeVersion: String) async throws -> CompliancePreferences {
        if combinedConsentRequestsFail { throw URLError(.notConnectedToInternet) }
        compliancePreferences.analyticsConsent = allowed
        compliancePreferences.privacyNoticeVersion = noticeVersion
        compliancePreferences.analyticsConsentUpdatedAt = Date()
        return compliancePreferences
    }

    init(
        overviews: [UUID: SocialProfileOverview],
        createPostDelayNanoseconds: UInt64 = 0,
        createPostFailure: Bool = false,
        createPostIgnoresCancellation: Bool = false,
        createPostStatus: PostStatus = .published,
        mediaURLDelayNanoseconds: UInt64 = 0,
        profileIDClaimed: Bool = true,
        locationsByMinLatitude: [Double: [LocationSummary]] = [:],
        locationDelayNanosecondsByMinLatitude: [Double: UInt64] = [:],
        locationPostsByLocationID: [UUID: [SocialPost]] = [:],
        locationPostFailures: Set<UUID> = [],
        kitMapPhotosByLocationID: [UUID: [KitMapPhoto]] = [:],
        kitMapPhotoFailures: Set<UUID> = [],
        explorePosts: [SocialPost] = [],
        explorePageSize: Int? = nil,
        profilePostsByUser: [UUID: [SocialPost]] = [:],
        deletePostFailure: Bool = false,
        bookmarkReferences: [SocialBookmarkReference] = []
    ) {
        let pair = AsyncStream<AuthSession?>.makeStream()
        sessionStream = pair.stream
        sessionContinuation = pair.continuation
        self.overviews = overviews
        self.createPostDelayNanoseconds = createPostDelayNanoseconds
        self.createPostFailure = createPostFailure
        self.createPostIgnoresCancellation = createPostIgnoresCancellation
        self.createPostStatus = createPostStatus
        self.mediaURLDelayNanoseconds = mediaURLDelayNanoseconds
        self.locationsByMinLatitude = locationsByMinLatitude
        self.locationDelayNanosecondsByMinLatitude = locationDelayNanosecondsByMinLatitude
        self.locationPostsByLocationID = locationPostsByLocationID
        self.locationPostFailures = locationPostFailures
        self.kitMapPhotosByLocationID = kitMapPhotosByLocationID
        self.kitMapPhotoFailures = kitMapPhotoFailures
        self.explorePosts = explorePosts
        self.explorePageSize = explorePageSize
        self.profilePostsByUser = profilePostsByUser
        self.deletePostFailure = deletePostFailure
        self.bookmarkReferences = bookmarkReferences
        profileIDStatus = .init(
            profileID: "camera.user",
            isClaimed: profileIDClaimed
        )
    }

    nonisolated func observeSession() -> AsyncStream<AuthSession?> { sessionStream }
    func fetchRevenueCatAppUserID() async throws -> UUID {
        throw URLError(.unsupportedURL)
    }

    func emit(_ session: AuthSession?) {
        currentUserID = session?.userID
        sessionContinuation.yield(session)
    }

    func setFollowResult(_ result: FollowResult) {
        followResult = result
        followFailure = false
    }

    func setFollowFailure(_ value: Bool) {
        followFailure = value
    }

    func setBioAccepted(_ value: Bool) {
        bioAccepted = value
    }

    func setMagicLinkFailure(_ value: Bool) {
        magicLinkFailure = value
    }

    func setSignInFailure(_ value: Bool) {
        signInFailure = value
    }

    func requestedSignInCredentials() -> (email: String?, password: String?) {
        (signInEmail, signInPassword)
    }

    func setCompliancePreferences(
        age13OrOver: Bool,
        moderationConsent: Bool
    ) {
        compliancePreferences = .init(
            age13OrOver: age13OrOver,
            ageConfirmedAt: age13OrOver ? Date() : nil,
            moderationConsent: moderationConsent,
            moderationConsentUpdatedAt: Date()
        )
    }

    func requestedMagicLinkEmail() -> String? {
        magicLinkEmail
    }

    func receivedAppleCredentials() -> AppleCredentials? {
        appleCredentials
    }

    func createPostCount() -> Int { createPostCalls }

    func maximumConcurrentCreatePostCount() -> Int {
        maximumConcurrentCreatePosts
    }

    func authorizedMediaURLCount() -> Int { authorizedMediaURLCalls }

    func requestedProfileUpdate() -> (bio: String?, avatarJPEG: Data?) {
        (requestedProfileBio, requestedAvatarJPEG)
    }

    func requestedLinkUpdate() -> ProfileLinkUpdate? { requestedProfileLink }

    func selfActionCallCounts() -> (flower: Int, block: Int, report: Int) {
        (flowerCalls, blockCalls, reportCalls)
    }

    func deletedPostIDs() -> [UUID] {
        deletePostCalls
    }

    func fetchProfileIDStatus() async throws -> ProfileIDStatus {
        profileIDStatus
    }

    func claimProfileID(_ value: String) async throws -> String {
        // Mirrors claim_profile_id: compliance:age-required before any claim.
        guard compliancePreferences.age13OrOver else { throw ProfileIDClaimError.ageRequired }
        if value == "taken.id" { throw ProfileIDClaimError.taken }
        if profileIDStatus.isClaimed {
            guard profileIDStatus.profileID == value else {
                throw StubError.profileIDImmutable
            }
            return value
        }
        profileIDStatus = .init(profileID: value, isClaimed: true)
        return value
    }

    func fetchCompliancePreferences() async throws -> CompliancePreferences {
        compliancePreferences
    }

    func updateCompliancePreferences(
        age13OrOver: Bool,
        moderationConsent: Bool
    ) async throws -> CompliancePreferences {
        compliancePreferences = .init(
            age13OrOver: age13OrOver,
            ageConfirmedAt: age13OrOver ? Date() : nil,
            moderationConsent: moderationConsent,
            moderationConsentUpdatedAt: Date()
        )
        return compliancePreferences
    }

    func signInWithApple(
        identityToken: String,
        nonce: String?,
        fullName: String?
    ) async throws {
        if signInFailure { throw StubError.magicLink }
        appleCredentials = .init(
            identityToken: identityToken,
            nonce: nonce,
            fullName: fullName
        )
    }

    func signIn(email: String, password: String) async throws {
        if signInFailure { throw StubError.magicLink }
        signInEmail = email
        signInPassword = password
    }
    func sendMagicLink(email: String) async throws {
        if magicLinkFailure { throw StubError.magicLink }
        magicLinkEmail = email
    }
    func handleAuthCallback(_ url: URL) async throws {}
    func signOut() async throws { emit(nil) }
    func exploreRequestIDs() -> [UUID?] { exploreRequests }
    func setExplorePosts(_ posts: [SocialPost], failingAfter: UUID? = nil) {
        explorePosts = posts
        failingExploreCursor = failingAfter
    }
    func failNextExploreRequest() { failNextExplore = true }
    func seenReports() -> [[UUID]] { feedSeenReports }
    func seenCountsAtExploreRequest() -> [Int] { exploreSeenCounts }
    func recordFeedSeen(postIDs: [UUID]) async throws {
        try await Task.sleep(for: .milliseconds(50))
        feedSeenReports.append(postIDs)
    }

    func fetchExplore(cursor: FeedCursor?) async throws -> FeedPage {
        exploreRequests.append(cursor?.id)
        exploreSeenCounts.append(feedSeenReports.count)
        if failNextExplore {
            failNextExplore = false
            throw URLError(.networkConnectionLost)
        }
        if let failingExploreCursor, cursor?.id == failingExploreCursor { throw URLError(.networkConnectionLost) }
        guard let explorePageSize else { return .init(posts: explorePosts, nextCursor: nil) }
        let start = cursor.flatMap { cursor in explorePosts.firstIndex { $0.id == cursor.id } }.map { $0 + 1 } ?? 0
        let posts = Array(explorePosts.dropFirst(start).prefix(explorePageSize))
        let next = start + posts.count < explorePosts.count ? posts.last.map {
            FeedCursor(score: $0.score, flowerCount: $0.flowerCount, publishedAt: $0.publishedAt, id: $0.id)
        } : nil
        return .init(posts: posts, nextCursor: next)
    }
    func fetchBookmarkRecommendations(cursor: FeedCursor?) async throws -> FeedPage {
        .init(posts: [], nextCursor: nil)
    }
    func fetchBookmarkReferences() async throws -> [SocialBookmarkReference] {
        let snapshot = bookmarkReferences
        await debugGates["bookmarks"]?.wait()
        return snapshot
    }
    func fetchActivity(
        scope: ActivityScope,
        cursor: ActivityCursor?
    ) async throws -> ActivityPage {
        .init(events: activityEvents, nextCursor: nil)
    }
    func fetchLocationPosts(
        locationID: UUID,
        sort: LocationFeedSort,
        cursor: FeedCursor?
    ) async throws -> FeedPage {
        if locationPostFailures.contains(locationID) {
            throw StubError.locationPosts
        }
        return .init(
            posts: locationPostsByLocationID[locationID] ?? [],
            nextCursor: nil
        )
    }
    func fetchLocations(
        minLatitude: Double,
        minLongitude: Double,
        maxLatitude: Double,
        maxLongitude: Double
    ) async throws -> [LocationSummary] {
        if let delay = locationDelayNanosecondsByMinLatitude[minLatitude] {
            await Task.detached {
                try? await Task.sleep(nanoseconds: delay)
            }.value
        }
        return locationsByMinLatitude[minLatitude] ?? []
    }
    func fetchProfileOverview(userID: UUID) async throws -> SocialProfileOverview {
        guard let overview = overviews[userID] else { throw StubError.missingProfile }
        await debugGates["profile"]?.wait()
        return overview
    }
    func fetchProfilePosts(userID: UUID) async throws -> [SocialPost] {
        profilePostFetches += 1
        return profilePostsByUser[userID] ?? []
    }
    func createPost(draft: PostDraft) async throws -> PostStatus {
        createPostCalls += 1
        currentCreatePostCalls += 1
        maximumConcurrentCreatePosts = max(
            maximumConcurrentCreatePosts,
            currentCreatePostCalls
        )
        defer { currentCreatePostCalls -= 1 }
        if createPostDelayNanoseconds > 0 {
            if createPostIgnoresCancellation {
                await Task.detached {
                    try? await Task.sleep(
                        nanoseconds: self.createPostDelayNanoseconds
                    )
                }.value
            } else {
                try await Task.sleep(nanoseconds: createPostDelayNanoseconds)
            }
        }
        if createPostFailure { throw StubError.createPost }
        return createPostStatus
    }
    func setFlower(postID: UUID, active: Bool) async throws -> (active: Bool, count: Int) {
        flowerCalls += 1
        await debugGates["flower"]?.wait()
        flowerStates[postID] = active
        if flowerLostResponses > 0 {
            flowerLostResponses -= 1
            throw URLError(.networkConnectionLost)
        }
        return (active, active ? 1 : 0)
    }
    func confirmedFlower(postID: UUID) -> Bool { flowerStates[postID] ?? false }
    func toggleFlower(postID: UUID) async throws -> (active: Bool, count: Int) {
        flowerCalls += 1
        await debugGates["flower"]?.wait()
        return (false, 0)
    }
    func toggleBookmark(postID: UUID) async throws -> Bool {
        await debugGates["bookmarkCommand"]?.wait()
        if debugBookmarkFailure { throw URLError(.networkConnectionLost) }
        if bookmarkReferences.contains(where: { $0.postID == postID }) {
            bookmarkReferences.removeAll { $0.postID == postID }
            return false
        }
        bookmarkReferences.insert(
            .init(postID: postID, templateRevision: 1, createdAt: Date()),
            at: 0
        )
        return true
    }
    func toggleFollow(userID: UUID) async throws -> FollowResult {
        debugFollowCalls += 1
        await debugGates["follow"]?.wait()
        if followFailure { throw StubError.follow }
        return followResult
    }
    func updateProfile(
        userID: UUID,
        bio: String?,
        link: ProfileLinkUpdate?,
        avatarJPEG: Data?
    ) async throws -> Bool {
        requestedProfileBio = bio
        requestedAvatarJPEG = avatarJPEG
        requestedProfileLink = link
        guard bioAccepted else { return false }
        if let currentUserID { overviews[currentUserID]?.bio = bio }
        if let link {
            overviews[userID]?.linkTitle = link.url == nil ? nil : link.title
            overviews[userID]?.linkURL = link.url
        }
        if avatarJPEG != nil {
            overviews[userID]?.avatarPath = "\(userID.uuidString.lowercased())/avatar.jpg"
        }
        return true
    }
    func report(postID: UUID, reason: ReportReason) async throws -> ReportSubmission {
        reportCalls += 1
        return .init(reportID: UUID(), status: "submitted")
    }
    func block(userID: UUID) async throws {
        blockCalls += 1
        if debugBlockFailure { throw URLError(.networkConnectionLost) }
    }
    func fetchBlockedUsers() async throws -> [BlockedUser] { [] }
    func unblock(userID: UUID) async throws {}
    func deletePost(postID: UUID) async throws {
        deletePostCalls.append(postID)
        if deletePostFailure { throw StubError.deletePost }
        explorePosts.removeAll { $0.id == postID }
        for userID in Array(profilePostsByUser.keys) {
            profilePostsByUser[userID]?.removeAll { $0.id == postID }
        }
        for locationID in Array(locationPostsByLocationID.keys) {
            locationPostsByLocationID[locationID]?.removeAll { $0.id == postID }
        }
    }
    func fetchTemplateStatuses(postIDs: [UUID]) async throws -> [SocialTemplateStatus] {
        postIDs.map { .init(postID: $0, templateRevision: 1, available: true) }
    }
    func setPostTemplatePermission(postID: UUID, allowsTemplateUse: Bool) async throws -> SocialTemplateStatus {
        .init(postID: postID, templateRevision: 2, available: allowsTemplateUse)
    }
    func setAccountDeletionFailure(_ value: Bool) { accountDeletionFailure = value }
    func deleteAccount() async throws {
        if accountDeletionFailure { throw URLError(.cancelled) }
        emit(nil)
    }
    func authorizedMediaURL(
        postID: UUID,
        variant: String,
        purpose: PostMediaPurpose
    ) async throws -> URL {
        authorizedMediaURLCalls += 1
        if mediaURLDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: mediaURLDelayNanoseconds)
        }
        return URL(string: "https://media.example/\(postID.uuidString)/\(variant)")!
    }
    nonisolated func publicAvatarURL(path: String) -> URL? { nil }
    nonisolated func publicPostMediaURL(path: String) -> URL? { nil }
    func fetchStore() async throws -> StoreSnapshot { throw URLError(.unsupportedURL) }
    func fetchKitMapPhotos(locationID: UUID) async throws -> [KitMapPhoto] {
        if kitMapPhotoFailures.contains(locationID) {
            throw StubError.kitMapPhotos
        }
        return kitMapPhotosByLocationID[locationID] ?? []
    }
    func purchaseKit(kitID: UUID) async throws -> KitPurchaseCommandResult { throw URLError(.unsupportedURL) }
    private var kitPhotoAssets: [KitPhotoAsset] = []
    func setKitPhotos(_ photos: [KitPhotoAsset]) { kitPhotoAssets = photos }
    func kitPhotos(kitID: UUID) async throws -> [KitPhotoAsset] { kitPhotoAssets }
    func rateKit(kitID: UUID, rating: Int) async throws -> KitRatingSummary {
        throw URLError(.unsupportedURL)
    }
    func fetchMembershipStatus() async throws -> MembershipStatus {
        .init(isPro: false, applicationStatus: nil, isCreator: false)
    }
    func redeemInvite(code: String) async throws -> String { throw URLError(.unsupportedURL) }
    func createCreatorInvite() async throws -> CreatorInviteCreated { throw URLError(.unsupportedURL) }
    func listCreatorInvites() async throws -> [CreatorInviteSummary] { [] }
    func revokeCreatorInvite(id: UUID) async throws { throw URLError(.unsupportedURL) }
    func requestCreatorReview() async throws -> String? { throw URLError(.unsupportedURL) }
    func listCreatorApplications() async throws -> [CreatorApplicationSummary] { [] }
    func reviewCreatorApplication(applicantID: UUID, approve: Bool, note: String?) async throws -> String? {
        throw URLError(.unsupportedURL)
    }
    func creatorKitUploadSlots(count: Int) async throws -> [KitUploadSlot] { throw URLError(.unsupportedURL) }
    func uploadKitPhoto(_ data: Data, target: KitUploadTarget) async throws { throw URLError(.unsupportedURL) }
    func saveCreatorKit(_ input: CreatorKitInput) async throws -> UUID { throw URLError(.unsupportedURL) }
    func publishCreatorKit(kitID: UUID) async throws { throw URLError(.unsupportedURL) }
    func fetchCreatorEarnings() async throws -> CreatorEarningsOverview { throw URLError(.unsupportedURL) }
    func setCreatorPayoutAccount(_ input: CreatorPayoutAccountInput) async throws { throw URLError(.unsupportedURL) }
    func requestCreatorPayout(amountTWD: Int) async throws -> CreatorPayoutReceipt { throw URLError(.unsupportedURL) }

    private enum StubError: Error {
        case missingProfile
        case createPost
        case follow
        case magicLink
        case profileIDImmutable
        case locationPosts
        case kitMapPhotos
        case deletePost
    }

    struct AppleCredentials: Sendable {
        let identityToken: String
        let nonce: String?
        let fullName: String?
    }
}


final class AppThemeTests: XCTestCase {
    func testUnselectedAndInvalidPreferencesStillRequireSelection() {
        let name = "AppThemeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let fresh = AppThemeStore(defaults: defaults)
        XCTAssertNil(fresh.selection)
        XCTAssertEqual(fresh.current, .greenPink)
        defaults.set("retired-theme", forKey: AppThemeStore.selectionKey)
        XCTAssertNil(AppThemeStore(defaults: defaults).selection)
    }

    func testBrowsingDoesNotPersistAndConfirmationSurvivesRelaunch() {
        let name = "AppThemeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AppThemeStore(defaults: defaults)
        var preview = store.current
        preview = preview.adjacent(1)!
        XCTAssertEqual(preview, .blueOrange)
        XCTAssertNil(defaults.string(forKey: AppThemeStore.selectionKey))
        store.select(preview)
        XCTAssertEqual(AppThemeStore(defaults: defaults).selection, .blueOrange)
        store.select(.purpleYellow)
        XCTAssertEqual(AppThemeStore(defaults: defaults).selection, .purpleYellow)
    }

    func testCarouselEndsDoNotWrap() {
        XCTAssertNil(AppTheme.greenPink.adjacent(-1))
        XCTAssertEqual(AppTheme.greenPink.adjacent(1), .blueOrange)
        XCTAssertEqual(AppTheme.blueOrange.adjacent(1), .purpleYellow)
        XCTAssertEqual(AppTheme.purpleYellow.adjacent(-1), .blueOrange)
        XCTAssertNil(AppTheme.purpleYellow.adjacent(1))
    }

    func testOnboardingOrdersThemeBeforeTutorialAndWaitsForOtherPresentations() {
        XCTAssertNil(CameraOnboardingPolicy.next(isCamera: false, hasTheme: false, tutorialPending: true, isBlocked: false))
        // Choosing from Settings must not open the queued camera tutorial over Settings.
        XCTAssertNil(CameraOnboardingPolicy.next(isCamera: false, hasTheme: true, tutorialPending: true, isBlocked: false))
        XCTAssertEqual(CameraOnboardingPolicy.next(isCamera: true, hasTheme: false, tutorialPending: true, isBlocked: false), .theme)
        XCTAssertNil(CameraOnboardingPolicy.next(isCamera: true, hasTheme: true, tutorialPending: true, isBlocked: true))
        XCTAssertEqual(CameraOnboardingPolicy.next(isCamera: true, hasTheme: true, tutorialPending: true, isBlocked: false), .tutorial)
        XCTAssertNil(CameraOnboardingPolicy.next(isCamera: true, hasTheme: true, tutorialPending: false, isBlocked: false))
        XCTAssertEqual(CameraOnboardingPolicy.next(isCamera: true, hasTheme: false, tutorialPending: false, isBlocked: false), .theme)
    }

    @MainActor
    func testBrandColorsParticipateInSwiftUIObservation() {
        let original = AppThemeStore.shared.current
        defer { AppThemeStore.shared.select(original) }
        let changed = expectation(description: "A rendered Brand color invalidates when the theme changes")
        withObservationTracking {
            _ = Brand.pink
            _ = Brand.green
        } onChange: {
            changed.fulfill()
        }
        AppThemeStore.shared.select(original == .purpleYellow ? .blueOrange : .purpleYellow)
        wait(for: [changed], timeout: 1)
    }

    @MainActor
    func testExistingCameraLayersRecolorWithoutChangingGeometry() throws {
        let original = AppThemeStore.shared.current
        defer { AppThemeStore.shared.select(original) }
        let view = CameraRenderView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        view.layoutIfNeeded()
        let layer = try XCTUnwrap(view.layer.sublayers?.first(where: { $0.name == "camera.reference.body" }) as? CAShapeLayer)
        let path = layer.path
        let dash = layer.lineDashPattern
        let frame = layer.frame
        AppThemeStore.shared.select(.blueOrange)
        view.applyTheme()
        XCTAssertEqual(layer.strokeColor, AppTheme.blueOrange.targetUIColor.cgColor)
        XCTAssertEqual(layer.path, path)
        XCTAssertEqual(layer.lineDashPattern, dash)
        XCTAssertEqual(layer.frame, frame)
        XCTAssertTrue(view.layer.sublayers?.contains(where: { $0 === layer }) == true)
    }

    @MainActor
    func testCarouselLayoutsAtStandardAndAccessibilitySizes() async throws {
        for theme in AppTheme.allCases {
            for largeText in [false, true] {
                let size = largeText ? CGSize(width: 320, height: 568) : CGSize(width: 390, height: 844)
                let host = UIHostingController(rootView: ThemePickerView(initialTheme: theme)
                    .environment(\.dynamicTypeSize, largeText ? .accessibility5 : .large)
                    .environment(\.locale, Locale(identifier: "zh-Hant")))
                let window = UIWindow(frame: CGRect(origin: .zero, size: size))
                window.rootViewController = host
                window.makeKeyAndVisible()
                host.view.frame = window.bounds
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(200))
                let image = UIGraphicsImageRenderer(size: size).image { _ in
                    host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                let attachment = XCTAttachment(image: image)
                attachment.name = "carousel-\(theme.rawValue)-\(largeText ? "large-text" : "standard")"
                attachment.lifetime = .keepAlways
                add(attachment)
                window.isHidden = true
            }
        }
    }

    @MainActor
    func testThemePreviewRendering() throws {
        for theme in AppTheme.allCases {
            let renderer = ImageRenderer(content: ThemeAlignmentPreview(theme: theme)
                .frame(width: 320, height: 300).background(Color.black))
            let image = try XCTUnwrap(renderer.uiImage)
            let attachment = XCTAttachment(image: image)
            attachment.name = "theme-\(theme.rawValue)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}


final class CameraAIHapticTests: XCTestCase {
    @MainActor
    func testChargingPatternIsValidShortAndSilent() throws {
        let pattern = try CameraControlHaptics.chargingPattern()
        XCTAssertGreaterThan(pattern.duration, 0.45)
        XCTAssertLessThan(pattern.duration, 0.7)
        let dictionary = try pattern.exportDictionary()
        let data = try JSONSerialization.data(withJSONObject: dictionary)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("HapticContinuous"))
        XCTAssertTrue(text.contains("HapticTransient"))
        XCTAssertFalse(text.contains("AudioContinuous"))
        XCTAssertFalse(text.contains("AudioCustom"))
    }
}

@MainActor
private final class CameraHapticPlaybackStub: CameraControlHapticPlayback {
    var starts: [(Error?) -> Void] = []
    var plays: [Bool] = []
    var failPlayback = false
    func start(completion: @escaping (Error?) -> Void) { starts.append(completion) }
    func play(charging: Bool) throws {
        if failPlayback { throw NSError(domain: "test.haptics", code: 1) }
        plays.append(charging)
    }
    func cancel() {}
}

final class CameraControlHapticReplayTests: XCTestCase {
    @MainActor
    func testEveryRepeatedControlTapPlaysIncludingAIOnAndOff() async {
        var engines: [CameraHapticPlaybackStub] = []
        let sut = CameraControlHaptics(makePlayback: {
            let engine = CameraHapticPlaybackStub()
            engines.append(engine)
            return engine
        }, fallback: { XCTFail("unexpected fallback") })
        let taps = [true, false, true, false, false, false]
        for charging in taps {
            sut.tap(charging: charging)
            engines.last?.starts.last?(nil)
            await Task.yield()
        }
        XCTAssertEqual(engines.count, taps.count)
        XCTAssertEqual(engines.flatMap(\.plays), taps)
    }

    @MainActor
    func testLateStartCannotPlayAfterAnotherControlOrLeavingCamera() async {
        let engine = CameraHapticPlaybackStub()
        let sut = CameraControlHaptics(makePlayback: { engine }, fallback: { XCTFail("unexpected fallback") })
        sut.tap(charging: true)
        sut.tap(charging: false)
        engine.starts[1](nil)
        await Task.yield()
        engine.starts[0](NSError(domain: "old.start", code: 1))
        await Task.yield()
        XCTAssertEqual(engine.plays, [false])
        sut.tap(charging: true)
        sut.cancel()
        engine.starts[2](nil)
        await Task.yield()
        XCTAssertEqual(engine.plays, [false])
        sut.tap(charging: true)
        engine.starts[3](nil)
        await Task.yield()
        XCTAssertEqual(engine.plays, [false, true])
    }

    @MainActor
    func testEngineFailureFallsBackAndNextTapCreatesFreshPlayback() async {
        let engines = [CameraHapticPlaybackStub(), CameraHapticPlaybackStub()]
        var creations = 0
        var fallbacks = 0
        let sut = CameraControlHaptics(makePlayback: {
            defer { creations += 1 }
            return engines[creations]
        }, fallback: { fallbacks += 1 })
        sut.tap(charging: true)
        engines[0].starts[0](NSError(domain: "engine.stopped", code: 1))
        await Task.yield()
        sut.tap(charging: false)
        engines[1].starts[0](nil)
        await Task.yield()
        XCTAssertEqual(fallbacks, 1)
        XCTAssertEqual(creations, 2)
        XCTAssertEqual(engines[1].plays, [false])
    }
}

@MainActor
final class ReferencePreviewPerformanceTests: XCTestCase {
    // One run hung in the full suite and never reproduced in 50 isolated
    // iterations. With `xcodebuild -test-timeouts-enabled YES` a hang fails
    // after a minute instead of blocking the whole run.
    override func setUp() {
        super.setUp()
        executionTimeAllowance = 60
    }

    private func fixture(width: Int = 3000, height: Int = 3000) -> UIImage {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemOrange.setFill(); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            UIColor.systemBlue.setFill(); context.fill(CGRect(x: 0, y: 0, width: width / 3, height: height / 2))
        }
    }
    func testPreviewBudgetEvictsUnsavedCardsAndPinsSelection() async throws {
        let store = ReferenceStore()
        let image = fixture()
        let selected = try await store.makeInMemoryReference(image)
        store.select(selected)
        var oldest: ReferenceItem?
        for _ in 0..<9 {
            let item = try await store.makeInMemoryReference(image)
            if oldest == nil { oldest = item }
            XCTAssertLessThanOrEqual(store.imageCacheCost, ReferenceStore.imageCacheBudget)
        }
        XCTAssertNotNil(store.image(for: selected))
        XCTAssertFalse(store.libraryItems.contains { $0.id == oldest?.id })
        XCTAssertLessThanOrEqual(store.libraryItems.count, ReferenceStore.maxInMemoryLibraryItems)
        XCTAssertEqual(image.cgImage?.width, 3000)
    }
    func testReloadableMetadataSurvivesBudgetEviction() async throws {
        let store = ReferenceStore()
        let image = fixture()
        let first = try await store.makeInMemoryReference(image, photoAssetLocalIdentifier: "reloadable-test")
        for _ in 0..<5 { _ = try await store.makeInMemoryReference(image) }
        XCTAssertTrue(store.libraryItems.contains { $0.id == first.id })
        XCTAssertNil(store.image(for: first))
        XCTAssertLessThanOrEqual(store.imageCacheCost, ReferenceStore.imageCacheBudget)
    }
    func testReferenceAndThumbnailAreBoundedButShareUsesOriginal() async throws {
        let store = ReferenceStore()
        let original = fixture(width: 4000, height: 3000)
        let item = try await store.makeInMemoryReference(original, originalSource: { original })
        let preview = try XCTUnwrap(store.image(for: item)?.cgImage)
        XCTAssertEqual(preview.width, 2048)
        XCTAssertEqual(preview.height, 1536)
        let thumbnail = await store.loadThumbnail(for: item)
        XCTAssertEqual(thumbnail?.cgImage?.width, 480)
        XCTAssertEqual(thumbnail?.cgImage?.height, 360)
        let output = await store.originalImage(for: item)
        XCTAssertEqual(output?.cgImage?.width, 4000)
        XCTAssertEqual(output?.cgImage?.height, 3000)
    }
    func testCancelledPreparationAndAccountChangeCannotRestorePrivateCards() async throws {
        let store = ReferenceStore()
        let image = fixture()
        let cancelled = Task { try await store.makeInMemoryReference(image) }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancelled preparation must not install an image") }
        catch is CancellationError { }
        XCTAssertTrue(store.libraryItems.isEmpty)
        var started = false
        let pending = Task { started = true; return try await store.makeInMemoryReference(image) }
        while !started { await Task.yield() }
        store.clearPrivateContent()
        _ = try? await pending.value
        XCTAssertTrue(store.libraryItems.isEmpty)
        XCTAssertEqual(store.imageCacheCost, 0)
    }
    func testFilePreviewAppliesOrientationWithoutChangingSource() async throws {
        let image = fixture(width: 3000, height: 2000)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(image.cgImage), [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let before = try Data(contentsOf: url)
        let preview = await Task.detached { ReferencePreview.file(url) }.value
        XCTAssertEqual(preview?.cgImage?.height, 2048)
        XCTAssertLessThan(preview?.cgImage?.width ?? 0, 2048)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }
    func testRapidRotationUsesLatestAngleAndOriginalGeometry() async throws {
        let image = fixture(width: 4000, height: 3000)
        let controller = ReferenceCropViewController(image: image, outputAspectRatio: 0.75, initialCropRect: CGRect(x: 0, y: 0, width: 1, height: 1))
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.layoutIfNeeded()
        for angle in stride(from: CGFloat(-90), through: 45, by: 5) { controller.setRotationAngle(angle) }
        let selection = await controller.selectionAfterPreview()
        XCTAssertEqual(selection.angle, 45)
        XCTAssertGreaterThan(selection.cropRect.width, 0)
        XCTAssertGreaterThan(selection.cropRect.height, 0)
        let displayed = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UIImageView }.first?.image?.cgImage)
        XCTAssertLessThanOrEqual(max(displayed.width, displayed.height), 2048)
        let expected = await Task.detached { ReferenceImageCropper.rotationPreview(image, angle: 45) }.value
        XCTAssertEqual(displayed.width, expected?.cgImage?.width)
        XCTAssertEqual(displayed.height, expected?.cgImage?.height)
        XCTAssertEqual(image.cgImage?.width, 4000)
        XCTAssertEqual(image.cgImage?.height, 3000)
    }
    func testSameFixtureRotationBeforeAfterMeasurement() async throws {
        let image = fixture(width: 4000, height: 3000)
        let metrics = await Task.detached { () -> (Double, Double, Int, Int) in
            let start = Date()
            var oldCost = 0
            for angle: CGFloat in [15, 30, 45] {
                autoreleasepool {
                    if let cg = ReferenceImageCropper.rotated(image, angle: angle)?.cgImage { oldCost = max(oldCost, cg.bytesPerRow * cg.height) }
                }
            }
            let baseline = Date().timeIntervalSince(start)
            let next = Date()
            var newCost = 0
            for angle: CGFloat in [15, 30, 45] {
                autoreleasepool {
                    if let cg = ReferenceImageCropper.rotationPreview(image, angle: angle)?.cgImage { newCost = max(newCost, cg.bytesPerRow * cg.height) }
                }
            }
            return (baseline, Date().timeIntervalSince(next), oldCost, newCost)
        }.value
        print("REFERENCE_ROTATION_SIMULATOR fixture=4000x3000 angles=15,30,45 old_seconds=\(metrics.0) preview_seconds=\(metrics.1) old_max_raster_bytes=\(metrics.2) preview_max_raster_bytes=\(metrics.3)")
        XCTAssertLessThan(metrics.3, metrics.2)
        XCTAssertLessThanOrEqual(metrics.3, 2048 * 2048 * 4)
    }
}

final class ReferencePersonSelectionTests: XCTestCase {
    func testDefaultPrimaryUsesAreaBeforeConfidenceAndKeepsStableTies() {
        let size = CGSize(width: 400, height: 600)
        let frames = [
            HumanFrame(boundingBox: CGRect(x: 0, y: 0, width: 0.3, height: 0.4), imageSize: size, framingMode: .upperBody, confidence: 0.99),
            HumanFrame(boundingBox: CGRect(x: 0.5, y: 0, width: 0.35, height: 0.4), imageSize: size, framingMode: .upperBody, confidence: 0.65)
        ]
        XCTAssertEqual(ReferenceTargetSelectionPolicy.primaryIndex(in: frames), 1)
        XCTAssertNil(ReferenceTargetSelectionPolicy.primaryIndex(in: []))
        XCTAssertEqual(ReferenceTargetSelectionPolicy.primaryIndex(in: [frames[0], frames[0]]), 0)
    }
    func testSelectionSurvivesRestartAndReferenceSwitchButNotDeletionOrRevisionChange() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let user = UUID(), other = UUID()
        let rect = CGRect(x: 0.6, y: 0.1, width: 0.2, height: 0.4)
        let anchor = CGPoint(x: 0.7, y: 0.3)
        let store = ReferencePersonSelectionStore(defaults: defaults)
        store.set(rect: rect, anchor: anchor, referenceID: "reference-A", userID: user, revision: 1)
        store.set(rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5), anchor: .zero, referenceID: "reference-B", userID: user, revision: nil)
        let restarted = ReferencePersonSelectionStore(defaults: defaults)
        XCTAssertEqual(restarted.selection(referenceID: "reference-A", userID: user, revision: 1)?.rect, rect)
        XCTAssertEqual(restarted.selection(referenceID: "reference-A", userID: user, revision: 1)?.anchor, anchor)
        XCTAssertNil(restarted.selection(referenceID: "reference-A", userID: other, revision: 1))
        XCTAssertNil(restarted.selection(referenceID: "reference-A", userID: nil, revision: 1))
        XCTAssertNil(restarted.selection(referenceID: "reference-A", userID: user, revision: 2))
        XCTAssertNil(restarted.selection(referenceID: "reference-A", userID: user, revision: 1))
        restarted.clear(referenceID: "reference-B")
        XCTAssertNil(ReferencePersonSelectionStore(defaults: defaults).selection(referenceID: "reference-B", userID: user, revision: nil))
        XCTAssertNil(restarted.selection(referenceID: "reimport-new-id", userID: user, revision: nil))
    }
    func testGuestIsolationAndPrivateContentClear() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ReferencePersonSelectionStore(defaults: defaults)
        let rect = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        store.set(rect: rect, anchor: .zero, referenceID: "A", userID: nil, revision: nil)
        XCTAssertNotNil(ReferencePersonSelectionStore(defaults: defaults).selection(referenceID: "A", userID: nil, revision: nil))
        XCTAssertNil(store.selection(referenceID: "A", userID: UUID(), revision: nil))
        store.clear()
        XCTAssertNil(ReferencePersonSelectionStore(defaults: defaults).selection(referenceID: "A", userID: nil, revision: nil))
    }
}

final class CameraSpotlightProgressTests: XCTestCase {
    func testTourWalksEveryStepInOrder() {
        var progress = CameraSpotlightProgress()
        let now = Date()
        XCTAssertEqual(progress.step, .openPicker, "the tour opens on the library button")
        progress.tappedAnywhere()
        XCTAssertEqual(progress.step, .openPicker, "action steps ignore taps outside the target")
        progress.tappedTarget(at: now)
        XCTAssertEqual(progress.step, .uploadNote)
        progress.targetVisible()
        progress.tappedAnywhere()
        XCTAssertEqual(progress.step, .popularTab)
        progress.tappedTarget(at: now)
        XCTAssertEqual(progress.step, .poseTemplate)
        progress.tappedTarget(at: now)
        XCTAssertEqual(progress.step, .enlargeReference)
        progress.tappedTarget(at: now)
        XCTAssertTrue(progress.isFinished)
    }

    func testMissedTargetTapStepsBackAfterTimeout() {
        var progress = CameraSpotlightProgress()
        let start = Date()
        progress.tappedTarget(at: start)
        XCTAssertEqual(progress.step, .uploadNote)

        progress.targetMissing(at: start.addingTimeInterval(1))
        XCTAssertEqual(progress.step, .uploadNote, "still within the reveal window")
        progress.targetMissing(at: start.addingTimeInterval(CameraSpotlightProgress.revealTimeout + 0.1))
        XCTAssertEqual(progress.step, .openPicker)
    }

    func testRevealedTargetIsNeverRolledBack() {
        var progress = CameraSpotlightProgress()
        let start = Date()
        progress.tappedTarget(at: start)
        progress.targetVisible()
        progress.targetMissing(at: start.addingTimeInterval(60))
        XCTAssertEqual(progress.step, .uploadNote)
    }

    func testStepBackToClosedPickerRestartsAtLibraryButton() {
        var progress = CameraSpotlightProgress()
        let start = Date()
        progress.tappedTarget(at: start)
        progress.targetVisible()
        progress.tappedAnywhere()
        progress.tappedTarget(at: start)
        progress.targetVisible()
        progress.tappedTarget(at: start)
        XCTAssertEqual(progress.step, .enlargeReference)

        // The template loads slowly, so the tour steps back to a card whose picker already closed.
        let stepBack = start.addingTimeInterval(CameraSpotlightProgress.revealTimeout + 0.1)
        progress.targetMissing(at: stepBack)
        XCTAssertEqual(progress.step, .poseTemplate)
        progress.targetMissing(at: stepBack.addingTimeInterval(1))
        XCTAssertEqual(progress.step, .poseTemplate, "still within the lost window")
        progress.targetMissing(at: stepBack.addingTimeInterval(CameraSpotlightProgress.lostTimeout + 0.1))
        XCTAssertEqual(progress.step, .openPicker, "a dim without a hint restarts at the library button")
    }

    func testMissingLibraryButtonClosesTheTour() {
        var progress = CameraSpotlightProgress()
        let start = Date()
        progress.targetMissing(at: start)
        XCTAssertEqual(progress.step, .openPicker)
        progress.targetMissing(at: start.addingTimeInterval(CameraSpotlightProgress.lostTimeout + 0.1))
        XCTAssertTrue(progress.isFinished)
    }

    func testBrieflyMissingTargetKeepsTheStep() {
        var progress = CameraSpotlightProgress()
        let start = Date()
        progress.targetMissing(at: start)
        progress.targetVisible()
        progress.targetMissing(at: start.addingTimeInterval(CameraSpotlightProgress.lostTimeout + 0.1))
        XCTAssertEqual(progress.step, .openPicker, "the lost timer restarts after the target reappears")
        XCTAssertFalse(progress.isFinished)
    }

    func testSkipEndsTheTour() {
        var progress = CameraSpotlightProgress()
        progress.skip()
        XCTAssertTrue(progress.isFinished)
    }

    func testEveryStepHasLocalizedMessages() {
        let keys = CameraSpotlightStep.allCases.map { "\($0.messageKey)" }
        XCTAssertEqual(Set(keys).count, CameraSpotlightStep.allCases.count)
    }
}

final class AppUpdateGateTests: XCTestCase {
    func testVersionComparisonTreatsMissingComponentsAsZero() throws {
        let v = { (raw: String) in try XCTUnwrap(AppVersion(raw)) }
        XCTAssertLessThan(try v("1.0.3"), try v("1.0.4"))
        XCTAssertLessThan(try v("1.0.9"), try v("1.1"))
        XCTAssertLessThan(try v("1.9"), try v("1.10"))
        XCTAssertEqual(try v("1.0"), try v("1.0.0"))
        XCTAssertNil(AppVersion("1.0.4-beta"))
        XCTAssertNil(AppVersion(""))
        XCTAssertNil(AppVersion("1.2.3.4"))
    }

    @MainActor
    func testGateBlocksOnlyInstallsBelowMinimum() async {
        let gate = AppUpdateGate(installed: AppVersion("1.0.3"), fetchMinimum: { "1.0.4" })
        await gate.refresh()
        XCTAssertTrue(gate.requiresUpdate)

        let current = AppUpdateGate(installed: AppVersion("1.0.4"), fetchMinimum: { "1.0.4" })
        await current.refresh()
        XCTAssertFalse(current.requiresUpdate)
    }

    @MainActor
    func testGateFailsOpenAndKeepsConfirmedBlockOnFetchFailure() async {
        struct Offline: Error {}
        let offline = AppUpdateGate(installed: AppVersion("1.0.0"), fetchMinimum: { throw Offline() })
        await offline.refresh()
        XCTAssertFalse(offline.requiresUpdate)

        var minimum: String? = "2.0"
        var fails = false
        let gate = AppUpdateGate(installed: AppVersion("1.0.4"), fetchMinimum: {
            if fails { throw Offline() }
            return minimum
        })
        await gate.refresh()
        XCTAssertTrue(gate.requiresUpdate)
        fails = true
        await gate.refresh()
        XCTAssertTrue(gate.requiresUpdate)
        fails = false
        minimum = "1.0.0"
        await gate.refresh()
        XCTAssertFalse(gate.requiresUpdate)
    }
}

@MainActor
final class CameraOverlayPresentationTests: XCTestCase {
    func testGridButtonTogglesThirdsAndRemembersChoice() throws {
        let key = CameraViewController.gridVisibleKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        let controller = CameraViewController(referenceStore: ReferenceStore())
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()
        let grid = try XCTUnwrap(controller.view.descendant(withAccessibilityIdentifier: "camera.grid") as? UIButton)
        let render = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? CameraRenderView }.first)
        XCTAssertTrue(render.gridLayer.isHidden)
        XCTAssertEqual(grid.accessibilityValue, "Off")
        grid.sendActions(for: .touchUpInside)
        XCTAssertFalse(render.gridLayer.isHidden)
        XCTAssertEqual(grid.accessibilityValue, "On")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: key))
        grid.sendActions(for: .touchUpInside)
        XCTAssertTrue(render.gridLayer.isHidden)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: key))
    }

    func testGridLinesSplitFrameIntoThirds() {
        let frame = CGRect(x: 0, y: 100, width: 300, height: 400)
        let box = CameraRenderView.gridPath(in: frame).bounds
        XCTAssertEqual(box, frame)
        XCTAssertTrue(CameraRenderView.gridPath(in: frame).cgPath.copy(strokingWithWidth: 1, lineCap: .butt, lineJoin: .miter, miterLimit: 1)
            .contains(CGPoint(x: 100, y: 300)))
    }

    func testFocusIndicatorStaysInsidePhotoFrame() {
        let render = CameraRenderView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        render.layoutIfNeeded()
        render.showFocusIndicator(at: CGPoint(x: 0, y: 0))
        let frame = render.compositionFrame
        let indicator = render.focusIndicatorLayer.frame
        XCTAssertEqual(indicator.width, 72, accuracy: 0.01)
        XCTAssertTrue(frame.insetBy(dx: -0.01, dy: -0.01).contains(indicator))
        XCTAssertNotNil(render.focusIndicatorLayer.animation(forKey: "focus"))
    }

    func testAlertStyleAlertKeepsUIKitPresentationDelegate() {
        let alert = UIAlertController(title: nil, message: nil, preferredStyle: .alert)
        XCTAssertFalse(CameraViewController.canObservePresentationDismissal(of: alert))
    }

    func testSheetsAndActionSheetsReportDismissal() {
        let actionSheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        XCTAssertTrue(CameraViewController.canObservePresentationDismissal(of: actionSheet))
        XCTAssertTrue(CameraViewController.canObservePresentationDismissal(of: UIViewController()))
    }
}
