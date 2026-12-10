import UIKit
import AVFoundation

enum AlignmentOverlayConstants {
    static let boxDashPattern: [NSNumber] = [9, 7]
    static let maskEdgeDashPattern: [NSNumber] = [8, 6]
    static let maskAlpha: CGFloat = 0.2
    static let maskPeakAlpha: CGFloat = 0.4
    static let maskPulseDuration: CFTimeInterval = 1.5
    static let maskEdgeAlpha: Float = 1
    static let transitionDuration: CFTimeInterval = 0.25
    static let peekMinimumPressDuration: TimeInterval = 0.18
    static let peekFadeDuration: CFTimeInterval = 0.18
}

final class CameraRenderView: UIView {
    var onAlignmentMaskPresented: (() -> Void)?
    private var hasPresentedAlignedMask = false
    static var brandPink: UIColor { AppThemeStore.shared.current.currentUIColor }
    static var brandGreen: UIColor { AppThemeStore.shared.current.targetUIColor }

    let previewLayer = AVCaptureVideoPreviewLayer()
    private let cameraContainer = UIView()
    private let framingShadeLayer = CAShapeLayer()
    private let framingBorderLayer = CAShapeLayer()
    private let liveBoxLayer = CAShapeLayer()
    private let referenceBoxLayer = CAShapeLayer()
    private let liveTopEdgeLayer = CAShapeLayer()
    private let referenceTopEdgeLayer = CAShapeLayer()
    private let manualReferenceBoxesLayer = CAShapeLayer()
    private let referenceFaceBoxLayer = CAShapeLayer()
    let gridLayer = CAShapeLayer()
    let focusIndicatorLayer = CAShapeLayer()
    private let foregroundMaskView = UIImageView()
    private let maskEdgeView = UIImageView()
    private var referenceHuman: ReferenceHuman? { didSet { maskImagesNeedUpdate = true } }
    private var referenceFrames: [HumanFrame] = []
    private var liveFrame: HumanFrame?
    private var liveFrames: [HumanFrame] = []
    private var referenceFaceBoxes: [HumanFaceFrame] = []
    private var selfieReferenceMasks: [(fill: UIImage?, edge: UIImage?)] = [] {
        didSet { maskImagesNeedUpdate = true }
    }
    private var selfieAlignedIndices: Set<Int> = [] {
        didSet { if oldValue != selfieAlignedIndices { maskImagesNeedUpdate = true } }
    }
    private var maskImagesNeedUpdate = true
    private var outputAspectRatio: CGFloat = 3 / 4
    private var phase: AlignmentStateMachine.Phase = .acquiring
    private var isPeeking = false
    private var isAIEnabled = false
    private var manualGuidanceMode: ManualReferenceGuidanceMode = .mask
    private var isFaceDetectionEnabled = false
    private var isFrontCamera = false
    private var isReferenceGuidanceVisible = true
    private var referenceHorizonAngle: CGFloat?
    private var liveHorizonAngle: CGFloat?
    private var previewRotationAngle = HumanDetector.portraitVideoRotation

    var compositionFrame: CGRect {
        PhotoFramingGeometry.outputFrame(
            in: cameraContainer.bounds,
            aspectRatio: outputAspectRatio
        )
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        cameraContainer.clipsToBounds = false
        addSubview(cameraContainer)
        previewLayer.videoGravity = .resizeAspectFill
        cameraContainer.layer.addSublayer(previewLayer)

        framingShadeLayer.fillRule = .evenOdd
        framingShadeLayer.fillColor = UIColor.black.withAlphaComponent(0.46).cgColor
        cameraContainer.layer.addSublayer(framingShadeLayer)

        framingBorderLayer.fillColor = UIColor.clear.cgColor
        framingBorderLayer.strokeColor = UIColor.white.withAlphaComponent(0.72).cgColor
        framingBorderLayer.lineWidth = 1
        cameraContainer.layer.addSublayer(framingBorderLayer)

        gridLayer.name = "camera.grid"
        gridLayer.fillColor = UIColor.clear.cgColor
        gridLayer.strokeColor = UIColor.white.withAlphaComponent(0.5).cgColor
        gridLayer.lineWidth = 0.5
        gridLayer.isHidden = true
        cameraContainer.layer.addSublayer(gridLayer)

        configureBox(liveBoxLayer, color: Self.brandPink)
        configureBox(referenceBoxLayer, color: Self.brandGreen)
        configureTopEdge(liveTopEdgeLayer, color: Self.brandPink)
        configureTopEdge(referenceTopEdgeLayer, color: Self.brandGreen)
        configureBox(manualReferenceBoxesLayer, color: Self.brandGreen)
        configureBox(referenceFaceBoxLayer, color: Self.brandGreen)
        cameraContainer.layer.addSublayer(liveBoxLayer)
        cameraContainer.layer.addSublayer(liveTopEdgeLayer)
        layer.addSublayer(referenceBoxLayer)
        layer.addSublayer(referenceTopEdgeLayer)
        layer.addSublayer(manualReferenceBoxesLayer)
        layer.addSublayer(referenceFaceBoxLayer)
        referenceFaceBoxLayer.name = "camera.reference.faces"
        liveBoxLayer.name = "camera.live.bodies"
        referenceBoxLayer.name = "camera.reference.body"
        manualReferenceBoxesLayer.name = "camera.manual.bodies"

        foregroundMaskView.contentMode = .scaleAspectFill
        foregroundMaskView.clipsToBounds = true
        foregroundMaskView.tintColor = Self.brandGreen
        foregroundMaskView.alpha = 0
        addSubview(foregroundMaskView)

        maskEdgeView.contentMode = .scaleAspectFill
        maskEdgeView.clipsToBounds = true
        maskEdgeView.tintColor = Self.brandGreen
        maskEdgeView.alpha = 0
        addSubview(maskEdgeView)

        focusIndicatorLayer.name = "camera.focus.indicator"
        focusIndicatorLayer.fillColor = UIColor.clear.cgColor
        focusIndicatorLayer.strokeColor = UIColor.white.cgColor
        focusIndicatorLayer.lineWidth = 1.5
        focusIndicatorLayer.opacity = 0
        layer.addSublayer(focusIndicatorLayer)
    }

    func applyTheme() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [liveBoxLayer, liveTopEdgeLayer] {
            layer.strokeColor = Self.brandPink.cgColor
            layer.shadowColor = Self.brandPink.cgColor
        }
        for layer in [referenceBoxLayer, referenceTopEdgeLayer, manualReferenceBoxesLayer, referenceFaceBoxLayer] {
            layer.strokeColor = Self.brandGreen.cgColor
            layer.shadowColor = Self.brandGreen.cgColor
        }
        foregroundMaskView.tintColor = Self.brandGreen
        maskEdgeView.tintColor = Self.brandGreen
        CATransaction.commit()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            foregroundMaskView.layer.removeAnimation(forKey: "maskPulse")
        } else {
            applyVisibility(animated: false)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        cameraContainer.bounds = bounds
        cameraContainer.center = CGPoint(x: bounds.midX, y: bounds.midY)
        previewLayer.frame = compositionFrame
        let frame = compositionFrame
        liveBoxLayer.frame = frame
        liveBoxLayer.masksToBounds = true
        liveTopEdgeLayer.frame = frame
        liveTopEdgeLayer.masksToBounds = true
        referenceBoxLayer.frame = frame
        referenceBoxLayer.masksToBounds = true
        referenceTopEdgeLayer.frame = frame
        referenceTopEdgeLayer.masksToBounds = true
        manualReferenceBoxesLayer.frame = frame
        manualReferenceBoxesLayer.masksToBounds = true
        referenceFaceBoxLayer.frame = frame
        referenceFaceBoxLayer.masksToBounds = true
        foregroundMaskView.frame = frame
        maskEdgeView.frame = frame
        framingShadeLayer.frame = cameraContainer.bounds
        let shadePath = UIBezierPath(rect: cameraContainer.bounds)
        shadePath.append(UIBezierPath(rect: frame))
        framingShadeLayer.path = shadePath.cgPath
        framingBorderLayer.frame = cameraContainer.bounds
        framingBorderLayer.path = UIBezierPath(rect: frame.insetBy(dx: 0.5, dy: 0.5)).cgPath
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gridLayer.frame = cameraContainer.bounds
        gridLayer.path = Self.gridPath(in: frame).cgPath
        CATransaction.commit()
        updatePreviewOrientation()
        redraw()
    }

    func setGridVisible(_ visible: Bool) {
        gridLayer.isHidden = !visible
    }

    /// Rule-of-thirds lines inside the selected photo frame.
    static func gridPath(in frame: CGRect) -> UIBezierPath {
        let path = UIBezierPath()
        for step in 1...2 {
            let x = frame.minX + frame.width * CGFloat(step) / 3
            let y = frame.minY + frame.height * CGFloat(step) / 3
            path.move(to: CGPoint(x: x, y: frame.minY))
            path.addLine(to: CGPoint(x: x, y: frame.maxY))
            path.move(to: CGPoint(x: frame.minX, y: y))
            path.addLine(to: CGPoint(x: frame.maxX, y: y))
        }
        return path
    }

    /// Brief square at the tapped focus point, kept inside the photo frame.
    func showFocusIndicator(at point: CGPoint) {
        let side: CGFloat = 72
        let frame = compositionFrame
        guard frame.width >= side, frame.height >= side else { return }
        let center = CGPoint(
            x: min(max(point.x, frame.minX + side / 2), frame.maxX - side / 2),
            y: min(max(point.y, frame.minY + side / 2), frame.maxY - side / 2)
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        focusIndicatorLayer.removeAllAnimations()
        focusIndicatorLayer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        focusIndicatorLayer.position = center
        focusIndicatorLayer.path = UIBezierPath(roundedRect: focusIndicatorLayer.bounds, cornerRadius: 4).cgPath
        focusIndicatorLayer.opacity = 0
        CATransaction.commit()

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.15, 0.75, 1]
        fade.duration = 1.0
        var animations: [CAAnimation] = [fade]
        if !UIAccessibility.isReduceMotionEnabled {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1.25
            scale.toValue = 1
            scale.duration = 0.2
            scale.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animations.append(scale)
        }
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = fade.duration
        focusIndicatorLayer.add(group, forKey: "focus")
    }

    func setSession(_ session: AVCaptureSession) { previewLayer.session = session; updatePreviewOrientation() }

    func setReferenceHorizonAngle(_ angle: CGFloat?) {
        referenceHorizonAngle = angle
        redraw()
    }

    private func rotateReferencePath(_ path: UIBezierPath) {
        guard !isFrontCamera else { return }
        // Rear reference guides follow the detected horizon. Front face boxes
        // stay in the reference photo's own coordinates. A face-only guide
        // remains usable when the reference has no reliable horizon.
        guard let referenceHorizonAngle, referenceHorizonAngle.isFinite else { return }
        let initialPivot = referenceHuman?.frame.orientedCorners == nil ? referenceBodyCenter : nil
        ReferenceGuideGeometry.rotate(path, angle: referenceHorizonAngle, around: initialPivot)
        compensateReferenceForPhoneRoll(path)
    }

    private var referenceBodyCenter: CGPoint? {
        guard let frame = referenceHuman?.frame else { return nil }
        let path = HumanFrameGuideGeometry.path(
            for: frame,
            viewport: CGRect(origin: .zero, size: compositionFrame.size),
            aspectFit: false
        )
        return CGPoint(x: path.bounds.midX, y: path.bounds.midY)
    }

    private func compensateReferenceForPhoneRoll(_ path: UIBezierPath) {
        guard let liveHorizonAngle else { return }
        // Keep the reference's world angle fixed as the screen rotates with
        // the handset. Rebuild from reference geometry on every redraw.
        ReferenceGuideGeometry.rotate(path, angle: -liveHorizonAngle, around: referenceBodyCenter)
    }

    func setReferenceHuman(_ human: ReferenceHuman?) {
        referenceHuman = human
        if let human, referenceFrames.isEmpty { referenceFrames = [human.frame] }
        foregroundMaskView.image = human?.foregroundMask
        maskEdgeView.image = human?.foregroundMaskEdge
        redraw()
    }

    func setReferenceHumans(_ humans: [ReferenceHuman]) {
        referenceHuman = humans.first
        referenceFrames = humans.map(\.frame)
        selfieReferenceMasks = humans.map { ($0.foregroundMask, $0.foregroundMaskEdge) }
        redraw()
    }

    func setReferenceFrames(_ frames: [HumanFrame]) {
        referenceFrames = frames
        redraw()
    }

    func setLiveFrames(_ frames: [HumanFrame]) {
        liveFrames = frames
        liveFrame = frames.first
        redraw()
    }

    func setReferenceFaceBoxes(_ boxes: [HumanFaceFrame]) {
        referenceFaceBoxes = boxes
        redraw()
    }

    func setDetectionSettings(_ settings: CameraDetectionSettings, facing: CameraFacing) {
        if isAIEnabled != settings.aiZoomEnabled {
            phase = .acquiring
            liveFrame = nil
            liveFrames = []
            selfieAlignedIndices.removeAll()
        }
        if !settings.aiZoomEnabled {
            liveTopEdgeLayer.removeAllAnimations()
            referenceTopEdgeLayer.removeAllAnimations()
        }
        isFrontCamera = facing == .front
        isAIEnabled = settings.aiZoomEnabled
        manualGuidanceMode = settings.manualGuidanceMode
        isFaceDetectionEnabled = settings.faceDetectionEnabled
        redraw()
    }

    func setSelfieMasks(_ masks: [(fill: UIImage?, edge: UIImage?)]) {
        selfieReferenceMasks = masks
        maskImagesNeedUpdate = true
        redraw()
    }

    func setSelfieAlignedIndices(_ indices: Set<Int>) {
        selfieAlignedIndices = indices
        redraw()
    }

    func setReferenceGuidanceVisible(_ visible: Bool) {
        guard isReferenceGuidanceVisible != visible else { return }
        isReferenceGuidanceVisible = visible
        if !visible {
            liveFrame = nil
            selfieAlignedIndices.removeAll()
            isPeeking = false
            phase = .acquiring
        }
        applyVisibility(animated: false)
    }

    func setLiveFrame(_ frame: HumanFrame?) { liveFrame = frame; redraw() }

    func setLiveHorizonAngle(_ angle: CGFloat?) {
        liveHorizonAngle = angle.flatMap { $0.isFinite ? $0 : nil }
        redraw()
    }

    func setOutputAspectRatio(_ aspectRatio: CGFloat) {
        guard aspectRatio > 0 else { return }
        outputAspectRatio = aspectRatio
        setNeedsLayout()
        layoutIfNeeded()
    }

    func updateAlignmentOverlay(phase: AlignmentStateMachine.Phase, score: Double?, alignmentAvailable: Bool, at time: CFTimeInterval) {
        let changed = self.phase != phase
        self.phase = phase
        if changed { applyVisibility(animated: true) }
        else if !alignmentAvailable { applyVisibility(animated: false) }
    }

    func resetAlignmentOverlay() {
        phase = .acquiring
        selfieAlignedIndices.removeAll()
        isPeeking = false
        applyVisibility(animated: false)
    }

    func setOverlayPeekActive(_ active: Bool) {
        guard isPeeking != active else { return }
        isPeeking = active
        applyVisibility(animated: true)
    }

    func setPreviewRotationAngle(_ angle: CGFloat) {
        previewRotationAngle = angle
        updatePreviewOrientation()
    }

    func updatePreviewOrientation() {
        guard let connection = previewLayer.connection else { return }
        if connection.isVideoMirroringSupported {
            let camera = previewLayer.session?.inputs.compactMap { $0 as? AVCaptureDeviceInput }.first
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = camera?.device.position == .front
        }
        if connection.isVideoRotationAngleSupported(previewRotationAngle) {
            connection.videoRotationAngle = previewRotationAngle
        }
    }

    private func configureBox(_ shape: CAShapeLayer, color: UIColor) {
        shape.fillColor = UIColor.clear.cgColor
        shape.strokeColor = color.cgColor
        shape.lineWidth = 3
        shape.lineDashPattern = AlignmentOverlayConstants.boxDashPattern
        shape.lineCap = .round
        shape.lineJoin = .round
        shape.shadowColor = color.cgColor
        shape.shadowOpacity = 0.3
        shape.shadowRadius = 4
    }

    private func configureTopEdge(_ shape: CAShapeLayer, color: UIColor) {
        shape.fillColor = UIColor.clear.cgColor
        shape.strokeColor = color.cgColor
        shape.lineWidth = 5
        shape.lineCap = .round
        shape.lineJoin = .round
        shape.shadowColor = color.cgColor
        shape.shadowOpacity = 0
        shape.shadowRadius = 12
        shape.opacity = 0
    }

    func flashAlignmentGuides() {
        guard isAIEnabled else { return }
        for layer in [liveTopEdgeLayer, referenceTopEdgeLayer] {
            let flash = CABasicAnimation(keyPath: "opacity")
            flash.fromValue = 0
            flash.toValue = 1
            flash.duration = 0.28
            flash.autoreverses = true
            flash.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(flash, forKey: "camera.alignment.topEdgeFlash")
            let glow = CABasicAnimation(keyPath: "shadowOpacity")
            glow.fromValue = 0
            glow.toValue = 1
            glow.duration = 0.28
            glow.autoreverses = true
            glow.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(glow, forKey: "camera.alignment.topEdgeGlow")
        }
    }

    private func redraw() {
        let livePath = UIBezierPath()
        let liveTopPath = UIBezierPath()
        let liveSources = isAIEnabled ? liveFrame.map { [$0] } ?? [] : []
        for frame in liveSources {
            let path = HumanFrameGuideGeometry.path(for: frame, viewport: cameraContainer.bounds, aspectFit: false)
            // Live detections are already in camera/screen coordinates. The
            // screen rotates physically with the phone; adding its roll here
            // would count that rotation twice relative to the world anchor.
            path.apply(CGAffineTransform(translationX: -compositionFrame.minX, y: -compositionFrame.minY))
            livePath.append(path)
            let top = HumanFrameGuideGeometry.topEdgePath(for: frame, viewport: cameraContainer.bounds, aspectFit: false)
            top.apply(CGAffineTransform(translationX: -compositionFrame.minX, y: -compositionFrame.minY))
            liveTopPath.append(top)
        }
        liveBoxLayer.path = livePath.cgPath
        liveTopEdgeLayer.path = liveTopPath.cgPath

        let referencePath = UIBezierPath()
        let referenceTopPath = UIBezierPath()
        let referenceSources = referenceHuman.map { [$0.frame] } ?? []
        for frame in referenceSources {
            referencePath.append(referenceGuidePath(for: frame))
            referenceTopPath.append(referenceGuideTopEdgePath(for: frame))
        }
        referenceBoxLayer.path = referencePath.cgPath
        referenceTopEdgeLayer.path = referenceTopPath.cgPath
        let manualPath = UIBezierPath()
        for frame in referenceHuman.map({ [$0.frame] }) ?? [] {
            manualPath.append(referenceGuidePath(for: frame))
        }
        manualReferenceBoxesLayer.path = manualPath.cgPath
        let faceSources = referenceFaceBoxes
        let facePath = UIBezierPath(cgPath: ReferenceFaceGuideGeometry.path(
            faces: faceSources,
            viewport: CGRect(origin: .zero, size: compositionFrame.size),
            aspectFit: false
        ))
        rotateReferencePath(facePath)
        referenceFaceBoxLayer.path = facePath.cgPath

        updateMaskImagesIfNeeded()
        applyVisibility(animated: false)
    }

    private func updateMaskImagesIfNeeded() {
        guard maskImagesNeedUpdate else { return }
        maskImagesNeedUpdate = false
        foregroundMaskView.image = referenceHuman?.foregroundMask
        maskEdgeView.image = referenceHuman?.foregroundMaskEdge
    }

    private func referenceGuidePath(for frame: HumanFrame) -> UIBezierPath {
        let viewport = CGRect(origin: .zero, size: compositionFrame.size)
        if isFrontCamera {
            return HumanFrameGuideGeometry.path(for: frame, viewport: viewport, aspectFit: false)
        }
        if frame.orientedCorners != nil {
            let path = HumanFrameGuideGeometry.path(for: frame, viewport: viewport, aspectFit: false)
            compensateReferenceForPhoneRoll(path)
            return path
        }
        let path = ReferenceGuideGeometry.path(for: frame, viewport: viewport, aspectFit: false, angle: referenceHorizonAngle)
        compensateReferenceForPhoneRoll(path)
        return path
    }

    private func referenceGuideTopEdgePath(for frame: HumanFrame) -> UIBezierPath {
        let viewport = CGRect(origin: .zero, size: compositionFrame.size)
        let path = HumanFrameGuideGeometry.topEdgePath(for: frame, viewport: viewport, aspectFit: false)
        guard !isFrontCamera else { return path }
        if frame.orientedCorners == nil {
            let wholeGuide = HumanFrameGuideGeometry.path(for: frame, viewport: viewport, aspectFit: false)
            ReferenceGuideGeometry.rotate(
                path, angle: referenceHorizonAngle,
                around: CGPoint(x: wholeGuide.bounds.midX, y: wholeGuide.bounds.midY)
            )
        }
        compensateReferenceForPhoneRoll(path)
        return path
    }

    private func applyVisibility(animated: Bool) {
        let isAligned = phase == .aligned
        let showsGuidance = isReferenceGuidanceVisible && referenceHuman != nil
        let hasMask = referenceHuman?.foregroundMask != nil
        let showsAlignedMask = isAIEnabled && showsGuidance && isAligned && hasMask
        let showsMask = showsGuidance && hasMask && (showsAlignedMask || (!isAIEnabled && manualGuidanceMode == .mask))
        // Person boxes belong to detection state. Alignment swaps them for its
        // mask while independently controlled reference face boxes stay visible.
        let boxesOpacity: Float = showsGuidance && (isAIEnabled || manualGuidanceMode == .box) && !showsMask && !isPeeking ? 1 : 0
        let manualBoxesOpacity: Float = 0
        let faceOpacity: Float = (isReferenceGuidanceVisible && isFaceDetectionEnabled && !isPeeking) ? 1 : 0
        let maskOpacity: Float = (showsMask && !isPeeking) ? Float(AlignmentOverlayConstants.maskAlpha) : 0
        let edgeOpacity: Float = (showsMask && !isPeeking) ? AlignmentOverlayConstants.maskEdgeAlpha : 0
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? AlignmentOverlayConstants.transitionDuration : 0)
        liveBoxLayer.opacity = isAIEnabled ? boxesOpacity : 0
        referenceBoxLayer.opacity = boxesOpacity
        manualReferenceBoxesLayer.opacity = manualBoxesOpacity
        referenceFaceBoxLayer.opacity = faceOpacity
        framingShadeLayer.opacity = isPeeking ? 0 : 1
        framingBorderLayer.opacity = isPeeking ? 0 : 1
        CATransaction.commit()
        let shouldPulse = showsMask && !isPeeking && window != nil
        if !shouldPulse, foregroundMaskView.layer.animation(forKey: "maskPulse") != nil {
            let visibleOpacity = foregroundMaskView.layer.presentation()?.opacity
            foregroundMaskView.layer.removeAnimation(forKey: "maskPulse")
            if let visibleOpacity {
                foregroundMaskView.alpha = CGFloat(visibleOpacity)
            }
        }
        UIView.animate(withDuration: animated ? AlignmentOverlayConstants.transitionDuration : 0) {
            self.foregroundMaskView.alpha = CGFloat(maskOpacity)
            self.maskEdgeView.alpha = CGFloat(edgeOpacity)
        }
        // Detection updates can arrive every frame; keep the existing pulse
        // running instead of restarting it on each visibility update.
        if shouldPulse, foregroundMaskView.layer.animation(forKey: "maskPulse") == nil {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = AlignmentOverlayConstants.maskAlpha
            pulse.toValue = AlignmentOverlayConstants.maskPeakAlpha
            pulse.duration = AlignmentOverlayConstants.maskPulseDuration
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.beginTime = foregroundMaskView.layer.convertTime(CACurrentMediaTime(), from: nil)
                + (animated ? AlignmentOverlayConstants.transitionDuration : 0)
            foregroundMaskView.layer.add(pulse, forKey: "maskPulse")
        }
        // Re-arm only after losing alignment/mask, not when temporarily peeking.
        // A late mask also produces the cue, even if alignment happened earlier.
        if !showsAlignedMask {
            hasPresentedAlignedMask = false
        } else if !isPeeking && !hasPresentedAlignedMask {
            hasPresentedAlignedMask = true
            onAlignmentMaskPresented?()
        }
    }

    private func combinedMaskImage(_ images: [UIImage?]) -> UIImage? {
        let usable = images.compactMap { $0 }
        guard let first = usable.first else { return nil }
        guard usable.count > 1 else { return first.withRenderingMode(.alwaysTemplate) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = first.scale
        let renderer = UIGraphicsImageRenderer(size: first.size, format: format)
        return renderer.image { _ in
            for image in usable { image.draw(in: CGRect(origin: .zero, size: first.size)) }
        }.withRenderingMode(.alwaysTemplate)
    }
}

enum ReferenceGuideGeometry {
    static func path(for frame: HumanFrame, viewport: CGRect, aspectFit: Bool, angle: CGFloat?) -> UIBezierPath {
        guard let angle, angle.isFinite else { return UIBezierPath() }
        let path = HumanFrameGuideGeometry.path(for: frame, viewport: viewport, aspectFit: aspectFit)
        if frame.orientedCorners == nil { rotate(path, angle: angle) }
        return path
    }

    /// Both preview and live guidance use this path transform. An unknown angle
    /// must not leave an upright target that looks like a confirmed zero degrees.
    static func rotate(_ path: UIBezierPath, angle: CGFloat?, around pivot: CGPoint? = nil) {
        guard let angle, angle.isFinite else {
            path.removeAllPoints()
            return
        }
        let center = pivot ?? CGPoint(x: path.bounds.midX, y: path.bounds.midY)
        path.apply(CGAffineTransform(translationX: -center.x, y: -center.y))
        path.apply(CGAffineTransform(rotationAngle: angle))
        path.apply(CGAffineTransform(translationX: center.x, y: center.y))
    }
}

enum HumanFrameGuideGeometry {
    static func path(for frame: HumanFrame, viewport: CGRect, aspectFit: Bool) -> UIBezierPath {
        let points = points(for: frame, viewport: viewport, aspectFit: aspectFit)
        guard points.count == 4 else { return UIBezierPath() }
        return notchedPath(through: points)
    }

    static func topEdgePath(for frame: HumanFrame, viewport: CGRect, aspectFit: Bool) -> UIBezierPath {
        let points = points(for: frame, viewport: viewport, aspectFit: aspectFit)
        guard points.count == 4 else { return UIBezierPath() }
        let (start, notch, end) = notchPoints(for: points)
        let path = UIBezierPath()
        path.move(to: points[0])
        path.addLine(to: start)
        path.addLine(to: notch)
        path.addLine(to: end)
        path.addLine(to: points[1])
        return path
    }

    private static func points(for frame: HumanFrame, viewport: CGRect, aspectFit: Bool) -> [CGPoint] {
        let mapper = aspectFit ? HumanCoordinateMapper.aspectFitRect : HumanCoordinateMapper.aspectFillRect
        let corners = frame.orientedCorners.flatMap { HumanRollProjection.bounds(of: $0) == nil ? nil : $0 } ?? [
            CGPoint(x: frame.boundingBox.minX, y: frame.boundingBox.minY),
            CGPoint(x: frame.boundingBox.maxX, y: frame.boundingBox.minY),
            CGPoint(x: frame.boundingBox.maxX, y: frame.boundingBox.maxY),
            CGPoint(x: frame.boundingBox.minX, y: frame.boundingBox.maxY)
        ]
        return corners.map { mapper(CGRect(origin: $0, size: .zero), frame.imageSize, viewport).origin }
    }

    private static func notchedPath(through points: [CGPoint]) -> UIBezierPath {
        let (start, notch, end) = notchPoints(for: points)
        let path = UIBezierPath()
        path.move(to: points[0])
        path.addLine(to: start)
        path.addLine(to: notch)
        path.addLine(to: end)
        path.addLine(to: points[1])
        path.addLine(to: points[2])
        path.addLine(to: points[3])
        path.close()
        return path
    }

    private static func notchPoints(for points: [CGPoint]) -> (CGPoint, CGPoint, CGPoint) {
        let first = points[0]
        let second = points[1]
        let center = CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2)
        let start = CGPoint(x: first.x + (second.x - first.x) * 0.43,
                            y: first.y + (second.y - first.y) * 0.43)
        let end = CGPoint(x: first.x + (second.x - first.x) * 0.57,
                          y: first.y + (second.y - first.y) * 0.57)
        let towardBottom = CGPoint(x: (points[2].x + points[3].x) / 2 - center.x,
                                   y: (points[2].y + points[3].y) / 2 - center.y)
        let length = hypot(towardBottom.x, towardBottom.y)
        let depth = min(12, length * 0.12)
        let notch = CGPoint(x: center.x + towardBottom.x / max(length, 0.001) * depth,
                            y: center.y + towardBottom.y / max(length, 0.001) * depth)
        return (start, notch, end)
    }
}

/// Reference coordinates stay independent of camera detections and camera zoom.
enum ReferenceFaceGuideGeometry {
    static func path(faces: [HumanFaceFrame], viewport: CGRect, aspectFit: Bool) -> CGPath {
        let path = UIBezierPath()
        for face in faces {
            let rect = aspectFit
                ? HumanCoordinateMapper.aspectFitRect(face.boundingBox, imageSize: face.imageSize, viewport: viewport)
                : HumanCoordinateMapper.aspectFillRect(face.boundingBox, imageSize: face.imageSize, viewport: viewport)
            path.append(UIBezierPath(roundedRect: rect, cornerRadius: 12))
        }
        return path.cgPath
    }
}

final class ReferenceFaceImageView: UIImageView {
    var faceBoxes: [HumanFaceFrame] = [] { didSet { setNeedsLayout() } }
    private let faceLayer = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        faceLayer.strokeColor = CameraRenderView.brandGreen.cgColor
        faceLayer.fillColor = UIColor.clear.cgColor
        faceLayer.lineWidth = 2
        faceLayer.lineDashPattern = AlignmentOverlayConstants.boxDashPattern
        layer.addSublayer(faceLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        faceLayer.strokeColor = CameraRenderView.brandGreen.cgColor
        faceLayer.frame = bounds
        faceLayer.path = ReferenceFaceGuideGeometry.path(faces: faceBoxes, viewport: bounds, aspectFit: contentMode == .scaleAspectFit)
        CATransaction.commit()
    }
}
