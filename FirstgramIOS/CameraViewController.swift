import UIKit
import AVFoundation
import AVKit
import CoreLocation
import CoreMotion
import CoreHaptics
import Photos

class CameraOverlayViewController: UIViewController {
    var onDismiss: (() -> Void)?

    override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        super.dismiss(animated: flag) { [weak self] in
            self?.reportDismissal()
            completion?()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            reportDismissal()
        }
    }

    private func reportDismissal() {
        // Dismissing a child (for example the photo picker) does not dismiss
        // this overlay. Keep its callback for the overlay's own dismissal.
        guard presentingViewController == nil else { return }
        let callback = onDismiss
        onDismiss = nil
        callback?()
    }
}

final class CameraViewController: UIViewController, AVCaptureVideoDataOutputSampleBufferDelegate, UIGestureRecognizerDelegate, UIAdaptivePresentationControllerDelegate {
    var onCapturedPhoto: ((CapturedPostPhoto) -> Void)?
    var onAIAlignmentChanged: ((Bool) -> Void)?
    var canShareCapturedPhoto = false
    private var shareSessionUserID: UUID?
    private let referenceStore: ReferenceStore
    private let captureSession = AVCaptureSession()
    private let cameraControlHaptics = CameraControlHaptics()
    private let sessionQueue = DispatchQueue(label: "app.firstgram.camera.session")
    private let visionQueue = DispatchQueue(label: "app.firstgram.camera.vision")
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let captureLocationProvider = CameraCaptureLocationProvider()
    private let liveHumanDetector = HumanDetector()
    private let referenceHumanDetector = HumanDetector()
    private let alignmentState = AlignmentStateMachine()
    private let referenceQueue = DispatchQueue(label: "app.firstgram.camera.reference-vision")
    private let visionStateLock = NSLock()
    private let renderView = CameraRenderView()
    private let libraryButton = UIButton(type: .custom)
    private let referenceButton = UIButton(type: .custom)
    private let ratioButton = UIButton(type: .system)
    private let countdownButton = UIButton(type: .system)
    private let faceDetectionButton = UIButton(type: .custom)
    private let faceDetectionIcon = ReferenceBoxIconView()
    private let aiAlignmentButton = UIButton(type: .custom)
    private let aiAlignmentIcon = AIAlignmentIconView()
    private let gridButton = UIButton(type: .custom)
    static let gridVisibleKey = "app.firstgram.camera.grid.v1"
    private var isGridVisible = UserDefaults.standard.bool(forKey: CameraViewController.gridVisibleKey)
    private let manualFramesButton = UISegmentedControl(items: [
        UIImage(systemName: "viewfinder")!,
        UIImage(systemName: "person.fill")!,
        UIImage(systemName: "eye.slash")!
    ])
    private let referenceThumbnailView = ReferenceFaceImageView(frame: .zero)
    private let comparisonButton = UIButton(type: .custom)
    private let shutterButton = UIButton(type: .custom)
    private let shutterHitButton = UIButton(type: .custom)
    private let flipCameraButton = UIButton(type: .system)
    private let zoomControl = UIView()
    private let zoomStack = UIStackView()
    private let zoomWheel = CameraZoomWheelView()
    private let captureFlashView = UIView()
    private let saveStatusLabel = UILabel()
    private let countdownLabel = UILabel()
    private let cameraSettingLabel = UILabel()
    private var cameraSettingHideWorkItem: DispatchWorkItem?
    private var cameraSelectionOverlay: UIControl?
    private var zoomButtons: [CGFloat: UIButton] = [:]
    private var zoomWidthConstraint: NSLayoutConstraint?
    private var cameraControlSpacingConstraints: [NSLayoutConstraint] = []
    private var zoomWheelHideWorkItem: DispatchWorkItem?
    private var zoomWheelVisibilityGeneration = 0
    private var minimumDisplayZoom: CGFloat = 1
    private var maximumDisplayZoom: CGFloat = 1
    private var currentDisplayZoom: CGFloat = 1
    private var zoomControlPanStartZoom: CGFloat = 1
    private var cameraDevice: AVCaptureDevice?
    private var cameraInput: AVCaptureDeviceInput?
    private var cameraRotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewRotationObservation: NSKeyValueObservation?
    private var captureRotationObservation: NSKeyValueObservation?
    private var pinchStartZoom: CGFloat = 1
    private var referenceHuman: ReferenceHuman?
    // Main thread only: whether the current reference load includes a mask.
    private var referenceForegroundMaskRequested = false
    // Protected by visionStateLock, shared with the serial Vision queue.
    private var referenceHorizonAngle: CGFloat?
    private var liveHorizonAngle: CGFloat?
    private var horizonRollFilter = PhoneRollFilter()
    private var horizonAlignmentGate = HorizonAlignmentGate()
    private var liveHorizonUpdatedAt: CFTimeInterval = 0
    private let horizonMotion = CMMotionManager()

    private var referenceFrames: [HumanFrame] = []
    private var referenceAnalysisResult: ReferenceAnalysisResult?
    private var targetLock: ReferenceTargetLock?
    // Protected by visionStateLock; each camera remembers its settings until the
    // camera screen is exited and entered again.
    private var cameraDetectionSettings = CameraDetectionSettingsStore()
    private var isFaceDetectionEnabled: Bool { detectionSettingsSnapshot().faceDetectionEnabled }
    private var selfieCountdownDuration: SelfieCountdownDuration = .off
    private var countdownWorkItem: DispatchWorkItem?
    private var countdownGeneration = 0
    // Only accessed on the serial Vision queue.
    private var selfieReferenceFrames: [HumanFrame] = []
    private let selfieZoomState = AlignmentStateMachine()
    private var selfieReferenceFaceBoxes: [HumanFaceFrame] = [] {
        didSet {
            referenceThumbnailView.faceBoxes = selfieReferenceFaceBoxes
            (presentedViewController as? ReferencePreviewViewController)?.setFaceBoxes(selfieReferenceFaceBoxes)
            referencePersonPicker?.setFaceBoxes(selfieReferenceFaceBoxes)
        }
    }
    private var selfieAlignmentStates: [Int: AlignmentStateMachine] = [:]
    private weak var referencePersonPicker: ReferencePersonPickerViewController?
    private(set) var referenceAnalysisGeneration = ReferenceAnalysisGeneration()
    private var currentAnalysisMode: ReferenceAnalysisMode = .humanBoxes
    private var currentAspectOption: PhotoAspectOption?
    private var currentOutputAspectRatio: CGFloat = 3 / 4
    private var currentReferenceImage: UIImage?
    private var currentReferenceFraming = ReferenceCropSelection()
    private var currentReferenceSourceSize = CGSize.zero
    private var activeReferenceID: String?
    private var lastAppliedReferenceItem: ReferenceItem?
    private var hasAppliedReference = false
    private var currentRenderSize: CGSize = .zero
    private var frameGeneration = 0
    private var visionIsActive = false
    private var cameraFacing: CameraFacing = .rear
    private var manualZoomOverride = false
    private var automaticZoomCaptureSuspended = false // Protected by visionStateLock.
    private var automaticZoomCommandGeneration = 0
    private var pendingLiveTargetPoint: CGPoint?
    private var pendingLiveTargetGeneration = 0
    private var lastPresentedLiveFrame: HumanFrame?
    private var lastAutomaticZoomAt: CFTimeInterval = 0
    private var stableAutomaticZoom = StableAutomaticZoom()
    private var frameCounter = 0
    private var isProcessingFrame = false
    private var photoProcessor: PhotoCaptureProcessor?
    private var privateCaptureGeneration = 0
    private var isCapturingPhoto = false
    private var pendingPhotoSaves: [PendingPhotoSave] = []
    private var isRequestingPhotoAuthorization = false
    private var nextCaptureSequence = 0
    private var latestLibrarySequence = -1
    private var latestComparisonReference: UIImage?
    private var latestComparisonPhoto: UIImage?
    private var capturedPreview: UIImageView?
    private var capturedPreviewPhoto: PendingPhotoSave?
    private var capturedPreviewState: CapturedPreviewState = .dismissed
    private var capturedPreviewWorkItem: DispatchWorkItem?
    private var isSessionConfigured = false
    private var isSwitchingCamera = false
    private var videoBuffersArePortraitRotated = false
    private var wantsCameraRunning = false

    private var detectionSettingsWhileLocked: CameraDetectionSettings {
        cameraDetectionSettings.settings(for: cameraFacing)
    }

    private func detectionSettingsSnapshot() -> CameraDetectionSettings {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        return detectionSettingsWhileLocked
    }

    private func updateDetectionSettings(_ update: (inout CameraDetectionSettings) -> Void) {
        visionStateLock.lock()
        cameraDetectionSettings.update(for: cameraFacing, update)
        automaticZoomCommandGeneration &+= 1
        pendingLiveTargetPoint = nil
        pendingLiveTargetGeneration = 0
        visionStateLock.unlock()
    }
    private var isPermissionAlertPresented = false
    private var isPhotoPermissionAlertPresented = false
    private var isPresentingCameraOverlay = false
    private var isOnboardingPresented = false

    func setOnboardingPresented(_ presented: Bool) {
        guard isOnboardingPresented != presented else { return }
        isOnboardingPresented = presented
        if presented { cancelCountdown(); cameraDevice?.cancelVideoZoomRamp() }
        updateCaptureControlAvailability()
    }
    private var setHardwareCaptureEnabled: ((Bool) -> Void)?

    private enum ZoomChangeSource {
        case manual
        case automatic(generation: Int)
    }

    init(referenceStore: ReferenceStore) {
        self.referenceStore = referenceStore
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setShareSessionUserID(_ userID: UUID?) {
        guard shareSessionUserID != userID else { return }
        let previousUserID = shareSessionUserID
        shareSessionUserID = userID
        if userID == nil {
            referenceStore.manualTargetFrames.clear()
            referenceStore.personSelections.clear()
        } else if let previousUserID, previousUserID != userID {
            referenceStore.manualTargetFrames.clear(for: previousUserID)
            referenceStore.personSelections.clear(for: previousUserID)
        }
        resetPrivateCaptureState()
        if isViewLoaded { applySelectedReference() }
    }

    func resetPrivateCaptureState() {
        cancelCountdown()
        privateCaptureGeneration &+= 1
        photoProcessor = nil
        setCaptureInProgress(false)
        pendingPhotoSaves.forEach {
            $0.locationResolutionTask.cancel()
            $0.backgroundTask.end()
        }
        pendingPhotoSaves.removeAll()
        captureLocationProvider.stop()
        capturedPreviewWorkItem?.cancel()
        capturedPreviewWorkItem = nil
        capturedPreview?.removeFromSuperview()
        clearCapturedPreview()
        latestComparisonPhoto = nil
        latestComparisonReference = nil
        comparisonButton.alpha = 0
        comparisonButton.isHidden = true
        targetLock = nil
        lastPresentedLiveFrame = nil
        visionStateLock.lock()
        manualZoomOverride = false
        automaticZoomCommandGeneration &+= 1
        pendingLiveTargetPoint = nil
        pendingLiveTargetGeneration = 0
        visionStateLock.unlock()
        latestLibrarySequence = -1
        libraryButton.setImage(UIImage(systemName: "photo.on.rectangle.angled"), for: .normal)
        if let presentedViewController {
            presentedViewController.dismiss(animated: false) { [weak self] in
                self?.cameraOverlayDidDismiss()
            }
        } else {
            cameraOverlayDidDismiss()
        }
    }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .black
        renderView.translatesAutoresizingMaskIntoConstraints = false
        renderView.accessibilityIdentifier = "camera.preview"
        view.addSubview(renderView)
        NSLayoutConstraint.activate([
            renderView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            renderView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            renderView.topAnchor.constraint(equalTo: view.topAnchor),
            renderView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        configureReferenceButton()
        configureAspectControl()
        configureComparisonButton()
        configureShutter()
        configureFlipCameraButton()
        configureZoomControls()
        configureCaptureFeedback()
        configureShutterHitTarget()
        configureAIAlignmentPlacement()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        renderView.onAlignmentMaskPresented = { [weak self] in
            guard let self, self.cameraControlState.allowsCapture else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(applyTheme), name: AppThemeStore.didChange, object: nil
        )
        renderView.setSession(captureSession)
        configureHardwareCaptureInteraction()
        NotificationCenter.default.addObserver(
            self, selector: #selector(referenceChanged),
            name: .firstgramReferenceChanged, object: referenceStore
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(captureSessionInterrupted),
            name: AVCaptureSession.wasInterruptedNotification, object: captureSession
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(captureSessionRuntimeError),
            name: AVCaptureSession.runtimeErrorNotification, object: captureSession
        )
        applySelectedReference()
        updateCaptureControlAvailability()
    }

    @objc private func applyTheme() {
        guard isViewLoaded else { return }
        renderView.applyTheme()
        libraryButton.layer.borderColor = CameraRenderView.brandGreen.cgColor
        libraryButton.tintColor = CameraRenderView.brandPink
        referenceButton.layer.borderColor = CameraRenderView.brandGreen.cgColor
        referenceButton.tintColor = CameraRenderView.brandPink
        comparisonButton.layer.borderColor = CameraRenderView.brandPink.cgColor
        shutterButton.layer.borderColor = CameraRenderView.brandPink.cgColor
        saveStatusLabel.textColor = CameraRenderView.brandGreen
        updateAIAlignmentButton()
        updateManualFramesButton()
        updateFaceDetectionButton()
        rebuildCountdownMenu()
        updateZoomSelection(currentDisplayZoom)
        refreshThemeDrawing(in: view)
    }

    private func refreshThemeDrawing(in view: UIView) {
        view.setNeedsDisplay()
        view.setNeedsLayout()
        view.subviews.forEach { refreshThemeDrawing(in: $0) }
    }

    @objc private func captureSessionInterrupted() { cancelCountdown() }
    @objc private func captureSessionRuntimeError() { cancelCountdown() }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if presentedViewController == nil {
            isPresentingCameraOverlay = false
        }
        refreshCameraRotation()
        updateCaptureControlAvailability()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        cameraControlHaptics.cancel()
        cancelCountdown()
        setHardwareCaptureEnabled?(false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safeWidth = view.safeAreaLayoutGuide.layoutFrame.width
        if safeWidth > 0 {
            // Keep the leftmost detection control clear of the 72pt reference
            // thumbnail, including on the narrowest supported iPhone width.
            let spacing = min(8, max(1.5, (safeWidth - 342) / 4))
            if cameraControlSpacingConstraints.first?.constant != -spacing {
                cameraControlSpacingConstraints.forEach { $0.constant = -spacing }
            }
        }
        visionStateLock.lock()
        currentRenderSize = renderView.bounds.size
        visionStateLock.unlock()
    }

    /// SwiftUI page containers preload child controllers. Camera permission and capture must
    /// therefore follow the selected page, not `viewDidLoad`/appearance callbacks.
    func setCameraActive(_ active: Bool) {
        if !active { cameraControlHaptics.cancel() }
        guard wantsCameraRunning != active else { return }
        wantsCameraRunning = active
        if !active {
            dismissCameraSelection()
            cameraSettingHideWorkItem?.cancel()
            cameraSettingLabel.layer.removeAllAnimations()
            cameraSettingLabel.alpha = 0
        }
        if active {
            BehaviorAnalytics.shared.cameraOpened()
            if let item = referenceStore.selected, referenceStore.image(for: item) != nil {
                BehaviorAnalytics.shared.referenceLoaded(item)
            }
        }
        else { BehaviorAnalytics.shared.cameraClosed() }
        if active {
            visionStateLock.lock()
            cameraDetectionSettings.reset()
            manualZoomOverride = false
            automaticZoomCommandGeneration &+= 1
            pendingLiveTargetPoint = nil
            pendingLiveTargetGeneration = 0
            visionStateLock.unlock()
            updateAIAlignmentButton()
            updateManualFramesButton()
            updateFaceDetectionButton()
            reloadReferenceMaskIfNeeded()
            captureLocationProvider.start()
            applyCameraMode(cameraFacingSnapshot())
            requestCameraAccess()
        } else {
            captureLocationProvider.stop()
            endVisionSession()
            stopSession()
        }
        updateCaptureControlAvailability()
        onAIAlignmentChanged?(active && detectionSettingsSnapshot().aiZoomEnabled)
    }

    private func configureReferenceButton() {
        libraryButton.translatesAutoresizingMaskIntoConstraints = false
        libraryButton.clipsToBounds = true
        libraryButton.layer.cornerRadius = 13
        libraryButton.layer.borderWidth = 2
        libraryButton.layer.borderColor = CameraRenderView.brandGreen.cgColor
        libraryButton.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        libraryButton.tintColor = CameraRenderView.brandPink
        libraryButton.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: 24, weight: .semibold),
            forImageIn: .normal
        )
        libraryButton.setImage(UIImage(systemName: "photo.on.rectangle.angled"), for: .normal)
        libraryButton.accessibilityLabel = String(localized: "camera.choose_reference")
        libraryButton.accessibilityIdentifier = CameraSpotlightTarget.library
        libraryButton.addTarget(self, action: #selector(openReferencePicker), for: .touchUpInside)
        view.addSubview(libraryButton)

        referenceButton.translatesAutoresizingMaskIntoConstraints = false
        referenceButton.clipsToBounds = true
        referenceButton.layer.cornerRadius = 13
        referenceButton.layer.borderWidth = 2
        referenceButton.layer.borderColor = CameraRenderView.brandGreen.cgColor
        referenceButton.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        referenceButton.tintColor = CameraRenderView.brandPink
        referenceButton.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: 24, weight: .semibold),
            forImageIn: .normal
        )
        referenceButton.isHidden = true
        referenceButton.accessibilityLabel = String(localized: "camera.reference_picture")
        referenceButton.accessibilityIdentifier = CameraSpotlightTarget.referencePreview
        referenceButton.addTarget(self, action: #selector(openReferencePreview), for: .touchUpInside)
        view.addSubview(referenceButton)

        referenceThumbnailView.translatesAutoresizingMaskIntoConstraints = false
        referenceThumbnailView.contentMode = .scaleAspectFill
        referenceThumbnailView.clipsToBounds = true
        referenceThumbnailView.layer.cornerRadius = 11
        referenceThumbnailView.isHidden = true
        referenceThumbnailView.isUserInteractionEnabled = false
        referenceButton.addSubview(referenceThumbnailView)
        NSLayoutConstraint.activate([
            libraryButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            libraryButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -26),
            libraryButton.widthAnchor.constraint(equalToConstant: 58),
            libraryButton.heightAnchor.constraint(equalTo: libraryButton.widthAnchor),
            referenceButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            referenceButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            referenceButton.widthAnchor.constraint(equalToConstant: 72),
            referenceButton.heightAnchor.constraint(equalToConstant: 96),
            referenceThumbnailView.leadingAnchor.constraint(equalTo: referenceButton.leadingAnchor, constant: 3),
            referenceThumbnailView.trailingAnchor.constraint(equalTo: referenceButton.trailingAnchor, constant: -3),
            referenceThumbnailView.topAnchor.constraint(equalTo: referenceButton.topAnchor, constant: 3),
            referenceThumbnailView.bottomAnchor.constraint(equalTo: referenceButton.bottomAnchor, constant: -3)
        ])
    }

    private func configureAspectControl() {
        manualFramesButton.translatesAutoresizingMaskIntoConstraints = false
        manualFramesButton.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        for (index, name) in ["box", "mask", "none"].enumerated() {
            manualFramesButton.imageForSegment(at: index)?.accessibilityLabel = name
        }
        manualFramesButton.selectedSegmentTintColor = CameraRenderView.brandGreen
        manualFramesButton.accessibilityIdentifier = "camera.manual.guidance"
        manualFramesButton.accessibilityLabel = String(localized: "camera.control.body_detection")
        manualFramesButton.addTarget(self, action: #selector(selectManualReferenceGuidance), for: .valueChanged)
        view.addSubview(manualFramesButton)

        faceDetectionButton.accessibilityIdentifier = "camera.face_detection"
        faceDetectionButton.translatesAutoresizingMaskIntoConstraints = false
        faceDetectionButton.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        faceDetectionButton.layer.cornerRadius = 6
        faceDetectionButton.addTarget(self, action: #selector(toggleFaceDetection), for: .touchUpInside)
        faceDetectionIcon.translatesAutoresizingMaskIntoConstraints = false
        faceDetectionIcon.drawsFace = true
        faceDetectionIcon.isUserInteractionEnabled = false
        faceDetectionButton.addSubview(faceDetectionIcon)
        view.addSubview(faceDetectionButton)

        aiAlignmentButton.accessibilityIdentifier = "camera.ai_alignment"
        aiAlignmentButton.translatesAutoresizingMaskIntoConstraints = false
        aiAlignmentButton.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        aiAlignmentButton.layer.cornerRadius = 6
        aiAlignmentButton.accessibilityTraits = [.button, .selected]
        aiAlignmentButton.addTarget(self, action: #selector(toggleAIAlignment), for: .touchUpInside)
        let aiIcon = aiAlignmentIcon
        aiIcon.translatesAutoresizingMaskIntoConstraints = false
        aiIcon.isUserInteractionEnabled = false
        aiAlignmentButton.addSubview(aiIcon)
        view.addSubview(aiAlignmentButton)

        gridButton.accessibilityIdentifier = "camera.grid"
        gridButton.translatesAutoresizingMaskIntoConstraints = false
        gridButton.layer.cornerRadius = 6
        gridButton.addTarget(self, action: #selector(toggleGrid), for: .touchUpInside)
        view.addSubview(gridButton)

        ratioButton.translatesAutoresizingMaskIntoConstraints = false
        ratioButton.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        ratioButton.tintColor = .white
        ratioButton.layer.cornerRadius = 18
        ratioButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        ratioButton.addTarget(self, action: #selector(showAspectSelection), for: .touchUpInside)
        view.addSubview(ratioButton)

        countdownButton.translatesAutoresizingMaskIntoConstraints = false
        countdownButton.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        countdownButton.tintColor = .white
        countdownButton.layer.cornerRadius = 18
        countdownButton.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold),
            forImageIn: .normal
        )
        countdownButton.setImage(UIImage(systemName: "timer"), for: .normal)
        countdownButton.accessibilityIdentifier = "camera.countdown"
        countdownButton.accessibilityLabel = "timer"
        countdownButton.addTarget(self, action: #selector(showCountdownSelection), for: .touchUpInside)
        view.addSubview(countdownButton)
        NSLayoutConstraint.activate([
            ratioButton.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -16
            ),
            ratioButton.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor,
                constant: 16
            ),
            ratioButton.heightAnchor.constraint(equalToConstant: 36),
            ratioButton.widthAnchor.constraint(equalToConstant: 58),
            countdownButton.topAnchor.constraint(equalTo: ratioButton.bottomAnchor, constant: 8),
            countdownButton.trailingAnchor.constraint(equalTo: ratioButton.trailingAnchor),
            countdownButton.widthAnchor.constraint(equalToConstant: 36),
            countdownButton.heightAnchor.constraint(equalTo: ratioButton.heightAnchor),
            gridButton.centerYAnchor.constraint(equalTo: ratioButton.centerYAnchor),
            gridButton.widthAnchor.constraint(equalToConstant: 36),
            gridButton.heightAnchor.constraint(equalTo: ratioButton.heightAnchor),
            aiAlignmentButton.widthAnchor.constraint(equalToConstant: 36),
            aiAlignmentButton.heightAnchor.constraint(equalTo: ratioButton.heightAnchor),
            aiIcon.centerXAnchor.constraint(equalTo: aiAlignmentButton.centerXAnchor),
            aiIcon.centerYAnchor.constraint(equalTo: aiAlignmentButton.centerYAnchor),
            aiIcon.leadingAnchor.constraint(equalTo: aiAlignmentButton.leadingAnchor, constant: 7),
            aiIcon.trailingAnchor.constraint(equalTo: aiAlignmentButton.trailingAnchor, constant: -7),
            aiIcon.topAnchor.constraint(equalTo: aiAlignmentButton.topAnchor, constant: 4),
            aiIcon.bottomAnchor.constraint(equalTo: aiAlignmentButton.bottomAnchor, constant: -4),
            manualFramesButton.centerYAnchor.constraint(equalTo: gridButton.centerYAnchor),
            manualFramesButton.heightAnchor.constraint(equalToConstant: 36),
            manualFramesButton.widthAnchor.constraint(equalToConstant: 108),
            faceDetectionButton.centerYAnchor.constraint(equalTo: manualFramesButton.centerYAnchor),
            faceDetectionButton.widthAnchor.constraint(equalToConstant: 36),
            faceDetectionButton.heightAnchor.constraint(equalTo: ratioButton.heightAnchor),
            faceDetectionIcon.leadingAnchor.constraint(equalTo: faceDetectionButton.leadingAnchor, constant: 9),
            faceDetectionIcon.trailingAnchor.constraint(equalTo: faceDetectionButton.trailingAnchor, constant: -9),
            faceDetectionIcon.topAnchor.constraint(equalTo: faceDetectionButton.topAnchor, constant: 6),
            faceDetectionIcon.bottomAnchor.constraint(equalTo: faceDetectionButton.bottomAnchor, constant: -6)
        ])
        cameraControlSpacingConstraints = [
            manualFramesButton.trailingAnchor.constraint(equalTo: gridButton.leadingAnchor, constant: -8),
            faceDetectionButton.trailingAnchor.constraint(equalTo: manualFramesButton.leadingAnchor, constant: -8),
            gridButton.trailingAnchor.constraint(equalTo: ratioButton.leadingAnchor, constant: -8)
        ]
        NSLayoutConstraint.activate(cameraControlSpacingConstraints)
        renderView.setGridVisible(isGridVisible)
        updateGridButton()
        updateAIAlignmentButton()
        updateManualFramesButton()
        updateFaceDetectionButton()
        rebuildAspectMenu()
        rebuildCountdownMenu()
    }

    @objc private func toggleAIAlignment() {
        guard !isSwitchingCamera else { return }
        updateDetectionSettings { $0.setAIZoomEnabled(!$0.aiZoomEnabled) }
        let settings = detectionSettingsSnapshot()
        cameraControlHaptics.tap(charging: settings.aiZoomEnabled)
        showCameraSetting(String(localized: "camera.control.ai_zoom"), enabled: settings.aiZoomEnabled)
        if settings.aiZoomEnabled {
            visionStateLock.lock()
            manualZoomOverride = false
            visionStateLock.unlock()
        } else {
            cameraDevice?.cancelVideoZoomRamp()
        }
        syncDetectionControlsAndVision()
        onAIAlignmentChanged?(settings.aiZoomEnabled)
    }

    @objc private func selectManualReferenceGuidance() {
        guard !isSwitchingCamera, !detectionSettingsSnapshot().aiZoomEnabled,
              let mode = ManualReferenceGuidanceMode(rawValue: manualFramesButton.selectedSegmentIndex) else { return }
        cameraControlHaptics.tap(charging: false)
        updateDetectionSettings { $0.setManualGuidanceMode(mode) }
        syncDetectionControlsAndVision()
    }

    @objc private func toggleFaceDetection() {
        guard !isSwitchingCamera else { return }
        cameraControlHaptics.tap(charging: false)
        updateDetectionSettings { $0.setFaceDetectionEnabled(!$0.faceDetectionEnabled) }
        let settings = detectionSettingsSnapshot()
        showCameraSetting(String(localized: "camera.control.face_detection"), enabled: settings.faceDetectionEnabled)
        syncDetectionControlsAndVision()
    }

    private func syncDetectionControlsAndVision() {
        let settings = detectionSettingsSnapshot()
        let facing = cameraFacingSnapshot()
        updateAIAlignmentButton()
        updateManualFramesButton()
        updateFaceDetectionButton()
        renderView.setDetectionSettings(settings, facing: facing)
        visionStateLock.lock()
        frameGeneration += 1
        automaticZoomCommandGeneration &+= 1
        pendingLiveTargetPoint = nil
        pendingLiveTargetGeneration = 0
        visionStateLock.unlock()
        frameCounter = 0
        renderView.resetAlignmentOverlay()
        renderView.setLiveFrame(nil)
        renderView.setLiveFrames([])
        visionQueue.async { [weak self] in
            self?.alignmentState.reset()
            self?.selfieZoomState.reset()
            self?.liveHumanDetector.resetTracking()
        }
        applyCameraMode(facing)
        reloadReferenceMaskIfNeeded()
    }

    private func reloadReferenceMaskIfNeeded() {
        guard detectionSettingsSnapshot().requiresForegroundMaskReload(
                  referenceMaskRequested: referenceForegroundMaskRequested
              ),
              currentAnalysisMode == .humanBoxes,
              let image = currentReferenceImage else { return }
        let generation = beginReferenceGeneration(
            mode: currentAnalysisMode,
            outputAspectRatio: currentOutputAspectRatio
        )
        loadReferenceHuman(from: image, generation: generation, includesForegroundMask: true)
    }

    private func updateAIAlignmentButton() {
        let enabled = detectionSettingsSnapshot().aiZoomEnabled
        aiAlignmentButton.isHidden = isSwitchingCamera
        updateDetectionButtonAppearance(aiAlignmentButton, enabled: enabled, color: CameraRenderView.brandPink)
        aiAlignmentButton.accessibilityValue = enabled ? "On" : "Off"
        aiAlignmentButton.accessibilityTraits = enabled ? [.button, .selected] : [.button]
        aiAlignmentButton.accessibilityLabel = String(localized: "camera.control.ai_zoom")
    }

    private func updateManualFramesButton() {
        let settings = detectionSettingsSnapshot()
        manualFramesButton.isHidden = isSwitchingCamera
        manualFramesButton.selectedSegmentIndex = settings.manualGuidanceMode.rawValue
        manualFramesButton.isEnabled = !settings.aiZoomEnabled
        manualFramesButton.alpha = settings.aiZoomEnabled ? 0.4 : 1
        manualFramesButton.selectedSegmentTintColor = CameraRenderView.brandGreen
    }

    private func updateFaceDetectionButton() {
        let enabled = detectionSettingsSnapshot().faceDetectionEnabled
        faceDetectionButton.isHidden = isSwitchingCamera
        updateDetectionButtonAppearance(faceDetectionButton, enabled: enabled, color: CameraRenderView.brandGreen)
        faceDetectionButton.accessibilityLabel = String(localized: "camera.control.face_detection")
        faceDetectionButton.accessibilityValue = enabled ? "On" : "Off"
        faceDetectionButton.accessibilityTraits = enabled ? [.button, .selected] : [.button]
    }

    private func updateDetectionButtonAppearance(_ button: UIButton, enabled: Bool, color: UIColor) {
        let icon: UIView = button === aiAlignmentButton ? aiAlignmentIcon : faceDetectionIcon
        let iconSize = button === aiAlignmentButton
            ? CGSize(width: 22, height: 28) : CGSize(width: 18, height: 24)
        icon.bounds = CGRect(origin: .zero, size: iconSize)
        let glyph = UIGraphicsImageRenderer(size: iconSize).image { _ in
            icon.draw(icon.bounds)
        }
        icon.isHidden = true
        setToggleAppearance(button, glyph: glyph, enabled: enabled, color: color)
    }

    private func setToggleAppearance(_ button: UIButton, glyph: UIImage, enabled: Bool, color: UIColor) {
        button.backgroundColor = .clear
        button.tintColor = .white
        let size = CGSize(width: 36, height: 36)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            (enabled ? color : UIColor.black.withAlphaComponent(0.52)).setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6).fill()
            glyph.draw(at: CGPoint(x: (size.width - glyph.size.width) / 2,
                                   y: (size.height - glyph.size.height) / 2),
                       blendMode: enabled ? .destinationOut : .normal, alpha: 1)
        }
        button.setBackgroundImage(image, for: .normal)
    }

    private func updateGridButton() {
        let glyph = UIImage(
            systemName: "squareshape.split.3x3",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        )?.withTintColor(.white, renderingMode: .alwaysOriginal) ?? UIImage()
        setToggleAppearance(gridButton, glyph: glyph, enabled: isGridVisible, color: CameraRenderView.brandGreen)
        gridButton.accessibilityLabel = String(localized: "camera.control.grid")
        gridButton.accessibilityValue = isGridVisible ? "On" : "Off"
        gridButton.accessibilityTraits = isGridVisible ? [.button, .selected] : [.button]
    }

    @objc private func toggleGrid() {
        isGridVisible.toggle()
        UserDefaults.standard.set(isGridVisible, forKey: Self.gridVisibleKey)
        renderView.setGridVisible(isGridVisible)
        updateGridButton()
    }

    private func rebuildAspectMenu() {
        if let currentAspectOption {
            ratioButton.setTitle(currentAspectOption.title, for: .normal)
            ratioButton.setImage(nil, for: .normal)
            ratioButton.accessibilityLabel = String.localizedStringWithFormat(
                String(localized: "a11y.camera.aspect_ratio"),
                currentAspectOption.title
            )
        } else {
            ratioButton.setTitle(nil, for: .normal)
            ratioButton.setImage(UIImage(systemName: "aspectratio"), for: .normal)
            ratioButton.accessibilityLabel = nil
        }
    }

    private func rebuildCountdownMenu() {
        countdownButton.tintColor = selfieCountdownDuration == .off ? .white : CameraRenderView.brandPink
        countdownButton.accessibilityValue = selfieCountdownDuration == .off ? "Off" : "\(selfieCountdownDuration.seconds)"
    }

    private func showCameraSetting(_ name: String, enabled: Bool) {
        cameraSettingHideWorkItem?.cancel()
        cameraSettingLabel.layer.removeAllAnimations()
        cameraSettingLabel.text = "\(name) \(enabled ? String(localized: "camera.control.enabled") : String(localized: "camera.control.disabled"))"
        view.bringSubviewToFront(cameraSettingLabel)
        UIView.animate(withDuration: 0.15) { self.cameraSettingLabel.alpha = 1 }
        let hide = DispatchWorkItem { [weak self] in
            guard let self else { return }
            UIView.animate(withDuration: 0.25) { self.cameraSettingLabel.alpha = 0 }
        }
        cameraSettingHideWorkItem = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: hide)
    }

    @objc private func showAspectSelection() {
        let options = PhotoAspectOption.allCases
        showCameraSelection(titles: options.map(\.title), selectedIndex: options.firstIndex { $0 == currentAspectOption }) { [weak self] index in
            self?.selectAspectOption(options[index])
        }
    }

    @objc private func showCountdownSelection() {
        let options = SelfieCountdownDuration.allCases
        showCameraSelection(titles: options.map { $0 == .off ? "Off" : "\($0.seconds)" }, selectedIndex: options.firstIndex(of: selfieCountdownDuration)) { [weak self] index in
            guard let self else { return }
            self.selfieCountdownDuration = options[index]
            self.cancelCountdown()
            self.rebuildCountdownMenu()
            self.showCameraSetting(String(localized: "camera.control.countdown"), enabled: self.selfieCountdownDuration != .off)
        }
    }

    private func showCameraSelection(titles: [String], selectedIndex: Int?, select: @escaping (Int) -> Void) {
        guard cameraSelectionOverlay == nil, !isPresentingCameraOverlay, presentedViewController == nil else { return }
        let overlay = UIControl()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.backgroundColor = UIColor.black.withAlphaComponent(0.25)
        overlay.accessibilityViewIsModal = true
        overlay.addTarget(self, action: #selector(dismissCameraSelection), for: .touchUpInside)
        let panel = UIStackView()
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.axis = .vertical
        panel.backgroundColor = UIColor.black.withAlphaComponent(0.88)
        panel.layer.cornerRadius = 18
        panel.clipsToBounds = true
        for (index, title) in titles.enumerated() {
            let button = UIButton(type: .system)
            var configuration = UIButton.Configuration.plain()
            configuration.title = title
            configuration.image = index == selectedIndex ? UIImage(systemName: "checkmark") : nil
            configuration.imagePadding = 10
            configuration.baseForegroundColor = index == selectedIndex ? CameraRenderView.brandPink : .white
            button.configuration = configuration
            button.accessibilityTraits = index == selectedIndex ? [.button, .selected] : [.button]
            button.heightAnchor.constraint(equalToConstant: 48).isActive = true
            button.addAction(UIAction { [weak self] _ in
                self?.dismissCameraSelection()
                select(index)
            }, for: .touchUpInside)
            panel.addArrangedSubview(button)
        }
        overlay.addSubview(panel)
        view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: view.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            panel.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            panel.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            panel.widthAnchor.constraint(equalToConstant: 200)
        ])
        cameraSelectionOverlay = overlay
        updateCaptureControlAvailability()
        UIAccessibility.post(notification: .screenChanged, argument: panel.arrangedSubviews.first)
    }

    @objc private func dismissCameraSelection() {
        cameraSelectionOverlay?.removeFromSuperview()
        cameraSelectionOverlay = nil
        updateCaptureControlAvailability()
    }

    private func resetSelfieAnalysis() {
        setSelfieReferenceFrames([])
        selfieReferenceFaceBoxes = []
        renderView.setSelfieAlignedIndices([])
        renderView.setReferenceHumans([])
        renderView.setReferenceFaceBoxes([])
        renderView.setLiveFrames([])
        visionQueue.async { [weak self] in
            self?.liveHumanDetector.resetTracking()
        }
    }

    private func setSelfieReferenceFrames(_ frames: [HumanFrame], generation: Int? = nil) {
        visionQueue.async { [weak self] in
            guard let self else { return }
            if let generation, !self.isReferenceGenerationCurrent(generation) { return }
            self.selfieReferenceFrames = frames
            self.selfieAlignmentStates = [:]
            self.selfieZoomState.reset()
        }
    }

    private func configureComparisonButton() {
        comparisonButton.translatesAutoresizingMaskIntoConstraints = false
        comparisonButton.clipsToBounds = true
        comparisonButton.layer.cornerRadius = 13
        comparisonButton.layer.borderWidth = 2
        comparisonButton.layer.borderColor = CameraRenderView.brandPink.cgColor
        comparisonButton.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        comparisonButton.alpha = 0
        comparisonButton.isHidden = true
        comparisonButton.accessibilityIdentifier = "camera.comparison"
        comparisonButton.accessibilityLabel = String(localized: "a11y.camera.compare")
        comparisonButton.addTarget(self, action: #selector(openComparison), for: .touchUpInside)

        let icon = ComparisonSplitIconView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.isUserInteractionEnabled = false
        comparisonButton.addSubview(icon)
        view.addSubview(comparisonButton)
        NSLayoutConstraint.activate([
            comparisonButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            comparisonButton.topAnchor.constraint(equalTo: referenceButton.bottomAnchor, constant: 60),
            comparisonButton.widthAnchor.constraint(equalToConstant: 58),
            comparisonButton.heightAnchor.constraint(equalTo: comparisonButton.widthAnchor),
            icon.centerXAnchor.constraint(equalTo: comparisonButton.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: comparisonButton.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 30),
            icon.heightAnchor.constraint(equalToConstant: 36)
        ])
    }

    private func configureShutter() {
        shutterButton.translatesAutoresizingMaskIntoConstraints = false
        shutterButton.backgroundColor = UIColor.white.withAlphaComponent(0.92)
        shutterButton.layer.cornerRadius = 31
        shutterButton.layer.borderWidth = 5
        shutterButton.layer.borderColor = CameraRenderView.brandPink.cgColor
        shutterButton.accessibilityIdentifier = "camera.shutter"
        shutterButton.accessibilityLabel = String(localized: "camera.capture")
        shutterButton.addTarget(self, action: #selector(capturePhoto), for: .touchUpInside)
        view.addSubview(shutterButton)
        NSLayoutConstraint.activate([
            shutterButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            shutterButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
            shutterButton.widthAnchor.constraint(equalToConstant: 62),
            shutterButton.heightAnchor.constraint(equalTo: shutterButton.widthAnchor)
        ])
    }

    private func configureFlipCameraButton() {
        flipCameraButton.translatesAutoresizingMaskIntoConstraints = false
        flipCameraButton.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        flipCameraButton.tintColor = .white
        flipCameraButton.layer.cornerRadius = 24
        flipCameraButton.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: 23, weight: .semibold),
            forImageIn: .normal
        )
        flipCameraButton.setImage(
            UIImage(systemName: "arrow.triangle.2.circlepath.camera"),
            for: .normal
        )
        flipCameraButton.accessibilityIdentifier = "camera.flip"
        flipCameraButton.accessibilityLabel = String(localized: "camera.flip")
        flipCameraButton.addTarget(self, action: #selector(flipCamera), for: .touchUpInside)
        view.addSubview(flipCameraButton)
        NSLayoutConstraint.activate([
            flipCameraButton.centerXAnchor.constraint(
                equalTo: shutterButton.centerXAnchor,
                constant: 78
            ),
            flipCameraButton.centerYAnchor.constraint(equalTo: shutterButton.centerYAnchor),
            flipCameraButton.widthAnchor.constraint(equalToConstant: 48),
            flipCameraButton.heightAnchor.constraint(equalTo: flipCameraButton.widthAnchor)
        ])
    }

    /// AI sits in the bottom row, centered between the reference library and the
    /// shutter's enlarged hit area so the two never share touches.
    private func configureAIAlignmentPlacement() {
        let gap = UILayoutGuide()
        view.addLayoutGuide(gap)
        NSLayoutConstraint.activate([
            gap.leadingAnchor.constraint(equalTo: libraryButton.trailingAnchor),
            gap.trailingAnchor.constraint(equalTo: shutterHitButton.leadingAnchor),
            aiAlignmentButton.centerXAnchor.constraint(equalTo: gap.centerXAnchor),
            aiAlignmentButton.centerYAnchor.constraint(equalTo: shutterButton.centerYAnchor)
        ])
    }

    private func configureZoomControls() {
        zoomWheel.translatesAutoresizingMaskIntoConstraints = false
        zoomWheel.alpha = 0
        zoomWheel.isHidden = true
        zoomWheel.onZoomChanged = { [weak self] zoom in
            self?.setDisplayZoom(zoom, animated: false)
        }
        zoomWheel.onInteractionBegan = { [weak self] in
            self?.suspendAutomaticZoom()
            self?.cancelZoomWheelHide()
        }
        zoomWheel.onInteractionEnded = { [weak self] in
            self?.resumeAutomaticZoomAfterManualChange()
            self?.scheduleZoomWheelHide()
        }
        zoomWheel.accessibilityIdentifier = "camera.zoom.wheel"
        view.addSubview(zoomWheel)

        zoomControl.translatesAutoresizingMaskIntoConstraints = false
        zoomControl.backgroundColor = UIColor.black.withAlphaComponent(0.48)
        zoomControl.layer.cornerRadius = 25
        zoomControl.clipsToBounds = true
        view.addSubview(zoomControl)

        zoomStack.translatesAutoresizingMaskIntoConstraints = false
        zoomStack.axis = .horizontal
        zoomStack.alignment = .center
        zoomStack.distribution = .fillEqually
        zoomStack.spacing = 2
        zoomControl.addSubview(zoomStack)
        NSLayoutConstraint.activate([
            zoomWheel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            zoomWheel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            zoomWheel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            zoomWheel.heightAnchor.constraint(equalToConstant: 230),
            zoomControl.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            zoomControl.bottomAnchor.constraint(equalTo: shutterButton.topAnchor, constant: -18),
            zoomControl.heightAnchor.constraint(equalToConstant: 50),
            zoomStack.leadingAnchor.constraint(equalTo: zoomControl.leadingAnchor, constant: 4),
            zoomStack.trailingAnchor.constraint(equalTo: zoomControl.trailingAnchor, constant: -4),
            zoomStack.topAnchor.constraint(equalTo: zoomControl.topAnchor, constant: 4),
            zoomStack.bottomAnchor.constraint(equalTo: zoomControl.bottomAnchor, constant: -4)
        ])
        setZoomStops([1], selected: 1)

        let zoomPan = UIPanGestureRecognizer(target: self, action: #selector(handleZoomControlPan(_:)))
        zoomPan.cancelsTouchesInView = true
        zoomControl.addGestureRecognizer(zoomPan)

        let zoomTap = UITapGestureRecognizer(target: self, action: #selector(handleZoomControlTap(_:)))
        zoomTap.cancelsTouchesInView = false
        zoomControl.addGestureRecognizer(zoomTap)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.cancelsTouchesInView = false
        pinch.delegate = self
        renderView.addGestureRecognizer(pinch)

        let overlayPeek = UILongPressGestureRecognizer(target: self, action: #selector(handleOverlayPeek(_:)))
        overlayPeek.minimumPressDuration = AlignmentOverlayConstants.peekMinimumPressDuration
        overlayPeek.cancelsTouchesInView = false
        overlayPeek.delegate = self
        renderView.addGestureRecognizer(overlayPeek)

        let cameraDoubleTap = UITapGestureRecognizer(
            target: self,
            action: #selector(handleCameraDoubleTap(_:))
        )
        cameraDoubleTap.numberOfTapsRequired = 2
        cameraDoubleTap.cancelsTouchesInView = false
        cameraDoubleTap.delegate = self
        renderView.addGestureRecognizer(cameraDoubleTap)
        let focusTap = UITapGestureRecognizer(target: self, action: #selector(handleFocusTap(_:)))
        focusTap.require(toFail: cameraDoubleTap)
        renderView.addGestureRecognizer(focusTap)

        renderView.isUserInteractionEnabled = true
    }

    private func configureCaptureFeedback() {
        cameraSettingLabel.translatesAutoresizingMaskIntoConstraints = false
        cameraSettingLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        cameraSettingLabel.textColor = .white
        cameraSettingLabel.textAlignment = .center
        cameraSettingLabel.backgroundColor = UIColor.black.withAlphaComponent(0.68)
        cameraSettingLabel.layer.cornerRadius = 16
        cameraSettingLabel.clipsToBounds = true
        cameraSettingLabel.alpha = 0
        cameraSettingLabel.isUserInteractionEnabled = false
        view.addSubview(cameraSettingLabel)

        captureFlashView.translatesAutoresizingMaskIntoConstraints = false
        captureFlashView.backgroundColor = .white
        captureFlashView.alpha = 0
        captureFlashView.isUserInteractionEnabled = false
        view.addSubview(captureFlashView)

        saveStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        saveStatusLabel.backgroundColor = UIColor.black.withAlphaComponent(0.68)
        saveStatusLabel.textColor = CameraRenderView.brandGreen
        saveStatusLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        saveStatusLabel.textAlignment = .center
        saveStatusLabel.layer.cornerRadius = 16
        saveStatusLabel.clipsToBounds = true
        saveStatusLabel.alpha = 0
        saveStatusLabel.isUserInteractionEnabled = false
        view.addSubview(saveStatusLabel)

        countdownLabel.translatesAutoresizingMaskIntoConstraints = false
        countdownLabel.textColor = .white
        countdownLabel.font = .systemFont(ofSize: 88, weight: .bold)
        countdownLabel.textAlignment = .center
        countdownLabel.alpha = 0
        countdownLabel.isUserInteractionEnabled = false
        view.addSubview(countdownLabel)

        NSLayoutConstraint.activate([
            captureFlashView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            captureFlashView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            captureFlashView.topAnchor.constraint(equalTo: view.topAnchor),
            captureFlashView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            saveStatusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            cameraSettingLabel.centerXAnchor.constraint(equalTo: zoomControl.centerXAnchor),
            cameraSettingLabel.bottomAnchor.constraint(equalTo: zoomControl.topAnchor, constant: -12),
            cameraSettingLabel.heightAnchor.constraint(equalToConstant: 32),
            cameraSettingLabel.widthAnchor.constraint(equalToConstant: 160),
            saveStatusLabel.bottomAnchor.constraint(equalTo: cameraSettingLabel.topAnchor, constant: -8),
            saveStatusLabel.heightAnchor.constraint(equalToConstant: 32),
            saveStatusLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 132),
            countdownLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            countdownLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            countdownLabel.widthAnchor.constraint(equalToConstant: 140),
            countdownLabel.heightAnchor.constraint(equalToConstant: 120)
        ])
    }

    private func configureShutterHitTarget() {
        shutterHitButton.translatesAutoresizingMaskIntoConstraints = false
        shutterHitButton.backgroundColor = .clear
        shutterHitButton.accessibilityIdentifier = "camera.shutter.hit"
        shutterHitButton.addTarget(self, action: #selector(capturePhoto), for: .touchUpInside)
        view.addSubview(shutterHitButton)
        NSLayoutConstraint.activate([
            shutterHitButton.centerXAnchor.constraint(equalTo: shutterButton.centerXAnchor),
            shutterHitButton.centerYAnchor.constraint(equalTo: shutterButton.centerYAnchor),
            shutterHitButton.widthAnchor.constraint(equalToConstant: 96),
            shutterHitButton.heightAnchor.constraint(equalToConstant: 96)
        ])
    }

    private func configureHardwareCaptureInteraction() {
        guard #available(iOS 17.2, *) else { return }
        let interaction = AVCaptureEventInteraction { [weak self] event in
            let phase: CameraHardwareCapturePhase
            switch event.phase {
            case .began:
                phase = .began
            case .ended:
                phase = .ended
            case .cancelled:
                phase = .cancelled
            @unknown default:
                phase = .cancelled
            }
            guard phase.triggersCapture else { return }
            DispatchQueue.main.async { [weak self] in
                self?.capturePhoto()
            }
        }
        interaction.isEnabled = false
        view.addInteraction(interaction)
        setHardwareCaptureEnabled = { [weak interaction] enabled in
            interaction?.isEnabled = enabled
        }
    }

    private var cameraControlState: CameraControlState {
        CameraControlState(
            isCameraActive: wantsCameraRunning,
            isSessionConfigured: isSessionConfigured,
            isSessionRunning: captureSession.isRunning,
            isCapturingPhoto: isCapturingPhoto,
            isPreviewActive: capturedPreview != nil,
            isSwitchingCamera: isSwitchingCamera,
            isPresentingOverlay: isOnboardingPresented || isPresentingCameraOverlay || cameraSelectionOverlay != nil || presentedViewController != nil
        )
    }

    private func updateCaptureControlAvailability() {
        let state = cameraControlState
        shutterButton.isEnabled = state.allowsCapture
        shutterHitButton.isEnabled = state.allowsCapture
        flipCameraButton.isEnabled = state.allowsCameraFlip
        flipCameraButton.alpha = state.allowsCameraFlip ? 1 : 0.5
        setHardwareCaptureEnabled?(state.allowsCapture)
        let adjustmentsEnabled =
            !isSwitchingCamera &&
            capturedPreview == nil &&
            !isOnboardingPresented && !isPresentingCameraOverlay &&
            cameraSelectionOverlay == nil &&
            presentedViewController == nil
        zoomControl.isUserInteractionEnabled = adjustmentsEnabled
        ratioButton.isUserInteractionEnabled = adjustmentsEnabled
        aiAlignmentButton.isUserInteractionEnabled = adjustmentsEnabled
        gridButton.isUserInteractionEnabled = adjustmentsEnabled
        manualFramesButton.isUserInteractionEnabled = adjustmentsEnabled
        faceDetectionButton.isUserInteractionEnabled = adjustmentsEnabled
        libraryButton.isUserInteractionEnabled = adjustmentsEnabled
        referenceButton.isUserInteractionEnabled = adjustmentsEnabled
        comparisonButton.isUserInteractionEnabled = adjustmentsEnabled
        countdownButton.isUserInteractionEnabled = adjustmentsEnabled && countdownWorkItem == nil
        countdownButton.isHidden = isSwitchingCamera || cameraFacingSnapshot() != .front
    }

    private func presentCameraOverlay(_ controller: UIViewController) {
        isPresentingCameraOverlay = true
        updateCaptureControlAvailability()
        if let overlay = controller as? CameraOverlayViewController {
            overlay.onDismiss = { [weak self] in
                self?.cameraOverlayDidDismiss()
            }
        }
        present(controller, animated: true)
        if Self.canObservePresentationDismissal(of: controller) {
            controller.presentationController?.delegate = self
        }
    }

    // UIKit throws if an alert-style UIAlertController's presentation delegate
    // is replaced. Alerts report dismissal through their own actions instead.
    static func canObservePresentationDismissal(of controller: UIViewController) -> Bool {
        guard let alert = controller as? UIAlertController else { return true }
        return alert.preferredStyle != .alert
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        cameraOverlayDidDismiss()
    }

    private func cameraOverlayDidDismiss(remainingAttempts: Int = 20) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.presentedViewController == nil else {
                // A late callback may arrive while another overlay is open.
                // Do not keep a polling chain alive for that overlay's lifetime.
                guard remainingAttempts > 0 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.cameraOverlayDidDismiss(remainingAttempts: remainingAttempts - 1)
                }
                return
            }
            self.isPresentingCameraOverlay = false
            self.updateCaptureControlAvailability()
        }
    }

    private func setZoomStops(_ stops: [CGFloat], selected: CGFloat) {
        zoomStack.arrangedSubviews.forEach {
            zoomStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        zoomButtons.removeAll()
        for stop in stops {
            let button = UIButton(type: .system)
            button.tag = Int((stop * 10).rounded())
            button.setTitle(zoomLabel(stop), for: .normal)
            button.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
            button.layer.cornerRadius = 21
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
            button.addTarget(self, action: #selector(beginZoomButtonInteraction(_:)), for: .touchDown)
            button.addTarget(self, action: #selector(selectZoom(_:)), for: .touchUpInside)
            button.addTarget(self, action: #selector(endZoomButtonInteraction(_:)), for: [.touchUpOutside, .touchCancel])
            button.accessibilityLabel = String.localizedStringWithFormat(
                String(localized: "camera.zoom"),
                zoomLabel(stop)
            )
            zoomStack.addArrangedSubview(button)
            zoomButtons[stop] = button
        }
        zoomWidthConstraint?.isActive = false
        zoomWidthConstraint = zoomControl.widthAnchor.constraint(equalToConstant: CGFloat(stops.count) * 44 + 8)
        zoomWidthConstraint?.isActive = true
        updateZoomSelection(selected)
    }

    private func zoomLabel(_ zoom: CGFloat) -> String {
        let rounded = (zoom * 10).rounded() / 10
        return rounded == rounded.rounded() ? "\(Int(rounded))×" : String(format: "%.1f×", rounded)
    }

    private func displayZoomMultiplier(for device: AVCaptureDevice) -> CGFloat {
        if #available(iOS 18.0, *) { return device.displayVideoZoomFactorMultiplier }
        switch device.deviceType {
        case .builtInTripleCamera, .builtInDualWideCamera: return 0.5
        default: return 1
        }
    }

    private func configureZoomStops(for device: AVCaptureDevice) {
        let multiplier = displayZoomMultiplier(for: device)
        let minimum = device.minAvailableVideoZoomFactor * multiplier
        let maximum = device.maxAvailableVideoZoomFactor * multiplier
        let stops: [CGFloat] = [0.5, 1, 2, 5].filter {
            $0 >= minimum - 0.01 && $0 <= maximum + 0.01
        }
        let current = device.videoZoomFactor * multiplier
        minimumDisplayZoom = minimum
        maximumDisplayZoom = maximum
        zoomWheel.configure(minimum: minimum, maximum: maximum, current: current)
        setZoomStops(stops.isEmpty ? [current] : stops, selected: current)
    }

    private func updateZoomSelection(_ displayZoom: CGFloat) {
        currentDisplayZoom = displayZoom
        zoomWheel.setCurrent(displayZoom)
        for (stop, button) in zoomButtons {
            let selected = abs(stop - displayZoom) < 0.08
            button.setTitleColor(selected ? CameraRenderView.brandPink : UIColor.white, for: .normal)
            button.backgroundColor = selected ? UIColor.black.withAlphaComponent(0.68) : UIColor.clear
        }
    }

    @objc private func beginZoomButtonInteraction(_ sender: UIButton) {
        suspendAutomaticZoom()
        showZoomWheel(current: currentDisplayZoom, schedulesHide: false)
    }

    @objc private func selectZoom(_ sender: UIButton) {
        let zoom = CGFloat(sender.tag) / 10
        setDisplayZoom(zoom, animated: true)
        resumeAutomaticZoomAfterManualChange()
        showZoomWheel(current: zoom, schedulesHide: true)
    }

    @objc private func endZoomButtonInteraction(_ sender: UIButton) {
        resumeAutomaticZoomAfterManualChange()
    }

    @objc private func handleZoomControlTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        showZoomWheel(current: currentDisplayZoom, schedulesHide: true)
    }

    private func showZoomWheel(current: CGFloat, schedulesHide: Bool) {
        cancelZoomWheelHide()
        zoomWheel.configure(minimum: minimumDisplayZoom, maximum: maximumDisplayZoom, current: current)
        zoomWheel.isHidden = false
        view.layoutIfNeeded()
        view.bringSubviewToFront(zoomWheel)
        view.bringSubviewToFront(libraryButton)
        view.bringSubviewToFront(referenceButton)
        view.bringSubviewToFront(faceDetectionButton)
        view.bringSubviewToFront(manualFramesButton)
        view.bringSubviewToFront(aiAlignmentButton)
        view.bringSubviewToFront(countdownButton)
        view.bringSubviewToFront(ratioButton)
        view.bringSubviewToFront(comparisonButton)
        view.bringSubviewToFront(shutterButton)
        view.bringSubviewToFront(shutterHitButton)
        view.bringSubviewToFront(flipCameraButton)
        view.bringSubviewToFront(zoomControl)
        view.bringSubviewToFront(saveStatusLabel)
        zoomWheel.alpha = 1
#if DEBUG
        print("[CameraZoom] wheel visible frame=\(zoomWheel.frame) bounds=\(zoomWheel.bounds)")
#endif
        if schedulesHide { scheduleZoomWheelHide() }
    }

    private func cancelZoomWheelHide() {
        zoomWheelVisibilityGeneration += 1
        zoomWheelHideWorkItem?.cancel()
        zoomWheelHideWorkItem = nil
    }

    private func scheduleZoomWheelHide() {
        zoomWheelHideWorkItem?.cancel()
        zoomWheelVisibilityGeneration += 1
        let generation = zoomWheelVisibilityGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, generation == self.zoomWheelVisibilityGeneration else { return }
            UIView.animate(withDuration: 0.2, animations: {
                self.zoomWheel.alpha = 0
            }) { _ in
                if self.zoomWheel.alpha == 0 { self.zoomWheel.isHidden = true }
            }
        }
        zoomWheelHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2, execute: work)
    }

    @objc private func handleZoomControlPan(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            suspendAutomaticZoom()
            zoomControlPanStartZoom = currentDisplayZoom
            showZoomWheel(current: currentDisplayZoom, schedulesHide: false)
        case .changed:
            cancelZoomWheelHide()
            let translation = recognizer.translation(in: zoomControl).x
            let range = log(maximumDisplayZoom) - log(minimumDisplayZoom)
            guard range > 0 else { return }
            let start = (log(zoomControlPanStartZoom) - log(minimumDisplayZoom)) / range
            let normalized = min(max(start - translation / 280, 0), 1)
            let zoom = exp(log(minimumDisplayZoom) + normalized * range)
            zoomWheel.setCurrent(zoom)
            setDisplayZoom(zoom, animated: false)
        case .ended, .cancelled, .failed:
            resumeAutomaticZoomAfterManualChange()
            scheduleZoomWheelHide()
        default:
            break
        }
    }

    private func setDisplayZoom(
        _ displayZoom: CGFloat,
        animated: Bool,
        source: ZoomChangeSource = .manual
    ) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.cameraDevice else { return }
            if case let .automatic(generation) = source {
                guard self.automaticZoomIsAllowed(at: CACurrentMediaTime()) else { return }
                self.visionStateLock.lock()
                let allowed = !self.manualZoomOverride &&
                    generation == self.automaticZoomCommandGeneration
                self.visionStateLock.unlock()
                guard allowed else { return }
            }
            let multiplier = self.displayZoomMultiplier(for: device)
            let target = min(
                max(displayZoom / multiplier, device.minAvailableVideoZoomFactor),
                device.maxAvailableVideoZoomFactor
            )
            do {
                try device.lockForConfiguration()
                device.cancelVideoZoomRamp()
                if animated {
                    let rate: Float
                    if case .automatic = source { rate = 3.8 } else { rate = 6 }
                    device.ramp(toVideoZoomFactor: target, withRate: rate)
                } else {
                    device.videoZoomFactor = target
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async { [weak self] in
                    self?.updateZoomSelection(target * multiplier)
                }
            } catch { }
        }
    }

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        guard let device = cameraDevice else { return }
        switch recognizer.state {
        case .began:
            suspendAutomaticZoom()
            device.cancelVideoZoomRamp()
            pinchStartZoom = device.videoZoomFactor
            showZoomWheel(current: currentDisplayZoom, schedulesHide: false)
        case .changed:
            cancelZoomWheelHide()
            let multiplier = displayZoomMultiplier(for: device)
            let target = min(
                max(pinchStartZoom * recognizer.scale, device.minAvailableVideoZoomFactor),
                device.maxAvailableVideoZoomFactor
            )
            setDisplayZoom(target * multiplier, animated: false)
        case .ended, .cancelled, .failed:
            resumeAutomaticZoomAfterManualChange()
            scheduleZoomWheelHide()
        default:
            break
        }
    }

    @objc private func handleCameraDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        flipCamera()
    }

    @objc private func handleFocusTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let point = recognizer.location(in: renderView)
        guard renderView.compositionFrame.contains(point) else { return }
        renderView.showFocusIndicator(at: point)
        UISelectionFeedbackGenerator().selectionChanged()
        let layerPoint = renderView.previewLayer.convert(point, from: renderView.layer)
        let focusPoint = renderView.previewLayer.captureDevicePointConverted(fromLayerPoint: layerPoint)
        sessionQueue.async { [weak self] in
            guard let device = self?.cameraDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = focusPoint
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = focusPoint
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                device.unlockForConfiguration()
            } catch { }
        }
    }

    @objc private func handleOverlayPeek(_ recognizer: UILongPressGestureRecognizer) {
        switch recognizer.state {
        case .began:
            renderView.setOverlayPeekActive(true)
        case .ended, .cancelled, .failed:
            renderView.setOverlayPeekActive(false)
        default:
            break
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    private func loadReferenceHuman(
        from image: UIImage,
        generation: Int,
        includesForegroundMask: Bool = true
    ) {
        referenceForegroundMaskRequested = includesForegroundMask
        let lockedSourceRect = targetLock?.referenceID == activeReferenceID
            ? targetLock?.sourceBoundingBox
            : nil
        let manualAngle = activeReferenceID.map {
            referenceStore.manualTargetFrames.angle(referenceID: $0, userID: shareSessionUserID)
        } ?? 0
        let lockedFrame = lockedSourceRect.flatMap {
            effectiveFrame(forSourceRect: $0, in: image, angle: manualAngle)
        }
        let isManualFrame = activeReferenceID.map {
            referenceStore.manualTargetFrames.frame(referenceID: $0, userID: shareSessionUserID) != nil
        } ?? false
        if lockedSourceRect != nil, lockedFrame == nil {
            // A saved/manual target that is outside the current crop must pause
            // instead of falling back to a different person.
            guard commitReferenceAnalysis(generation: generation) else { return }
            _ = commitReferenceHuman(nil, generation: generation)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isReferenceGenerationCurrent(generation) else { return }
                self.referenceFrames = []
                self.referenceAnalysisResult = ReferenceAnalysisResult(frames: [], primaryIndex: nil)
                self.renderView.setReferenceFrames([])
                self.renderView.setReferenceHuman(nil)
            }
            return
        }
        referenceQueue.async { [weak self] in
            guard let self, self.isReferenceGenerationCurrent(generation) else { return }
            let horizon = ReferenceHorizonDetector.detect(in: image)
            guard self.isReferenceGenerationCurrent(generation) else { return }
            self.visionStateLock.lock()
            if self.referenceAnalysisGeneration.accepts(generation) {
                self.referenceHorizonAngle = horizon
            }
            self.visionStateLock.unlock()
            DispatchQueue.main.async {
                guard self.isReferenceGenerationCurrent(generation) else { return }
                self.referencePersonPicker?.setHorizonAngle(horizon)
                self.renderView.setReferenceHorizonAngle(horizon)
            }
            // Candidates belong to the picker; the selected frame is independent.
            let frames = (try? self.referenceHumanDetector.detectReferenceFrames(in: image, horizonAngle: horizon)) ?? []
            guard self.commitReferenceAnalysis(generation: generation) else { return }

            let selectedIndex = lockedFrame.flatMap {
                ReferenceTargetSelectionPolicy.index(
                    for: CGPoint(x: $0.boundingBox.midX, y: $0.boundingBox.midY), in: frames
                )
            } ?? (lockedFrame == nil ? ReferenceTargetSelectionPolicy.primaryIndex(in: frames) : nil)
            guard let selectedFrame = lockedFrame ?? selectedIndex.map({ frames[$0] }) else {
                DispatchQueue.main.async {
                    guard self.isReferenceGenerationCurrent(generation) else { return }
                    self.referenceFrames = frames
                    self.referenceAnalysisResult = ReferenceAnalysisResult(frames: frames, primaryIndex: nil)
                    self.referencePersonPicker?.updateCandidates(frames, selectedIndex: nil)
                    self.renderView.setReferenceFrames(frames)
                    self.renderView.setReferenceHuman(nil)
                }
                return
            }
            let guidedFrame = lockedFrame != nil && !isManualFrame
                ? self.referenceHumanDetector.orientReferenceFrame(selectedFrame, in: image, horizonAngle: horizon)
                : selectedFrame
            let baseHuman = ReferenceHuman(
                frame: guidedFrame,
                foregroundMask: nil,
                foregroundMaskEdge: nil
            )
            guard self.commitReferenceHuman(baseHuman, generation: generation) else { return }
            DispatchQueue.main.async {
                guard self.isReferenceGenerationCurrent(generation) else { return }
                self.referenceFrames = frames
                self.referenceAnalysisResult = ReferenceAnalysisResult(frames: frames, primaryIndex: selectedIndex)
                self.referencePersonPicker?.updateCandidates(frames, selectedIndex: selectedIndex)
                self.renderView.setReferenceFrames(frames)
                self.renderView.setReferenceHuman(baseHuman)
            }

            guard includesForegroundMask, self.isReferenceGenerationCurrent(generation) else { return }
            guard let masks = try? self.referenceHumanDetector.generateForegroundMasks(
                in: image,
                matching: guidedFrame.boundingBox
            ) else { return }
            let completed = ReferenceHuman(
                frame: guidedFrame,
                foregroundMask: masks.fill,
                foregroundMaskEdge: masks.edge
            )
            guard self.commitReferenceHuman(completed, generation: generation) else { return }
            DispatchQueue.main.async {
                guard self.isReferenceGenerationCurrent(generation) else { return }
                self.renderView.setReferenceHuman(completed)
            }
        }
    }

    private func loadReferenceFaceBoxes(from image: UIImage, generation: Int) {
        referenceQueue.async { [weak self] in
            guard let self, self.isReferenceGenerationCurrent(generation) else { return }
            let faces = (try? self.referenceHumanDetector.detectReferenceFaceBoxes(in: image)) ?? []
            guard self.commitReferenceAnalysis(generation: generation) else { return }
            DispatchQueue.main.async {
                guard self.isReferenceGenerationCurrent(generation),
                      self.isFaceDetectionEnabled else { return }
                self.selfieReferenceFaceBoxes = faces
                self.renderView.setReferenceFaceBoxes(faces)
            }
        }
    }


    @objc private func referenceChanged() {
        // Saving another shot changes the library, not the active reference.
        // A missing image must still be applied when its asynchronous load finishes.
        guard !hasAppliedReference || lastAppliedReferenceItem != referenceStore.selected
                || currentReferenceImage == nil else { return }
        applySelectedReference()
    }

    private func applySelectedReference() {
        cancelCountdown()
        let item = referenceStore.selected
        let previousRevision = lastAppliedReferenceItem?.sourceTemplateRevision
        lastAppliedReferenceItem = item
        let facing = cameraFacingSnapshot()
        var settings = detectionSettingsSnapshot()
        let showsReferenceGuidance = !isSwitchingCamera
        let referenceChanged = !hasAppliedReference || activeReferenceID != item?.id || previousRevision != item?.sourceTemplateRevision
        if referenceChanged {
            updateDetectionSettings { $0.setManualGuidanceMode(.mask) }
            settings = detectionSettingsSnapshot()
            updateManualFramesButton()
            currentAspectOption = nil
            activeReferenceID = item?.id
            hasAppliedReference = true
            targetLock = nil
        }
        let originalImage = item.flatMap(referenceStore.image)
        if originalImage != nil { BehaviorAnalytics.shared.referenceLoaded(item) }
        else if item == nil { BehaviorAnalytics.shared.referenceLoaded(nil) }
        let outputAspectRatio = currentAspectOption?.resolvedAspectRatio()
            ?? PhotoFramingGeometry.referenceAspectRatio(
                imageSize: originalImage?.size
            )
        let selection: ReferenceCropSelection
        let effectiveImage: UIImage?
        if let item, let originalImage {
            selection = currentAspectOption.map {
                referenceStore.framing.selection(
                    referenceKey: item.imageLocation,
                    option: $0,
                    imageSize: originalImage.size,
                    outputAspectRatio: outputAspectRatio
                )
            } ?? ReferenceCropSelection()
            effectiveImage = ReferenceImageCropper.crop(
                originalImage,
                selection: selection
            )
        } else {
            selection = ReferenceCropSelection()
            effectiveImage = nil
        }
        currentOutputAspectRatio = outputAspectRatio
        currentReferenceFraming = selection
        currentReferenceSourceSize = originalImage?.size ?? .zero
        currentReferenceImage = effectiveImage
        if let item,
           let savedFrame = referenceStore.manualTargetFrames.frame(
               referenceID: item.id,
               userID: shareSessionUserID
           ) {
            targetLock = ReferenceTargetLock(
                referenceID: item.id,
                sourceAnchor: referenceStore.manualTargetFrames.anchor(
                    referenceID: item.id,
                    userID: shareSessionUserID
                ) ?? CGPoint(x: savedFrame.midX, y: savedFrame.midY),
                sourceBoundingBox: savedFrame
            )
        } else if let item, let remembered = referenceStore.personSelections.selection(
            referenceID: item.id, userID: shareSessionUserID, revision: item.sourceTemplateRevision
        ) {
            targetLock = ReferenceTargetLock(referenceID: item.id, sourceAnchor: remembered.anchor, sourceBoundingBox: remembered.rect)
        } else if referenceChanged {
            targetLock = nil
        } else if targetLock != nil,
                  effectiveReferencePoint(for: targetLock) == nil,
                  referenceStore.manualTargetFrames.frame(
                      referenceID: item?.id ?? "",
                      userID: shareSessionUserID
                  ) == nil {
            targetLock = nil
        }
        renderView.setOutputAspectRatio(outputAspectRatio)
        renderView.setReferenceGuidanceVisible(showsReferenceGuidance)
        renderView.setDetectionSettings(settings, facing: facing)
        rebuildAspectMenu()
        let mode = showsReferenceGuidance
            ? CameraModePolicy.effectiveAnalysisMode(
                selectedMode: targetLock != nil ? .humanBoxes : item?.analysisMode,
                facing: facing
            )
            : .noAnalysis
        let generation = beginReferenceGeneration(
            mode: mode,
            outputAspectRatio: outputAspectRatio
        )
        visionQueue.async { [weak self] in
            self?.alignmentState.reset()
            self?.liveHumanDetector.resetTracking()
        }
        refreshCameraRotation()
        renderView.resetAlignmentOverlay()
        renderView.setLiveFrame(nil)
        renderView.setLiveFrames([])
        renderView.setReferenceHorizonAngle(nil)
        referenceFrames = []
        referenceAnalysisResult = nil
        setSelfieReferenceFrames([])
        selfieReferenceFaceBoxes = []
        renderView.setReferenceFaceBoxes([])
        renderView.setReferenceHumans([])
        renderView.setReferenceFrames([])
        renderView.setReferenceHuman(nil)
        if settings.faceDetectionEnabled, let image = effectiveImage {
            loadReferenceFaceBoxes(from: image, generation: generation)
        }
        guard showsReferenceGuidance else {
            referenceButton.isHidden = true
            referenceButton.accessibilityValue = nil
            referenceThumbnailView.isHidden = true
            return
        }
        guard item != nil, let image = effectiveImage else {
            referenceButton.isHidden = true
            referenceButton.accessibilityValue = nil
            referenceThumbnailView.image = nil
            referenceThumbnailView.isHidden = true
            return
        }
        referenceButton.isHidden = false
        referenceButton.accessibilityValue = String(localized: "camera.reference_selected")
        referenceThumbnailView.image = image
        referenceThumbnailView.isHidden = false
        if mode == .humanBoxes {
            loadReferenceHuman(from: image, generation: generation, includesForegroundMask: settings.needsForegroundMask)
        }
    }

    private func selectAspectOption(_ option: PhotoAspectOption) {
        guard let item = referenceStore.selected,
              let originalImage = referenceStore.image(for: item)
        else {
            currentAspectOption = option
            applySelectedReference()
            return
        }
        presentReferenceCropEditor(
            item: item,
            image: originalImage,
            option: option
        )
    }

    private func presentReferenceCropEditor(
        item: ReferenceItem,
        image: UIImage,
        option: PhotoAspectOption
    ) {
        let aspectRatio = option.resolvedAspectRatio()
        let initialSelection = referenceStore.framing.selection(
            referenceKey: item.imageLocation,
            option: option,
            imageSize: image.size,
            outputAspectRatio: aspectRatio
        )
        let controller = ReferenceCropViewController(
            image: image,
            outputAspectRatio: aspectRatio,
            initialSelection: initialSelection
        )
        controller.onFramingCommit = { [weak self] selection in
            guard let self else { return }
            self.referenceStore.framing.setSelection(
                selection,
                referenceKey: item.imageLocation,
                option: option
            )
            self.currentAspectOption = option
            self.applySelectedReference()
        }
        controller.modalPresentationStyle = .fullScreen
        presentCameraOverlay(controller)
    }

    @objc private func openReferencePicker() {
        print("[FirstgramCapture] library opened canShare=\(canShareCapturedPhoto)")
        let picker = ReferencePickerViewController(
            store: referenceStore,
            opensLibrary: true,
            canShare: canShareCapturedPhoto,
            onSharePhoto: { [weak self] photo in
                guard let self, self.shareSessionUserID != nil else { return }
                self.onCapturedPhoto?(photo)
            }
        )
        presentCameraOverlay(picker)
    }

    @objc private func openReferencePreview() {
        guard let item = referenceStore.selected,
              let originalImage = referenceStore.image(for: item)
        else { return }
        let image = currentReferenceImage ?? originalImage
        let hasManualFrame = referenceStore.manualTargetFrames.frame(
            referenceID: item.id, userID: shareSessionUserID
        ) != nil || referenceStore.personSelections.selection(
            referenceID: item.id, userID: shareSessionUserID, revision: item.sourceTemplateRevision
        ) != nil
        if currentAnalysisMode == .humanBoxes {
            let selectedIndex = referenceAnalysisResult?.primaryIndex
            let picker = ReferencePersonPickerViewController(
                image: image,
                candidates: referenceFrames,
                faceBoxes: isFaceDetectionEnabled ? selfieReferenceFaceBoxes : [],
                selectedIndex: selectedIndex,
                horizonAngle: currentReferenceHorizonAngle(),
                onSave: item.isSaved ? nil : { [weak self] in
                    self?.referenceStore.toggleSaved(item)
                },
                onEdit: { [weak self] in
                    self?.dismissReferenceOverlayAndPresentFrameEditor()
                },
                onReset: hasManualFrame ? { [weak self] in
                    self?.dismissReferenceOverlayAndResetManualFrame()
                } : nil
            )
            picker.onTap = { [weak self, weak picker] point, candidateIndex in
                self?.handleReferencePersonTap(
                    point: point,
                    candidateIndex: candidateIndex,
                    picker: picker
                )
            }
            picker.modalPresentationStyle = .overFullScreen
            picker.modalTransitionStyle = .crossDissolve
            referencePersonPicker = picker
            presentCameraOverlay(picker)
            return
        }
        let controller = ReferencePreviewViewController(
            image: image,
            faceBoxes: isFaceDetectionEnabled ? selfieReferenceFaceBoxes : [],
            onSave: item.isSaved ? nil : { [weak self] in
                self?.referenceStore.toggleSaved(item)
            },
            onEdit: { [weak self] in
                self?.dismissReferenceOverlayAndPresentFrameEditor()
            },
            onReset: hasManualFrame ? { [weak self] in
                self?.dismissReferenceOverlayAndResetManualFrame()
            } : nil
        )
        controller.modalPresentationStyle = .overFullScreen
        controller.modalTransitionStyle = .crossDissolve
        presentCameraOverlay(controller)
    }

    private func dismissReferenceOverlayAndPresentFrameEditor() {
        let presentEditor: () -> Void = { [weak self] in
            guard let self else { return }
            self.presentReferenceFrameEditor()
        }
        if let overlay = presentedViewController {
            overlay.dismiss(animated: true, completion: presentEditor)
        } else {
            presentEditor()
        }
    }

    private func dismissReferenceOverlayAndResetManualFrame() {
        let reset: () -> Void = { [weak self] in
            guard let self else { return }
            self.resetManualReferenceFrame()
        }
        if let overlay = presentedViewController {
            overlay.dismiss(animated: true, completion: reset)
        } else {
            reset()
        }
    }

    private func presentReferenceFrameEditor() {
        guard let image = currentReferenceImage else { return }
        let initialFrame = currentReferenceFrameForEditing()
            ?? CGRect(x: 0.275, y: 0.14, width: 0.45, height: 0.72)
        let initialAngle = referenceStore.manualTargetFrames.angle(
            referenceID: activeReferenceID ?? "", userID: shareSessionUserID
        )
        let editor = ReferenceFrameEditorViewController(
            image: image,
            initialFrame: initialFrame,
            initialAngle: initialAngle,
            onCommit: { [weak self] frame, angle in
                self?.saveManualReferenceFrame(frame, angle: angle)
            }
        )
        editor.modalPresentationStyle = .fullScreen
        editor.modalTransitionStyle = .crossDissolve
        presentCameraOverlay(editor)
    }

    @objc private func openComparison() {
        guard let photo = latestComparisonPhoto else { return }
        let controller = PhotoComparisonViewController(
            referenceImage: latestComparisonReference,
            capturedImage: photo
        )
        controller.modalPresentationStyle = .overFullScreen
        controller.modalTransitionStyle = .crossDissolve
        presentCameraOverlay(controller)
    }

    private func requestCameraAccess() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.wantsCameraRunning else { return }
                    if granted {
                        self.configureSession()
                    } else {
                        self.showCameraPermissionMessage()
                    }
                }
            }
        case .denied, .restricted:
            showCameraPermissionMessage()
        @unknown default:
            showCameraPermissionMessage()
        }
    }

    private func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.isSessionConfigured {
                DispatchQueue.main.async { [weak self] in self?.startSessionIfActive() }
                return
            }
            self.captureSession.beginConfiguration()
            self.captureSession.sessionPreset = .photo

            guard let camera = Self.bestCamera(for: .rear),
                  let input = try? AVCaptureDeviceInput(device: camera),
                  self.captureSession.canAddInput(input) else {
                self.captureSession.commitConfiguration()
                DispatchQueue.main.async { [weak self] in
                    self?.updateCaptureControlAvailability()
                }
                return
            }
            self.captureSession.addInput(input)
            self.cameraDevice = camera
            self.cameraInput = input
            self.visionStateLock.lock()
            let resetsFacingToRear = self.cameraFacing != .rear
            self.cameraFacing = .rear
            self.visionStateLock.unlock()

            self.videoOutput.alwaysDiscardsLateVideoFrames = true
            self.videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            self.videoOutput.setSampleBufferDelegate(self, queue: self.visionQueue)
            if self.captureSession.canAddOutput(self.videoOutput) { self.captureSession.addOutput(self.videoOutput) }
            if self.captureSession.canAddOutput(self.photoOutput) { self.captureSession.addOutput(self.photoOutput) }

            self.configurePhotoQuality()
            if let device = self.cameraDevice { self.configureAutomaticCamera(device) }
            self.configureCaptureConnections(
                rotationAngle: HumanDetector.portraitVideoRotation
            )
            self.captureSession.commitConfiguration()
            self.isSessionConfigured = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if resetsFacingToRear {
                    self.applyCameraMode(.rear)
                }
                self.configureCameraRotation(for: camera)
                self.configureZoomStops(for: camera)
                self.startSessionIfActive()
            }
        }
    }

    private static func bestCamera(for facing: CameraFacing) -> AVCaptureDevice? {
        let position: AVCaptureDevice.Position = facing == .rear ? .back : .front
        let types: [AVCaptureDevice.DeviceType] = facing == .rear
            ? [
                .builtInTripleCamera,
                .builtInDualWideCamera,
                .builtInDualCamera,
                .builtInWideAngleCamera
            ]
            : [
                .builtInWideAngleCamera,
                .builtInTrueDepthCamera
            ]
        for type in types {
            if let device = AVCaptureDevice.default(type, for: .video, position: position) {
                return device
            }
        }
        return nil
    }

    private func configureAutomaticCamera(_ device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
            device.unlockForConfiguration()
        } catch { }
    }

    private func configurePhotoQuality() {
        guard let cameraDevice,
              let dimensions = cameraDevice.activeFormat.supportedMaxPhotoDimensions.max(by: {
                  Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
              }) else { return }
        photoOutput.maxPhotoDimensions = dimensions
        photoOutput.maxPhotoQualityPrioritization = .quality
    }

    private func configureCaptureConnections(rotationAngle: CGFloat) {
        videoBuffersArePortraitRotated = false
        for output in [videoOutput as AVCaptureOutput, photoOutput as AVCaptureOutput] {
            guard let connection = output.connection(with: .video) else { continue }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                // Vision uses sensor coordinates; only preview and saved selfies are mirrored.
                connection.isVideoMirrored = output === photoOutput && cameraInput?.device.position == .front
            }
            if connection.isVideoRotationAngleSupported(rotationAngle) {
                connection.videoRotationAngle = rotationAngle
                if output === videoOutput { videoBuffersArePortraitRotated = true }
            }
        }
    }

    private func configureCameraRotation(for camera: AVCaptureDevice) {
        previewRotationObservation?.invalidate()
        captureRotationObservation?.invalidate()

        let coordinator = AVCaptureDevice.RotationCoordinator(
            device: camera,
            previewLayer: renderView.previewLayer
        )
        cameraRotationCoordinator = coordinator
        refreshCameraRotation()

        previewRotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.new]
        ) { [weak self] coordinator, _ in
            guard let self else { return }
            self.renderView.setPreviewRotationAngle(
                self.guidanceCaptureAngle(coordinator.videoRotationAngleForHorizonLevelPreview)
            )
        }
        captureRotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelCapture,
            options: [.new]
        ) { [weak self] coordinator, _ in
            self?.applyCaptureRotation(
                coordinator.videoRotationAngleForHorizonLevelCapture
            )
        }
    }

    private func refreshCameraRotation() {
        guard let coordinator = cameraRotationCoordinator else {
            renderView.updatePreviewOrientation()
            return
        }
        renderView.setPreviewRotationAngle(
            guidanceCaptureAngle(coordinator.videoRotationAngleForHorizonLevelPreview)
        )
        applyCaptureRotation(
            coordinator.videoRotationAngleForHorizonLevelCapture
        )
    }

    private func applyCaptureRotation(_ angle: CGFloat) {
        let angle = guidanceCaptureAngle(angle)
        sessionQueue.async { [weak self] in
            self?.configureCaptureConnections(rotationAngle: angle)
        }
    }

    @objc private func flipCamera() {
        guard cameraControlState.allowsCameraFlip else { return }
        cancelCountdown()
        let previousFacing = cameraFacingSnapshot()
        let targetFacing = previousFacing.toggled
        isSwitchingCamera = true
        invalidateReferenceAnalysisForCameraSwitch()
        endVisionSession()
        renderView.setReferenceGuidanceVisible(false)
        comparisonButton.isHidden = true
        updateCaptureControlAvailability()

        sessionQueue.async { [weak self] in
            guard let self,
                  let currentInput = self.cameraInput,
                  let camera = Self.bestCamera(for: targetFacing),
                  let nextInput = try? AVCaptureDeviceInput(device: camera)
            else {
                DispatchQueue.main.async { [weak self] in
                    self?.finishCameraFlip()
                }
                return
            }

            currentInput.device.cancelVideoZoomRamp()
            self.captureSession.beginConfiguration()
            self.captureSession.removeInput(currentInput)
            let succeeded: Bool
            let hasUsableInput: Bool
            if self.captureSession.canAddInput(nextInput) {
                self.captureSession.addInput(nextInput)
                self.cameraInput = nextInput
                self.cameraDevice = camera
                succeeded = true
                hasUsableInput = true
            } else {
                if self.captureSession.canAddInput(currentInput) {
                    self.captureSession.addInput(currentInput)
                    hasUsableInput = true
                } else {
                    self.cameraInput = nil
                    self.cameraDevice = nil
                    self.isSessionConfigured = false
                    hasUsableInput = false
                }
                succeeded = false
            }
            if hasUsableInput {
                self.configurePhotoQuality()
            if let device = self.cameraDevice { self.configureAutomaticCamera(device) }
                self.configureCaptureConnections(
                    rotationAngle: HumanDetector.portraitVideoRotation
                )
            } else {
                self.videoBuffersArePortraitRotated = false
            }
            self.captureSession.commitConfiguration()

            if succeeded {
                self.visionStateLock.lock()
                self.cameraFacing = targetFacing
                self.visionStateLock.unlock()
            }
            DispatchQueue.main.async { [weak self] in
                self?.finishCameraFlip()
            }
        }
    }

    private func finishCameraFlip() {
        isSwitchingCamera = false
        let facing = cameraFacingSnapshot()
        if let cameraDevice {
            configureCameraRotation(for: cameraDevice)
            configureZoomStops(for: cameraDevice)
        } else {
            renderView.updatePreviewOrientation()
        }
        applyCameraMode(facing)
        updateCaptureControlAvailability()
        onAIAlignmentChanged?(wantsCameraRunning && detectionSettingsSnapshot().aiZoomEnabled)
    }

    private func cameraFacingSnapshot() -> CameraFacing {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        return cameraFacing
    }

    private func applyCameraMode(_ facing: CameraFacing) {
        if wantsCameraRunning {
            beginVisionSession()
        } else {
            endVisionSession()
        }
        lastAutomaticZoomAt = 0
        updateAIAlignmentButton()
        updateManualFramesButton()
        updateFaceDetectionButton()
        applySelectedReference()
        updateComparisonVisibility(for: facing)
    }

    private func startSessionIfActive() {
        guard wantsCameraRunning else { return }
        sessionQueue.async { [weak self] in
            guard let self, self.isSessionConfigured else { return }
            if !self.captureSession.isRunning {
                if let device = self.cameraDevice { self.configureAutomaticCamera(device) }
                self.captureSession.startRunning()
            }
            DispatchQueue.main.async { [weak self] in
                self?.updateCaptureControlAvailability()
            }
        }
    }

    private func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
            DispatchQueue.main.async { [weak self] in
                self?.updateCaptureControlAvailability()
            }
        }
    }

    private func guidanceCaptureAngle(_ systemAngle: CGFloat) -> CGFloat {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        return cameraFacing == .rear && currentAnalysisMode == .humanBoxes && activeReferenceID != nil
            ? HumanDetector.portraitVideoRotation : systemAngle
    }

    private func currentHorizonIsAligned(at time: CFTimeInterval) -> Bool {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        guard visionIsActive, currentAnalysisMode == .humanBoxes else { return false }
        if cameraFacing == .front { return true }
        guard time - liveHorizonUpdatedAt <= 0.3 else { return false }
        return horizonAlignmentGate.isAligned
    }

    private func currentReferenceHorizonAngle() -> CGFloat? {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        return referenceHorizonAngle
    }

    private func startHorizonMotion() {
        horizonMotion.stopDeviceMotionUpdates()
        visionStateLock.lock()
        liveHorizonAngle = nil
        liveHorizonUpdatedAt = 0
        horizonRollFilter = PhoneRollFilter()
        horizonAlignmentGate = HorizonAlignmentGate()
        visionStateLock.unlock()
        renderView.setLiveHorizonAngle(nil)
        guard cameraFacingSnapshot() == .rear, horizonMotion.isDeviceMotionAvailable else { return }
        horizonMotion.deviceMotionUpdateInterval = 1.0 / 30.0
        horizonMotion.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self else { return }
            let now = CACurrentMediaTime()
            let angle = motion.flatMap {
                ReferenceHorizonPolicy.liveAngle(gravityX: $0.gravity.x, gravityY: $0.gravity.y)
            }
            self.visionStateLock.lock()
            guard self.visionIsActive, self.cameraFacing == .rear else {
                self.visionStateLock.unlock()
                return
            }
            if let angle {
                self.liveHorizonAngle = self.horizonRollFilter.consume(angle, at: now)
                self.liveHorizonUpdatedAt = now
            }
            let displayAngle = self.liveHorizonAngle
            let residual = angle != nil && self.referenceHuman != nil && self.lastPresentedLiveFrame != nil
                ? ReferenceHorizonPolicy.guideAlignmentResidual(reference: self.referenceHorizonAngle, phoneRoll: displayAngle)
                : nil
            let didAlign = self.horizonAlignmentGate.consume(residual, at: now)
            let isAligned = self.horizonAlignmentGate.isAligned
            self.visionStateLock.unlock()
            self.renderView.setLiveHorizonAngle(displayAngle)
            if didAlign {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                self.renderView.flashAlignmentGuides()
            }
            if !isAligned {
                self.renderView.updateAlignmentOverlay(
                    phase: .acquiring, score: nil, alignmentAvailable: false, at: now
                )
            }
        }
    }

    deinit {
        horizonMotion.stopDeviceMotionUpdates()
    }

    private func beginVisionSession() {
        startHorizonMotion()
        visionStateLock.lock()
        frameGeneration += 1
        visionIsActive = true
        automaticZoomCommandGeneration &+= 1
        pendingLiveTargetPoint = nil
        pendingLiveTargetGeneration = 0
        visionStateLock.unlock()
        frameCounter = 0
        lastAutomaticZoomAt = 0
        lastPresentedLiveFrame = nil
        renderView.setLiveFrame(nil)
        renderView.setReferenceGuidanceVisible(true)
        renderView.setDetectionSettings(detectionSettingsSnapshot(), facing: cameraFacingSnapshot())
        renderView.setSelfieAlignedIndices([])
        renderView.resetAlignmentOverlay()
        visionQueue.async { [weak self] in
            self?.alignmentState.reset()
            self?.liveHumanDetector.resetTracking()
        }
    }

    private func endVisionSession() {
        horizonMotion.stopDeviceMotionUpdates()
        renderView.setLiveHorizonAngle(nil)
        renderView.setReferenceHorizonAngle(nil)
        cancelCountdown()
        visionStateLock.lock()
        frameGeneration += 1
        visionIsActive = false
        liveHorizonAngle = nil
        liveHorizonUpdatedAt = 0
        automaticZoomCommandGeneration &+= 1
        pendingLiveTargetPoint = nil
        pendingLiveTargetGeneration = 0
        visionStateLock.unlock()
        renderView.setLiveFrame(nil)
        renderView.setLiveFrames([])
        lastPresentedLiveFrame = nil
        renderView.resetAlignmentOverlay()
    }

    private func activeFrameContext() -> (
        generation: Int,
        analysisMode: ReferenceAnalysisMode,
        outputAspectRatio: CGFloat,
        renderSize: CGSize,
        aiZoomEnabled: Bool,
        boxDetectionEnabled: Bool,
        cameraFacing: CameraFacing
    )? {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        return visionIsActive
            ? (
                frameGeneration,
                currentAnalysisMode,
                currentOutputAspectRatio,
                currentRenderSize,
                detectionSettingsWhileLocked.aiZoomEnabled,
                detectionSettingsWhileLocked.boxDetectionEnabled,
                cameraFacing
            )
            : nil
    }

    private func isFrameGenerationCurrent(_ generation: Int) -> Bool {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        return visionIsActive && frameGeneration == generation
    }

    private func beginReferenceGeneration(
        mode: ReferenceAnalysisMode,
        outputAspectRatio: CGFloat
    ) -> Int {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        let generation = referenceAnalysisGeneration.advance()
        // Invalidate a camera result that began under the previous reference mode.
        frameGeneration += 1
        automaticZoomCommandGeneration &+= 1
        referenceHuman = nil
        referenceHorizonAngle = nil
        currentAnalysisMode = mode
        horizonAlignmentGate = HorizonAlignmentGate()
        manualZoomOverride = false
        currentOutputAspectRatio = outputAspectRatio
        return generation
    }

    private func invalidateReferenceAnalysisForCameraSwitch() {
        cancelCountdown()
        visionStateLock.lock()
        _ = referenceAnalysisGeneration.advance()
        automaticZoomCommandGeneration &+= 1
        referenceHuman = nil
        referenceHorizonAngle = nil
        currentAnalysisMode = .noAnalysis
        visionStateLock.unlock()

        renderView.setReferenceHorizonAngle(nil)
        referenceFrames = []
        referenceAnalysisResult = nil
        setSelfieReferenceFrames([])
        selfieReferenceFaceBoxes = []
        renderView.setReferenceFrames([])
        renderView.setReferenceHumans([])
        renderView.setReferenceFaceBoxes([])
        renderView.setReferenceHuman(nil)
        renderView.setLiveFrame(nil)
        renderView.setLiveFrames([])
        renderView.resetAlignmentOverlay()
    }

    private func commitReferenceHuman(_ human: ReferenceHuman?, generation: Int) -> Bool {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        guard referenceAnalysisGeneration.accepts(generation) else { return false }
        referenceHuman = human
        return true
    }

    private func isReferenceGenerationCurrent(_ generation: Int) -> Bool {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        return referenceAnalysisGeneration.accepts(generation)
    }

    private func commitReferenceAnalysis(generation: Int) -> Bool {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        return referenceAnalysisGeneration.accepts(generation)
    }

    private func effectiveReferencePoint(for lock: ReferenceTargetLock?) -> CGPoint? {
        guard let lock,
              lock.referenceID == activeReferenceID,
              currentReferenceSourceSize.width > 0,
              currentReferenceSourceSize.height > 0
        else { return nil }
        return PhotoFramingGeometry.effectivePoint(
            fromSourcePoint: lock.sourceAnchor,
            framing: currentReferenceFraming,
            imageSize: currentReferenceSourceSize
        )
    }

    private func sourceFrame(for frame: HumanFrame) -> (rect: CGRect, angle: CGFloat) {
        let effectiveCorners = frame.orientedCorners ?? [
            CGPoint(x: frame.boundingBox.minX, y: frame.boundingBox.minY),
            CGPoint(x: frame.boundingBox.maxX, y: frame.boundingBox.minY),
            CGPoint(x: frame.boundingBox.maxX, y: frame.boundingBox.maxY),
            CGPoint(x: frame.boundingBox.minX, y: frame.boundingBox.maxY)
        ]
        let sourceCorners = effectiveCorners.map {
            PhotoFramingGeometry.sourcePoint(
                fromEffectivePoint: $0,
                framing: currentReferenceFraming,
                imageSize: currentReferenceSourceSize
            )
        }
        let minX = sourceCorners.map(\.x).min() ?? 0
        let maxX = sourceCorners.map(\.x).max() ?? 0
        let minY = sourceCorners.map(\.y).min() ?? 0
        let maxY = sourceCorners.map(\.y).max() ?? 0
        let rect = PhotoFramingGeometry.clampedCropRect(CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
        let leading = sourceCorners.first ?? .zero
        let trailing = sourceCorners.count > 1 ? sourceCorners[1] : leading
        let dx = (trailing.x - leading.x) * currentReferenceSourceSize.width
        let dy = (trailing.y - leading.y) * currentReferenceSourceSize.height
        return (rect, atan2(dy, dx) * 180 / .pi)
    }

    private func sourceRect(for frame: HumanFrame) -> CGRect {
        sourceFrame(for: frame).rect
    }

    private func effectiveFrame(forSourceRect sourceRect: CGRect, in image: UIImage, angle: CGFloat = 0) -> HumanFrame? {
        guard sourceRect.width > 0, sourceRect.height > 0,
              let boundingBox = PhotoFramingGeometry.effectiveRect(
                fromSourceRect: sourceRect,
                framing: currentReferenceFraming,
                imageSize: currentReferenceSourceSize,
                orientationAngle: angle
              ) else { return nil }
        let effectiveAngle = angle + currentReferenceFraming.angle
        return HumanFrame(
            boundingBox: boundingBox,
            imageSize: image.size,
            framingMode: .upperBody,
            confidence: 1,
            orientedCorners: effectiveAngle == 0 ? nil : PhotoFramingGeometry.rotatedCorners(
                for: boundingBox, angle: effectiveAngle * .pi / 180, imageSize: image.size
            )
        )
    }

    private func currentReferenceFrameForEditing() -> CGRect? {
        guard let image = currentReferenceImage else { return nil }
        if let lock = targetLock,
           lock.referenceID == activeReferenceID,
           let frame = effectiveFrame(
               forSourceRect: lock.sourceBoundingBox, in: image,
               angle: referenceStore.manualTargetFrames.angle(referenceID: lock.referenceID, userID: shareSessionUserID)
           ) {
            return frame.boundingBox
        }
        if let frame = currentReferenceHuman()?.frame {
            return frame.boundingBox
        }
        return selfieReferenceFrames.first?.boundingBox ?? referenceFrames.first?.boundingBox
    }

    private func saveManualReferenceFrame(_ effectiveRect: CGRect, angle: CGFloat) {
        guard let item = referenceStore.selected,
              let image = currentReferenceImage else { return }
        updateDetectionSettings { $0.setBoxDetectionEnabled(true) }
        updateManualFramesButton()
        let normalizedRect = PhotoFramingGeometry.fittingRotatedFrame(
            effectiveRect, angle: angle, imageSize: image.size
        )
        let frame = HumanFrame(
            boundingBox: normalizedRect,
            imageSize: image.size,
            framingMode: .upperBody,
            confidence: 1,
            orientedCorners: angle == 0 ? nil : PhotoFramingGeometry.rotatedCorners(
                for: normalizedRect, angle: angle * .pi / 180, imageSize: image.size
            )
        )
        let sourceFrame = sourceFrame(for: frame)
        let sourceBoundingBox = sourceFrame.rect
        let sourceAnchor = PhotoFramingGeometry.sourcePoint(
            fromEffectivePoint: CGPoint(x: normalizedRect.midX, y: normalizedRect.midY),
            framing: currentReferenceFraming,
            imageSize: currentReferenceSourceSize
        )
        referenceStore.manualTargetFrames.setFrame(
            sourceBoundingBox,
            referenceID: item.id,
            userID: shareSessionUserID,
            angle: sourceFrame.angle,
            anchor: sourceAnchor
        )
        targetLock = ReferenceTargetLock(
            referenceID: item.id,
            sourceAnchor: sourceAnchor,
            sourceBoundingBox: sourceBoundingBox
        )
        applySelectedReference()
    }

    private func resetManualReferenceFrame() {
        guard let item = referenceStore.selected else { return }
        referenceStore.manualTargetFrames.clearFrame(
            referenceID: item.id,
            userID: shareSessionUserID
        )
        referenceStore.personSelections.clear(referenceID: item.id, userID: shareSessionUserID)
        targetLock = nil
        applySelectedReference()
    }

    private func handleReferencePersonTap(
        point: CGPoint,
        candidateIndex: Int?,
        picker: ReferencePersonPickerViewController?
    ) {
        guard currentAnalysisMode == .humanBoxes else { return }
        if let candidateIndex,
           referenceFrames.indices.contains(candidateIndex) {
            selectReferenceFrame(referenceFrames[candidateIndex], picker: picker)
            return
        }
        guard let image = currentReferenceImage else { return }
        let requestedReferenceID = activeReferenceID
        visionStateLock.lock()
        let requestedGeneration = referenceAnalysisGeneration.current
        visionStateLock.unlock()
        picker?.showProcessing()
        referenceQueue.async { [weak self, weak picker] in
            guard let self else { return }
            let frame = try? self.referenceHumanDetector.detectReferenceFrame(near: point, in: image)
            DispatchQueue.main.async {
                guard let picker,
                      self.presentedViewController === picker,
                      self.activeReferenceID == requestedReferenceID,
                      self.isReferenceGenerationCurrent(requestedGeneration) else { return }
                guard let frame = frame ?? nil else {
                    picker.showDetectionFailure()
                    return
                }
                self.selectReferenceFrame(frame, picker: picker)
            }
        }
    }

    private func selectReferenceFrame(
        _ frame: HumanFrame,
        picker: ReferencePersonPickerViewController?
    ) {
        guard let referenceID = activeReferenceID else { return }
        let sourceFrame = sourceFrame(for: frame)
        let sourceBoundingBox = sourceFrame.rect
        let frameCenter = frame.orientedCorners.map { corners in
            CGPoint(x: corners.map(\.x).reduce(0, +) / CGFloat(corners.count),
                    y: corners.map(\.y).reduce(0, +) / CGFloat(corners.count))
        } ?? CGPoint(x: frame.boundingBox.midX, y: frame.boundingBox.midY)
        let sourceAnchor = PhotoFramingGeometry.sourcePoint(
            fromEffectivePoint: frameCenter,
            framing: currentReferenceFraming,
            imageSize: currentReferenceSourceSize
        )
        if referenceStore.manualTargetFrames.frame(referenceID: referenceID, userID: shareSessionUserID) != nil {
            referenceStore.manualTargetFrames.setFrame(
                sourceBoundingBox,
                referenceID: referenceID,
                userID: shareSessionUserID,
                angle: sourceFrame.angle,
                anchor: sourceAnchor
            )
        }
        referenceStore.personSelections.set(
            rect: sourceBoundingBox, anchor: sourceAnchor, referenceID: referenceID,
            userID: shareSessionUserID, revision: referenceStore.selected?.sourceTemplateRevision
        )
        targetLock = ReferenceTargetLock(
            referenceID: referenceID,
            sourceAnchor: sourceAnchor,
            sourceBoundingBox: sourceBoundingBox
        )
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        renderView.setReferenceHorizonAngle(nil)
        let generation = beginReferenceGeneration(
            mode: currentAnalysisMode,
            outputAspectRatio: currentOutputAspectRatio
        )
        renderView.setReferenceHuman(nil)
        renderView.resetAlignmentOverlay()
        visionQueue.async { [weak self] in
            self?.alignmentState.reset()
        }
        guard let image = currentReferenceImage else { return }
        loadReferenceHuman(from: image, generation: generation, includesForegroundMask: detectionSettingsSnapshot().needsForegroundMask)
        picker?.finishSelection()
    }

    private func currentReferenceHuman() -> ReferenceHuman? {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        return referenceHuman
    }

    private func suspendAutomaticZoom() {
        visionStateLock.lock()
        manualZoomOverride = true
        automaticZoomCommandGeneration &+= 1
        visionStateLock.unlock()
        visionQueue.async { [weak self] in
            self?.alignmentState.resetZoom()
            self?.selfieZoomState.resetZoom()
        }
    }

    private func resumeAutomaticZoomAfterManualChange() {
        visionStateLock.lock()
        manualZoomOverride = false
        automaticZoomCommandGeneration &+= 1
        pendingLiveTargetPoint = nil
        pendingLiveTargetGeneration = 0
        visionStateLock.unlock()
        visionQueue.async { [weak self] in
            self?.alignmentState.resetZoom()
            self?.selfieZoomState.resetZoom()
        }
    }

    private func automaticZoomIsAllowed(at time: CFTimeInterval) -> Bool {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        guard visionIsActive, !manualZoomOverride, !automaticZoomCaptureSuspended,
              CameraModePolicy.runsFeatureExtraction(
                facing: cameraFacing,
                analysisMode: currentAnalysisMode,
                boxDetectionEnabled: detectionSettingsWhileLocked.boxDetectionEnabled,
                aiZoomEnabled: detectionSettingsWhileLocked.aiZoomEnabled
              ) else { return false }
        return detectionSettingsWhileLocked.aiZoomEnabled
    }

    private func automaticZoomGeneration() -> Int? {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        guard !manualZoomOverride else { return nil }
        return automaticZoomCommandGeneration
    }

    private func consumePendingLiveTargetPoint(for generation: Int) -> CGPoint? {
        visionStateLock.lock()
        defer { visionStateLock.unlock() }
        guard pendingLiveTargetGeneration == generation else { return nil }
        let point = pendingLiveTargetPoint
        pendingLiveTargetPoint = nil
        pendingLiveTargetGeneration = 0
        return point
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let context = activeFrameContext(), context.aiZoomEnabled,
              CameraModePolicy.runsFeatureExtraction(
                facing: context.cameraFacing,
                analysisMode: context.analysisMode,
                boxDetectionEnabled: context.boxDetectionEnabled,
                aiZoomEnabled: context.aiZoomEnabled
              ) else { return }
        let generation = context.generation
        frameCounter += 1
        guard frameCounter.isMultiple(of: 3), !isProcessingFrame else { return }
        isProcessingFrame = true
        defer { isProcessingFrame = false }
        let now = CACurrentMediaTime()
        let reference = currentReferenceHuman()
        let targetPoint = consumePendingLiveTargetPoint(for: generation)
        guard let liveFrame = try? liveHumanDetector.detect(
            in: sampleBuffer,
            bufferIsPortraitRotated: videoBuffersArePortraitRotated,
            mode: .upperBody,
            targetPoint: targetPoint,
            mirrored: context.cameraFacing == .front
        ) else {
            let alignmentAvailable = reference != nil
            let previousPhase = alignmentState.phase
            let correction = alignmentState.missingHuman(at: now)
            let phase = alignmentState.phase
            updateUI(
                liveFrame: nil,
                correction: correction,
                phase: phase,
                score: nil,
                alignmentAvailable: alignmentAvailable,
                didEnterAligned: AlignmentStateMachine.Phase.didEnterAligned(from: previousPhase, to: phase),
                at: now,
                generation: generation
            )
            return
        }
        guard let reference else {
            updateUI(
                liveFrame: liveFrame,
                correction: AlignmentCorrection(zoomMultiplier: 1),
                phase: alignmentState.phase,
                score: nil,
                alignmentAvailable: false,
                didEnterAligned: false,
                at: now,
                generation: generation
            )
            return
        }
        let renderBounds = CGRect(origin: .zero, size: context.renderSize)
        let compositionFrame = PhotoFramingGeometry.outputFrame(
            in: renderBounds,
            aspectRatio: context.outputAspectRatio
        )
        let liveBoxInPreview = HumanCoordinateMapper.aspectFillRect(
            liveFrame.boundingBox,
            imageSize: liveFrame.imageSize,
            viewport: compositionFrame
        )
        let mappedLiveBox = PhotoFramingGeometry.normalizedRect(
            liveBoxInPreview,
            relativeTo: compositionFrame
        )
        let referenceViewport = CGRect(origin: .zero, size: compositionFrame.size)
        let mappedReferenceBox = PhotoFramingGeometry.normalizedRect(
            HumanCoordinateMapper.aspectFillGuideRect(reference.frame, viewport: referenceViewport),
            relativeTo: referenceViewport
        )
        guard let result = HumanBoxAlignment.compare(live: mappedLiveBox, reference: mappedReferenceBox) else {
            let previousPhase = alignmentState.phase
            let correction = alignmentState.missingHuman(at: now)
            let phase = alignmentState.phase
            updateUI(
                liveFrame: liveFrame,
                correction: correction,
                phase: phase,
                score: nil,
                alignmentAvailable: true,
                didEnterAligned: AlignmentStateMachine.Phase.didEnterAligned(from: previousPhase, to: phase),
                at: now,
                generation: generation
            )
            return
        }
        let previousPhase = alignmentState.phase
        let correction = alignmentState.consume(
            result: result,
            at: now,
            allowsZoom: automaticZoomIsAllowed(at: now),
            angleIsAligned: currentHorizonIsAligned(at: now)
        )
        let phase = alignmentState.phase
        updateUI(
            liveFrame: liveFrame,
            correction: correction,
            phase: phase,
            score: result.score,
            alignmentAvailable: true,
            didEnterAligned: AlignmentStateMachine.Phase.didEnterAligned(from: previousPhase, to: phase),
            at: now,
            generation: generation
        )
    }


    private func updateUI(
        liveFrame: HumanFrame?,
        correction: AlignmentCorrection,
        phase: AlignmentStateMachine.Phase,
        score: Double?,
        alignmentAvailable: Bool,
        didEnterAligned: Bool,
        at time: CFTimeInterval,
        generation: Int
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.cameraSelectionOverlay == nil,
                  self.isFrameGenerationCurrent(generation), self.detectionSettingsSnapshot().aiZoomEnabled else { return }
            // No algorithmic preview rotation: the user levels the phone.
            self.lastPresentedLiveFrame = liveFrame
            self.renderView.setLiveFrame(liveFrame)
            let angleIsAligned = self.currentHorizonIsAligned(at: CACurrentMediaTime())
            self.renderView.setReferenceHorizonAngle(self.currentReferenceHorizonAngle())
            self.renderView.updateAlignmentOverlay(
                phase: angleIsAligned ? phase : .acquiring,
                score: score,
                alignmentAvailable: alignmentAvailable,
                at: time
            )
            self.applyAutomaticZoom(ratio: correction.measuredScaleRatio, at: time)
        }
    }

    private func applyAutomaticZoom(ratio: CGFloat?, at time: CFTimeInterval) {
        guard cameraControlState.allowsCapture,
              automaticZoomIsAllowed(at: time),
              CACurrentMediaTime() - time < 0.3,
              let generation = automaticZoomGeneration() else { return }
        guard let target = stableAutomaticZoom.target(
            current: currentDisplayZoom,
            ratio: ratio, at: time, generation: generation,
            minimum: minimumDisplayZoom,
            maximum: maximumDisplayZoom
        ) else { return }
        lastAutomaticZoomAt = time
        setDisplayZoom(target, animated: true, source: .automatic(generation: generation))
    }

    @objc private func capturePhoto() {
        print("[FirstgramCapture] shutter tapped configured=\(isSessionConfigured) running=\(captureSession.isRunning) capturing=\(isCapturingPhoto)")
        guard wantsCameraRunning, isSessionConfigured, captureSession.isRunning else {
            showCameraUnavailableMessage()
            return
        }
        guard cameraControlState.allowsCapture else { return }
        if countdownWorkItem != nil {
            cancelCountdown()
            return
        }
        if cameraFacingSnapshot() == .front, selfieCountdownDuration != .off {
            startCountdown()
            return
        }
        performCapturePhoto()
    }

    private func startCountdown() {
        cancelCountdown()
        let duration = selfieCountdownDuration.seconds
        guard duration > 0 else { return }
        countdownGeneration &+= 1
        advanceCountdown(remaining: duration, generation: countdownGeneration)
    }

    private func advanceCountdown(remaining: Int, generation: Int) {
        guard countdownGeneration == generation else { return }
        guard cameraControlState.allowsCapture else {
            cancelCountdown()
            return
        }
        if remaining <= 0 {
            countdownWorkItem = nil
            countdownLabel.alpha = 0
            countdownLabel.text = nil
            updateCaptureControlAvailability()
            performCapturePhoto()
            return
        }
        countdownLabel.text = "\(remaining)"
        countdownLabel.alpha = 1
        // Each work item advances a captured tick, never performs the mutable
        // countdownWorkItem (which would now refer to the work item itself).
        let next = DispatchWorkItem { [weak self] in
            self?.advanceCountdown(remaining: remaining - 1, generation: generation)
        }
        countdownWorkItem = next
        updateCaptureControlAvailability()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: next)
    }

    private func cancelCountdown() {
        countdownGeneration &+= 1
        countdownWorkItem?.cancel()
        countdownWorkItem = nil
        countdownLabel.layer.removeAllAnimations()
        countdownLabel.alpha = 0
        countdownLabel.text = nil
        if isViewLoaded { updateCaptureControlAvailability() }
    }

    private func performCapturePhoto() {
        setCaptureInProgress(true)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        showCaptureFlash()
        let captureUsesReferenceGuidance = cameraFacingSnapshot().showsReferenceGuidance
        let capturedReferenceImage = captureUsesReferenceGuidance
            ? currentReferenceImage
            : nil
        let captureDate = Date()
        let captureSessionUserID = shareSessionUserID
        let captureGeneration = privateCaptureGeneration
        let locationResolutionTask = Task { @MainActor [captureLocationProvider] in
            await captureLocationProvider.resolveLocation(at: captureDate)
        }
        let captureBackgroundTask = CameraCaptureBackgroundTask()
        captureBackgroundTask.begin {
            locationResolutionTask.cancel()
        }
        let captureAspectRatio = currentOutputAspectRatio
        // Capture settings are configured on sessionQueue with the current camera.
        let behaviorReference = BehaviorAnalytics.shared.captureContext()
        let processor = PhotoCaptureProcessor(outputAspectRatio: captureAspectRatio) { [weak self] resource in
            guard let self else {
                locationResolutionTask.cancel()
                captureBackgroundTask.end()
                return
            }
            guard self.privateCaptureGeneration == captureGeneration else {
                locationResolutionTask.cancel()
                captureBackgroundTask.end()
                return
            }
            print("[FirstgramCapture] processor completion image=\(resource != nil)")
            self.photoProcessor = nil
            guard let resource else {
                self.setCaptureInProgress(false)
                locationResolutionTask.cancel()
                captureBackgroundTask.end()
                self.showSaveStatus(
                    String(localized: "camera.capture_failed"),
                    color: CameraRenderView.brandPink
                )
                return
            }
            BehaviorAnalytics.shared.captured(reference: behaviorReference)
            let image = resource.image
            let referenceItem: ReferenceItem? = nil
            let photo = PendingPhotoSave(
                sequence: self.nextCaptureSequence,
                image: image,
                libraryData: resource.data,
                referenceItem: referenceItem,
                sessionUserID: captureSessionUserID,
                locationResolutionTask: locationResolutionTask,
                backgroundTask: captureBackgroundTask
            )
            self.nextCaptureSequence += 1
            photo.referencePreparation = Task { @MainActor [weak self, weak photo] in
                guard let self, let photo, self.privateCaptureGeneration == captureGeneration else { return nil }
                guard let prepared = try? await self.referenceStore.makeInMemoryReference(image, originalSource: { [data = resource.data] in
                    await Task.detached(priority: .userInitiated) { UIImage(data: data) }.value
                }),
                      self.privateCaptureGeneration == captureGeneration else { return nil }
                photo.referenceItem = prepared
                if let identifier = photo.photoAssetLocalIdentifier {
                    self.referenceStore.updatePhotoAssetIdentifier(identifier, for: prepared.id)
                }
                return prepared
            }
            if captureUsesReferenceGuidance {
                self.latestComparisonPhoto = image
                self.latestComparisonReference = capturedReferenceImage
                self.revealComparisonButton()
                print("[FirstgramCapture] comparison revealed frame=\(self.comparisonButton.frame) hidden=\(self.comparisonButton.isHidden) alpha=\(self.comparisonButton.alpha)")
            }
            self.presentCapturedPhoto(photo)
            self.setCaptureInProgress(false)
            self.resolveLocationAndQueueForSaving(photo)
        }
        photoProcessor = processor
        let rotationAngle = guidanceCaptureAngle(cameraRotationCoordinator?.videoRotationAngleForHorizonLevelCapture
            ?? HumanDetector.portraitVideoRotation)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            // Serialize output configuration and capture with camera input changes.
            if let device = self.cameraDevice {
                do {
                    try device.lockForConfiguration()
                    device.cancelVideoZoomRamp()
                    device.unlockForConfiguration()
                } catch { }
            }
            self.configureCaptureConnections(rotationAngle: rotationAngle)
#if DEBUG
            if let device = self.cameraDevice {
                processor.diagnosticCapture = [
                    "device": device.deviceType.rawValue,
                    "position": device.position.rawValue,
                    "zoom": device.videoZoomFactor,
                    "focusMode": device.focusMode.rawValue,
                    "adjustingFocus": device.isAdjustingFocus,
                    "exposureSeconds": CMTimeGetSeconds(device.exposureDuration),
                    "iso": device.iso,
                    "aspectRatio": captureAspectRatio
                ]
            }
#endif
            let settings = AVCapturePhotoSettings(format: [
                AVVideoCodecKey: AVVideoCodecType.jpeg,
                AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 1.0]
            ])
            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            settings.photoQualityPrioritization = .quality
            self.photoOutput.capturePhoto(with: settings, delegate: processor)
        }
    }

    private func setCaptureInProgress(_ inProgress: Bool) {
        isCapturingPhoto = inProgress
        visionStateLock.lock()
        automaticZoomCaptureSuspended = inProgress
        automaticZoomCommandGeneration &+= 1
        visionStateLock.unlock()
        updateCaptureControlAvailability()
        UIView.animate(withDuration: 0.12) {
            self.shutterButton.alpha = inProgress ? 0.58 : 1
            self.shutterButton.transform = inProgress
                ? CGAffineTransform(scaleX: 0.88, y: 0.88)
                : .identity
        }
    }

    private func showCaptureFlash() {
        captureFlashView.layer.removeAllAnimations()
        view.bringSubviewToFront(captureFlashView)
        captureFlashView.alpha = 0.42
        UIView.animate(withDuration: 0.18, delay: 0.03, options: [.curveEaseOut]) {
            self.captureFlashView.alpha = 0
        }
    }

    private func showSaveStatus(_ text: String, color: UIColor) {
        saveStatusLabel.layer.removeAllAnimations()
        saveStatusLabel.text = "  \(text)  "
        saveStatusLabel.textColor = color
        saveStatusLabel.alpha = 1
        UIView.animate(
            withDuration: 0.25,
            delay: 1.15,
            options: [.curveEaseOut, .beginFromCurrentState]
        ) {
            self.saveStatusLabel.alpha = 0
        }
    }

    private func queuePhotoForSaving(_ photo: PendingPhotoSave) {
        guard !photo.isQueuedForSaving else { return }
        photo.isQueuedForSaving = true
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited:
            savePhotoToLibrary(photo)
        case .notDetermined:
            pendingPhotoSaves.append(photo)
            requestPhotoLibraryAccessIfNeeded()
        case .denied, .restricted:
            photo.backgroundTask.end()
            showSaveStatus(
                String(localized: "camera.photo_not_saved"),
                color: CameraRenderView.brandPink
            )
            showPhotoLibraryPermissionMessage()
        @unknown default:
            photo.backgroundTask.end()
            showSaveStatus(
                String(localized: "camera.photo_not_saved"),
                color: CameraRenderView.brandPink
            )
        }
    }

    private func resolveLocationAndQueueForSaving(_ photo: PendingPhotoSave) {
        Task { @MainActor [weak self, weak photo] in
            guard let photo else { return }
            photo.captureLocationEvidence = await photo.locationResolutionTask.value
            guard let self else {
                photo.backgroundTask.end()
                return
            }
            self.queuePhotoForSaving(photo)
        }
    }

    private func requestPhotoLibraryAccessIfNeeded() {
        guard !isRequestingPhotoAuthorization else { return }
        isRequestingPhotoAuthorization = true
        showSaveStatus(
            String(localized: "camera.waiting_photos_access"),
            color: CameraRenderView.brandPink
        )
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRequestingPhotoAuthorization = false
                let photos = self.pendingPhotoSaves
                self.pendingPhotoSaves.removeAll()
                if status == .authorized || status == .limited {
                    photos.forEach(self.savePhotoToLibrary)
                } else {
                    photos.forEach { $0.backgroundTask.end() }
                    self.showSaveStatus(
                        String(localized: "camera.photo_not_saved"),
                        color: CameraRenderView.brandPink
                    )
                    self.showPhotoLibraryPermissionMessage()
                }
            }
        }
    }

    private func savePhotoToLibrary(_ photo: PendingPhotoSave) {
        var createdAssetIdentifier: String?
        PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: photo.libraryData, options: nil)
            request.location = photo.captureLocationEvidence?.location
            createdAssetIdentifier = request.placeholderForCreatedAsset?.localIdentifier
        } completionHandler: { [weak self] saved, _ in
            DispatchQueue.main.async {
                photo.backgroundTask.end()
                guard let self else { return }
                if saved, let createdAssetIdentifier {
                    photo.photoAssetLocalIdentifier = createdAssetIdentifier
                    if let referenceItem = photo.referenceItem {
                        self.referenceStore.updatePhotoAssetIdentifier(
                            createdAssetIdentifier,
                            for: referenceItem.id
                        )
                    }
                } else if let referenceItem = photo.referenceItem {
                    self.referenceStore.cancelPendingSave(for: referenceItem.id)
                }
                self.showSaveStatus(
                    saved
                        ? String(localized: "camera.saved_to_photos")
                        : String(localized: "camera.save_failed"),
                    color: saved ? CameraRenderView.brandGreen : CameraRenderView.brandPink
                )
            }
        }
    }

    private func presentCapturedPhoto(_ photo: PendingPhotoSave) {
        if photo.sequence >= latestLibrarySequence {
            latestLibrarySequence = photo.sequence
        }

        capturedPreviewWorkItem?.cancel()
        capturedPreviewPhoto = photo
        capturedPreviewState = .automatic
        setCapturedPreviewActive(true)

        let preview = UIImageView(image: photo.image)
        preview.contentMode = .scaleAspectFill
        preview.clipsToBounds = true
        preview.layer.cornerRadius = 18
        preview.layer.borderWidth = 2
        preview.layer.borderColor = CameraRenderView.brandGreen.cgColor
        preview.layer.shadowColor = UIColor.black.cgColor
        preview.layer.shadowOpacity = 0.55
        preview.layer.shadowRadius = 12
        let previewWidth = min(view.bounds.width * 0.48, 190)
        let previewHeight = previewWidth / max(photo.image.size.width / photo.image.size.height, 0.01)
        let maximumPreviewHeight = view.bounds.height * 0.48
        let previewScale = min(1, maximumPreviewHeight / previewHeight)
        let fittedPreviewWidth = previewWidth * previewScale
        let fittedPreviewHeight = previewHeight * previewScale
        preview.frame = CGRect(
            x: view.bounds.midX - fittedPreviewWidth / 2,
            y: view.bounds.midY - fittedPreviewHeight / 2,
            width: fittedPreviewWidth,
            height: fittedPreviewHeight
        )
        preview.alpha = 0
        preview.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
        preview.isUserInteractionEnabled = true
        preview.addGestureRecognizer(
            UITapGestureRecognizer(target: self, action: #selector(openCapturedPhotoActions))
        )
        view.addSubview(preview)
        capturedPreview = preview

        UIView.animate(withDuration: 0.17, animations: {
            preview.alpha = 1
            preview.transform = .identity
        })

        let workItem = DispatchWorkItem { [weak self] in
            self?.finishCapturedPreview()
        }
        capturedPreviewWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: workItem)
    }

    @objc private func openCapturedPhotoActions() {
        guard let preview = capturedPreview,
              let photo = capturedPreviewPhoto,
              capturedPreviewState == .automatic else { return }
        let generation = privateCaptureGeneration
        print("[FirstgramCapture] preview tapped; opening actions")
        capturedPreviewState = .actions
        capturedPreviewWorkItem?.cancel()
        capturedPreviewWorkItem = nil

        UIView.animate(withDuration: 0.16, animations: {
            preview.alpha = 0
            preview.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
        }) { _ in
            preview.removeFromSuperview()
            guard self.privateCaptureGeneration == generation,
                  self.capturedPreview === preview else { return }
            self.updateLibraryButton(with: photo)
            self.clearCapturedPreview()

            let controller = LibraryPhotoActionViewController(
                image: photo.image,
                canShare: self.canShareCapturedPhoto,
                onShare: { [weak self] in
                    Task { @MainActor [weak self, weak photo] in
                        guard let self, let photo else { return }
                        guard self.shareSessionUserID != nil,
                              photo.sessionUserID == self.shareSessionUserID else { return }
                        if photo.captureLocationEvidence == nil {
                            photo.captureLocationEvidence = await photo.locationResolutionTask.value
                        }
                        guard self.privateCaptureGeneration == generation,
                              photo.sessionUserID == self.shareSessionUserID else { return }
                        self.onCapturedPhoto?(photo.composerPhoto)
                    }
                },
                onReference: { [weak self] in
                    guard let self, self.privateCaptureGeneration == generation else { return }
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let item: ReferenceItem
                        if let existing = photo.referenceItem { item = existing }
                        else if let preparing = photo.referencePreparation, let prepared = await preparing.value { item = prepared }
                        else {
                            guard let prepared = try? await self.referenceStore.makeInMemoryReference(
                                photo.image, photoAssetLocalIdentifier: photo.photoAssetLocalIdentifier,
                                originalSource: { [data = photo.libraryData] in
                                    await Task.detached(priority: .userInitiated) { UIImage(data: data) }.value
                                }
                            ) else { return }
                            item = prepared
                        }
                        guard self.privateCaptureGeneration == generation else { return }
                        photo.referenceItem = item
                        self.referenceStore.select(item)
                    }
                },
                onDelete: nil
            )
            self.presentCameraOverlay(controller)
        }
    }

    private func finishCapturedPreview() {
        guard let preview = capturedPreview,
              let photo = capturedPreviewPhoto,
              capturedPreviewState == .automatic else { return }
        let generation = privateCaptureGeneration
        print("[FirstgramCapture] preview completed automatically")
        capturedPreviewWorkItem?.cancel()
        capturedPreviewWorkItem = nil
        capturedPreviewState = .dismissed

        let targetFrame = libraryButton.convert(libraryButton.bounds, to: view)
        UIView.animate(
            withDuration: 0.46,
            delay: 0,
            usingSpringWithDamping: 0.84,
            initialSpringVelocity: 0,
            options: [.curveEaseInOut, .beginFromCurrentState]
        ) {
            preview.transform = .identity
            preview.frame = targetFrame
            preview.layer.cornerRadius = self.libraryButton.layer.cornerRadius
            preview.alpha = 0.18
        } completion: { _ in
            preview.removeFromSuperview()
            guard self.privateCaptureGeneration == generation,
                  self.capturedPreview === preview else { return }
            self.updateLibraryButton(with: photo)
            self.clearCapturedPreview()
            self.libraryButton.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
            UIView.animate(
                withDuration: 0.28,
                delay: 0,
                usingSpringWithDamping: 0.62,
                initialSpringVelocity: 0,
                options: [.beginFromCurrentState]
            ) {
                self.libraryButton.transform = .identity
            }
        }
    }

    private func updateLibraryButton(with photo: PendingPhotoSave) {
        guard photo.sequence == latestLibrarySequence else { return }
        libraryButton.contentHorizontalAlignment = .fill
        libraryButton.contentVerticalAlignment = .fill
        libraryButton.imageView?.contentMode = .scaleAspectFill
        libraryButton.setImage(photo.image.withRenderingMode(.alwaysOriginal), for: .normal)
    }

    private func clearCapturedPreview() {
        capturedPreview = nil
        capturedPreviewPhoto = nil
        capturedPreviewState = .dismissed
        setCapturedPreviewActive(false)
    }

    private func setCapturedPreviewActive(_ active: Bool) {
        zoomControl.isUserInteractionEnabled = !active
        ratioButton.isUserInteractionEnabled = !active
        aiAlignmentButton.isUserInteractionEnabled = !active
        manualFramesButton.isUserInteractionEnabled = !active
        faceDetectionButton.isUserInteractionEnabled = !active
        libraryButton.isUserInteractionEnabled = !active
        updateCaptureControlAvailability()
    }

    private func revealComparisonButton() {
        comparisonButton.layer.removeAllAnimations()
        comparisonButton.isHidden = false
        comparisonButton.alpha = 1
        comparisonButton.transform = CGAffineTransform(scaleX: 0.62, y: 0.62)
        view.bringSubviewToFront(comparisonButton)
        UIView.animate(
            withDuration: 0.34,
            delay: 0,
            usingSpringWithDamping: 0.64,
            initialSpringVelocity: 0.3,
            options: [.beginFromCurrentState, .allowUserInteraction]
        ) {
            self.comparisonButton.alpha = 1
            self.comparisonButton.transform = .identity
        }
    }

    private func updateComparisonVisibility(for facing: CameraFacing) {
        let visible = facing.showsReferenceGuidance && latestComparisonPhoto != nil
        comparisonButton.layer.removeAllAnimations()
        comparisonButton.isHidden = !visible
        comparisonButton.alpha = visible ? 1 : 0
        comparisonButton.transform = .identity
    }

    private func showPhotoLibraryPermissionMessage() {
        guard !isPhotoPermissionAlertPresented else { return }
        isPhotoPermissionAlertPresented = true
        let alert = UIAlertController(
            title: String(localized: "camera.permission.photos.title"),
            message: String(localized: "camera.permission.photos.body"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: String(localized: "camera.permission.not_now"),
            style: .cancel
        ) { [weak self] _ in
            self?.isPhotoPermissionAlertPresented = false
            self?.cameraOverlayDidDismiss()
        })
        alert.addAction(UIAlertAction(
            title: String(localized: "camera.permission.open_settings"),
            style: .default
        ) { [weak self] _ in
            self?.isPhotoPermissionAlertPresented = false
            self?.cameraOverlayDidDismiss()
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        })
        presentCameraOverlay(alert)
    }

    private func showCameraUnavailableMessage() {
        let alert = UIAlertController(
            title: String(localized: "camera.unavailable.title"),
            message: String(localized: "camera.unavailable.simulator_body"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: String(localized: "common.ok"),
            style: .default
        ) { [weak self] _ in
            self?.cameraOverlayDidDismiss()
        })
        presentCameraOverlay(alert)
    }

    private func showCameraPermissionMessage() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.wantsCameraRunning, !self.isPermissionAlertPresented else { return }
            self.isPermissionAlertPresented = true
            let alert = UIAlertController(
                title: String(localized: "camera.permission.camera.title"),
                message: String(localized: "camera.permission.camera.body"),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(
                title: String(localized: "camera.permission.not_now"),
                style: .cancel
            ) { [weak self] _ in
                self?.isPermissionAlertPresented = false
                self?.cameraOverlayDidDismiss()
            })
            alert.addAction(UIAlertAction(
                title: String(localized: "camera.permission.open_settings"),
                style: .default
            ) { [weak self] _ in
                self?.isPermissionAlertPresented = false
                self?.cameraOverlayDidDismiss()
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            })
            self.presentCameraOverlay(alert)
        }
    }
}

enum CameraZoomWheelGeometry {
    struct Metrics {
        let center: CGPoint
        let outerRadius: CGFloat
        let innerRadius: CGFloat
    }

    static func metrics(in bounds: CGRect) -> Metrics {
        let outerRadius = min(bounds.width / 2 - 12, bounds.height - 28)
        return Metrics(
            center: CGPoint(x: bounds.midX, y: bounds.height + 18),
            outerRadius: outerRadius,
            innerRadius: max(outerRadius - 67, 1)
        )
    }
}

private final class CameraZoomWheelView: UIView {
    var onZoomChanged: ((CGFloat) -> Void)?
    var onInteractionBegan: (() -> Void)?
    var onInteractionEnded: (() -> Void)?

    private var minimumZoom: CGFloat = 1
    private var maximumZoom: CGFloat = 1
    private var currentZoom: CGFloat = 1
    private var panStartZoom: CGFloat = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(minimum: CGFloat, maximum: CGFloat, current: CGFloat) {
        minimumZoom = max(minimum, 0.1)
        maximumZoom = max(maximum, minimumZoom)
        currentZoom = min(max(current, minimumZoom), maximumZoom)
        setNeedsDisplay()
    }

    func setCurrent(_ zoom: CGFloat) {
        currentZoom = min(max(zoom, minimumZoom), maximumZoom)
        setNeedsDisplay()
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            panStartZoom = currentZoom
            onInteractionBegan?()
        case .changed:
            let translation = recognizer.translation(in: self).x
            let start = normalized(panStartZoom)
            let next = min(max(start - translation / 280, 0), 1)
            let zoom = denormalized(next)
            currentZoom = zoom
            setNeedsDisplay()
            onZoomChanged?(zoom)
        case .ended, .cancelled, .failed:
            onInteractionEnded?()
        default:
            break
        }
    }

    private func normalized(_ zoom: CGFloat) -> CGFloat {
        guard maximumZoom > minimumZoom else { return 0 }
        let low = log(minimumZoom)
        return (log(max(zoom, minimumZoom)) - low) / (log(maximumZoom) - low)
    }

    private func denormalized(_ value: CGFloat) -> CGFloat {
        let low = log(minimumZoom)
        return exp(low + value * (log(maximumZoom) - low))
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), bounds.width > 0 else { return }
        context.saveGState()

        let metrics = CameraZoomWheelGeometry.metrics(in: bounds)
        let outerRadius = metrics.outerRadius
        let center = metrics.center
        let innerRadius = metrics.innerRadius
        let leftAngle = CGFloat.pi * 1.18
        let rightAngle = CGFloat.pi * 1.82

        let plate = UIBezierPath()
        plate.addArc(withCenter: center, radius: outerRadius, startAngle: leftAngle, endAngle: rightAngle, clockwise: true)
        plate.addArc(withCenter: center, radius: innerRadius, startAngle: rightAngle, endAngle: leftAngle, clockwise: false)
        plate.close()
        UIColor.black.withAlphaComponent(0.76).setFill()
        plate.fill()

        let currentPosition = normalized(currentZoom)
        let totalTicks = 80
        for index in 0...totalTicks {
            let position = CGFloat(index) / CGFloat(totalTicks)
            let angle = -.pi / 2 + (position - currentPosition) * 2.15
            guard angle >= leftAngle - 2 * .pi, angle <= rightAngle - 2 * .pi else { continue }
            let major = index.isMultiple(of: 10)
            let medium = index.isMultiple(of: 5)
            let length: CGFloat = major ? 18 : (medium ? 12 : 7)
            let start = CGPoint(
                x: center.x + cos(angle) * (outerRadius - length),
                y: center.y + sin(angle) * (outerRadius - length)
            )
            let end = CGPoint(
                x: center.x + cos(angle) * outerRadius,
                y: center.y + sin(angle) * outerRadius
            )
            context.setStrokeColor(UIColor.white.withAlphaComponent(major ? 0.92 : 0.48).cgColor)
            context.setLineWidth(major ? 1.7 : 1)
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()
        }

        let arcTop = center.y - outerRadius
        let pointer = UIBezierPath()
        pointer.move(to: CGPoint(x: bounds.midX, y: arcTop + 12))
        pointer.addLine(to: CGPoint(x: bounds.midX - 4, y: arcTop + 2))
        pointer.addLine(to: CGPoint(x: bounds.midX + 4, y: arcTop + 2))
        pointer.close()
        CameraRenderView.brandPink.setFill()
        pointer.fill()

        let zoomText = currentZoom < 10
            ? String(format: "%.1f×", currentZoom)
            : String(format: "%.0f×", currentZoom)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 17, weight: .bold),
            .foregroundColor: CameraRenderView.brandPink
        ]
        let size = zoomText.size(withAttributes: attributes)
        zoomText.draw(
            at: CGPoint(x: bounds.midX - size.width / 2, y: arcTop + 42),
            withAttributes: attributes
        )
        context.restoreGState()
    }
}

private final class ComparisonSplitIconView: UIView {
    override class var layerClass: AnyClass { CAShapeLayer.self }

    override func layoutSubviews() {
        super.layoutSubviews()
        backgroundColor = .clear

        let outline = UIBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), cornerRadius: 5)
        let rightHalf = UIBezierPath(rect: CGRect(
            x: bounds.midX,
            y: 1.5,
            width: bounds.width / 2 - 1.5,
            height: bounds.height - 3
        ))
        rightHalf.append(outline)
        rightHalf.usesEvenOddFillRule = true

        let layer = self.layer as! CAShapeLayer
        layer.path = outline.cgPath
        layer.fillColor = UIColor.clear.cgColor
        layer.strokeColor = UIColor.white.cgColor
        layer.lineWidth = 2

        sublayers(named: "fill").forEach { $0.removeFromSuperlayer() }
        let fill = CAShapeLayer()
        fill.name = "fill"
        fill.path = UIBezierPath(roundedRect: CGRect(
            x: bounds.midX,
            y: 1.5,
            width: bounds.width / 2 - 1.5,
            height: bounds.height - 3
        ), cornerRadius: 3.5).cgPath
        fill.fillColor = CameraRenderView.brandPink.cgColor
        layer.insertSublayer(fill, at: 0)

        let divider = CAShapeLayer()
        divider.name = "fill"
        let dividerPath = UIBezierPath()
        dividerPath.move(to: CGPoint(x: bounds.midX, y: 2))
        dividerPath.addLine(to: CGPoint(x: bounds.midX, y: bounds.height - 2))
        divider.path = dividerPath.cgPath
        divider.strokeColor = UIColor.white.cgColor
        divider.lineWidth = 2
        layer.addSublayer(divider)
    }

    private func sublayers(named name: String) -> [CALayer] {
        layer.sublayers?.filter { $0.name == name } ?? []
    }
}

@MainActor
final class ReferenceCropViewController: CameraOverlayViewController, UIGestureRecognizerDelegate {
    var onCommit: ((CGRect) -> Void)?
    var onFramingCommit: ((ReferenceCropSelection) -> Void)?
    var onCancel: (() -> Void)?

    private let image: UIImage
    private let outputAspectRatio: CGFloat
    private let initialSelection: ReferenceCropSelection
    private let showsRotationControl: Bool
    private let imageView = UIImageView()
    private let cropShadeLayer = CAShapeLayer()
    private let cropBorderLayer = CAShapeLayer()
    private let rotationDial = ReferenceRotationDialView()
    private var cropFrame = CGRect.zero
    private var fittedImageFrame = CGRect.zero
    private var panStartFrame = CGRect.zero
    private var pinchStartFrame = CGRect.zero
    private var pinchStartBounds = CGRect.zero
    private var rotationAngle: CGFloat = 0
    private var didApplyInitialCrop = false
    private var previewTask: Task<Void, Never>?
    private var requestedPreviewAngle: CGFloat?
    private var previewSource: UIImage?
    private var previewGeneration = UUID()
    private var commitWhenReady = false

    private func requestPreview(_ angle: CGFloat) {
        requestedPreviewAngle = angle
        guard previewTask == nil else { return }
        let generation = previewGeneration
        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if self.previewSource == nil {
                let original = self.image
                self.previewSource = await Task.detached(priority: .userInitiated) {
                    ReferencePreview.raster(original)
                }.value
            }
            guard !Task.isCancelled, generation == self.previewGeneration else { self.previewTask = nil; return }
            while let next = self.requestedPreviewAngle, let source = self.previewSource {
                self.requestedPreviewAngle = nil
                let rendered = await Task.detached(priority: .userInitiated) {
                    ReferenceImageCropper.rotationPreview(source, angle: next) ?? source
                }.value
                guard !Task.isCancelled, generation == self.previewGeneration else { self.previewTask = nil; return }
                if self.requestedPreviewAngle == nil, abs(self.rotationAngle - next) < 0.0001 {
                    self.imageView.image = rendered
                }
            }
            self.previewTask = nil

        }
    }

    init(
        image: UIImage,
        outputAspectRatio: CGFloat,
        initialSelection: ReferenceCropSelection,
        showsRotationControl: Bool = true
    ) {
        self.image = image
        self.outputAspectRatio = outputAspectRatio
        self.initialSelection = initialSelection
        self.rotationAngle = initialSelection.angle
        self.showsRotationControl = showsRotationControl
        super.init(nibName: nil, bundle: nil)
    }

    convenience init(image: UIImage, outputAspectRatio: CGFloat, initialCropRect: CGRect) {
        self.init(
            image: image,
            outputAspectRatio: outputAspectRatio,
            initialSelection: ReferenceCropSelection(cropRect: initialCropRect),
            showsRotationControl: false
        )
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        requestPreview(rotationAngle)
        imageView.contentMode = .scaleToFill
        imageView.clipsToBounds = false
        imageView.isUserInteractionEnabled = true
        view.addSubview(imageView)

        cropShadeLayer.fillRule = .evenOdd
        cropShadeLayer.fillColor = UIColor.black.withAlphaComponent(0.58).cgColor
        view.layer.addSublayer(cropShadeLayer)

        cropBorderLayer.fillColor = UIColor.clear.cgColor
        cropBorderLayer.strokeColor = UIColor.white.withAlphaComponent(0.86).cgColor
        cropBorderLayer.lineWidth = 1
        view.layer.addSublayer(cropBorderLayer)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        view.addGestureRecognizer(pan)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        view.addGestureRecognizer(pinch)

        rotationDial.translatesAutoresizingMaskIntoConstraints = false
        rotationDial.backgroundColor = UIColor.black.withAlphaComponent(0.76)
        rotationDial.layer.cornerRadius = 18
        rotationDial.clipsToBounds = true
        rotationDial.onAngleChanged = { [weak self] in self?.setRotationAngle($0) }
        rotationDial.setAngle(rotationAngle)
        rotationDial.isHidden = !showsRotationControl
        view.addSubview(rotationDial)

        let cancelButton = cropButton(symbol: "xmark", action: #selector(cancel))
        let commitButton = cropButton(symbol: "checkmark", action: #selector(commit))
        view.addSubview(cancelButton)
        view.addSubview(commitButton)
        NSLayoutConstraint.activate([
            rotationDial.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            rotationDial.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            rotationDial.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.78),
            rotationDial.heightAnchor.constraint(equalToConstant: 156),
            cancelButton.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: 18
            ),
            cancelButton.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor,
                constant: 10
            ),
            cancelButton.widthAnchor.constraint(equalToConstant: 44),
            cancelButton.heightAnchor.constraint(equalTo: cancelButton.widthAnchor),

            commitButton.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -18
            ),
            commitButton.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor,
                constant: 10
            ),
            commitButton.widthAnchor.constraint(equalToConstant: 44),
            commitButton.heightAnchor.constraint(equalTo: commitButton.widthAnchor)
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaLayoutGuide.layoutFrame
        let available = CGRect(
            x: safe.minX + 16,
            y: safe.minY + 64,
            width: max(0, safe.width - 32),
            height: max(0, safe.height - 128 - (showsRotationControl ? 164 : 0))
        )
        fittedImageFrame = PhotoFramingGeometry.aspectFitFrame(
            imageSize: PhotoFramingGeometry.rotatedCanvasSize(imageSize: image.size, angle: rotationAngle),
            in: available
        )
        cropFrame = PhotoFramingGeometry.outputFrame(
            in: fittedImageFrame,
            aspectRatio: outputAspectRatio
        )
        rotationDial.setAngle(rotationAngle)
        updateCropLayers()
        guard !didApplyInitialCrop,
              cropFrame.width > 0,
              cropFrame.height > 0,
              (imageView.image?.size.width ?? image.size.width) > 0,
              (imageView.image?.size.height ?? image.size.height) > 0 else { return }
        didApplyInitialCrop = true
        configureInitialCrop()
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var touchedView = touch.view
        while let current = touchedView {
            if current === rotationDial { return false }
            touchedView = current.superview
        }
        return true
    }

    private func cropButton(symbol: String, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.tintColor = .white
        button.backgroundColor = UIColor.black.withAlphaComponent(0.58)
        button.layer.cornerRadius = 22
        button.setImage(
            UIImage(
                systemName: symbol,
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 17,
                    weight: .bold
                )
            ),
            for: .normal
        )
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    private func configureInitialCrop() {
        let crop = PhotoFramingGeometry.clampedCropRect(initialSelection.cropRect)
        let requestedScale = max(
            cropFrame.width / max(crop.width * fittedImageFrame.width, 0.001),
            cropFrame.height / max(crop.height * fittedImageFrame.height, 0.001)
        )
        let scale = min(max(requestedScale, 1), 8)
        let size = CGSize(
            width: fittedImageFrame.width * scale,
            height: fittedImageFrame.height * scale
        )
        imageView.frame = constrainedImageFrame(CGRect(
            x: cropFrame.minX - crop.minX * size.width,
            y: cropFrame.minY - crop.minY * size.height,
            width: size.width,
            height: size.height
        ))
    }

    private func updateCropLayers() {
        cropShadeLayer.frame = view.bounds
        let shadePath = UIBezierPath(rect: view.bounds)
        shadePath.append(UIBezierPath(rect: cropFrame))
        cropShadeLayer.path = shadePath.cgPath
        cropBorderLayer.frame = view.bounds
        cropBorderLayer.path = UIBezierPath(
            rect: cropFrame.insetBy(dx: 0.5, dy: 0.5)
        ).cgPath
    }

    private func constrainedImageFrame(_ proposed: CGRect) -> CGRect {
        var frame = proposed
        let minimumScale = max(cropFrame.width / max(fittedImageFrame.width, 0.001),
                               cropFrame.height / max(fittedImageFrame.height, 0.001))
        let scale = max(frame.width / max(fittedImageFrame.width, 0.001), minimumScale)
        frame.size = CGSize(width: fittedImageFrame.width * scale, height: fittedImageFrame.height * scale)
        let rotatedSize = frame.size
        let center = CGPoint(x: frame.midX, y: frame.midY)
        var rotatedFrame = CGRect(x: center.x - rotatedSize.width / 2, y: center.y - rotatedSize.height / 2,
                                  width: rotatedSize.width, height: rotatedSize.height)
        if rotatedFrame.minX > cropFrame.minX {
            rotatedFrame.origin.x = cropFrame.minX
        }
        if rotatedFrame.maxX < cropFrame.maxX {
            rotatedFrame.origin.x = cropFrame.maxX - rotatedFrame.width
        }
        if rotatedFrame.minY > cropFrame.minY {
            rotatedFrame.origin.y = cropFrame.minY
        }
        if rotatedFrame.maxY < cropFrame.maxY {
            rotatedFrame.origin.y = cropFrame.maxY - rotatedFrame.height
        }
        frame.origin = CGPoint(x: rotatedFrame.midX - frame.width / 2, y: rotatedFrame.midY - frame.height / 2)
        return frame
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            panStartFrame = imageView.frame
        case .changed:
            let translation = gesture.translation(in: view)
            imageView.frame = constrainedImageFrame(
                panStartFrame.offsetBy(
                    dx: translation.x,
                    dy: translation.y
                )
            )
        default:
            break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchStartFrame = imageView.frame
            pinchStartBounds = imageView.bounds
        case .changed:
            let startingScale = pinchStartBounds.width / max(fittedImageFrame.width, 0.001)
            let minimumScale = max(cropFrame.width / max(fittedImageFrame.width, 0.001), cropFrame.height / max(fittedImageFrame.height, 0.001))
            let scale = min(max(startingScale * gesture.scale, minimumScale), 8)
            let targetSize = CGSize(
                width: fittedImageFrame.width * scale,
                height: fittedImageFrame.height * scale
            )
            let anchor = gesture.location(in: view)
            let normalizedAnchor = CGPoint(x: (anchor.x - pinchStartFrame.minX) / max(pinchStartFrame.width, 0.001),
                                           y: (anchor.y - pinchStartFrame.minY) / max(pinchStartFrame.height, 0.001))
            imageView.bounds = CGRect(origin: .zero, size: targetSize)
            imageView.center = CGPoint(x: anchor.x - (normalizedAnchor.x - 0.5) * targetSize.width,
                                       y: anchor.y - (normalizedAnchor.y - 0.5) * targetSize.height)
            imageView.frame = constrainedImageFrame(imageView.frame)
        default:
            break
        }
    }

    private func visibleCropRect() -> CGRect {
        PhotoFramingGeometry.clampedCropRect(
            PhotoFramingGeometry.normalizedRect(
                cropFrame,
                relativeTo: imageView.frame
            )
        )
    }

    func setRotationAngle(_ angle: CGFloat) {
        let nextAngle = min(max(angle, -180), 180)
        guard abs(nextAngle - rotationAngle) > 0.0001 else { return }
        let oldSize = imageView.bounds.size
        let oldFittedSize = fittedImageFrame.size
        let oldCanvas = PhotoFramingGeometry.rotatedCanvasSize(imageSize: image.size, angle: rotationAngle)
        let oldScale = oldSize.width / max(oldCanvas.width, 0.001)
        let oldFrame = CGRect(x: imageView.center.x - oldSize.width / 2,
                              y: imageView.center.y - oldCanvas.height * oldScale / 2,
                              width: oldSize.width, height: oldCanvas.height * oldScale)
        let oldCenter = CGPoint(x: (cropFrame.midX - oldFrame.minX) / oldFrame.width,
                                y: (cropFrame.midY - oldFrame.minY) / oldFrame.height)
        let sourceAnchor = PhotoFramingGeometry.sourcePoint(
            fromRotatedCanvasPoint: oldCenter,
            imageSize: image.size,
            angle: rotationAngle
        )
        rotationAngle = nextAngle
        rotationDial.setAngle(nextAngle)
        requestPreview(nextAngle)
        let safe = view.safeAreaLayoutGuide.layoutFrame
        let available = CGRect(x: safe.minX + 16, y: safe.minY + 64,
                               width: max(0, safe.width - 32),
                               height: max(0, safe.height - 128 - (showsRotationControl ? 164 : 0)))
        fittedImageFrame = PhotoFramingGeometry.aspectFitFrame(imageSize: PhotoFramingGeometry.rotatedCanvasSize(imageSize: image.size, angle: nextAngle), in: available)
        cropFrame = PhotoFramingGeometry.outputFrame(in: fittedImageFrame, aspectRatio: outputAspectRatio)
        updateCropLayers()
        let zoom = max(oldSize.width / max(oldFittedSize.width, 0.001), 1)
        let newSize = CGSize(width: fittedImageFrame.width * zoom, height: fittedImageFrame.height * zoom)
        let newCenter = PhotoFramingGeometry.rotatedCanvasPoint(fromSourcePoint: sourceAnchor, imageSize: image.size, angle: nextAngle)
        let targetRect = CGRect(x: cropFrame.midX - newCenter.x * newSize.width,
                                y: cropFrame.midY - newCenter.y * newSize.height,
                                width: newSize.width, height: newSize.height)
        imageView.frame = constrainedImageFrame(targetRect)
        view.setNeedsLayout()
    }

    @objc private func cancel() {
        previewGeneration = UUID()
        previewTask?.cancel()
        commitWhenReady = false
        dismiss(animated: true) { [onCancel] in
            onCancel?()
        }
    }

    func selectionAfterPreview() async -> ReferenceCropSelection {
        await previewTask?.value
        return ReferenceCropSelection(cropRect: visibleCropRect(), angle: rotationAngle)
    }

    @objc private func commit() {
        guard !commitWhenReady else { return }
        commitWhenReady = true
        let generation = previewGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let selection = await self.selectionAfterPreview()
            guard generation == self.previewGeneration else { return }
            self.dismiss(animated: true) { [onCommit = self.onCommit, onFramingCommit = self.onFramingCommit] in
                if let onFramingCommit { onFramingCommit(selection) }
                else { onCommit?(selection.cropRect) }
            }
        }
    }
}

@MainActor
final class ReferencePreviewViewController: CameraOverlayViewController {
    private let image: UIImage
    private let onSave: (() -> Void)?
    private let onEdit: (() -> Void)?
    private let onReset: (() -> Void)?
    private let imageView = ReferenceFaceImageView(frame: .zero)

    init(
        image: UIImage,
        faceBoxes: [HumanFaceFrame] = [],
        onSave: (() -> Void)? = nil,
        onEdit: (() -> Void)? = nil,
        onReset: (() -> Void)? = nil
    ) {
        self.image = image
        self.onSave = onSave
        self.onEdit = onEdit
        self.onReset = onReset
        super.init(nibName: nil, bundle: nil)
        imageView.faceBoxes = faceBoxes
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setFaceBoxes(_ faces: [HumanFaceFrame]) {
        imageView.faceBoxes = faces
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.9)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.image = image
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = 20
        view.addSubview(imageView)

        var topButtons: [UIButton] = []
        if let onEdit {
            let edit = UIButton(type: .custom)
            edit.translatesAutoresizingMaskIntoConstraints = false
            edit.backgroundColor = .clear
            edit.accessibilityIdentifier = "camera.reference.frame.edit"
            edit.addAction(UIAction { _ in onEdit() }, for: .touchUpInside)
            let icon = ReferenceFrameEditIconView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.isUserInteractionEnabled = false
            icon.tintColor = CameraRenderView.brandGreen
            edit.addSubview(icon)
            view.addSubview(edit)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: edit.leadingAnchor),
                icon.trailingAnchor.constraint(equalTo: edit.trailingAnchor),
                icon.topAnchor.constraint(equalTo: edit.topAnchor),
                icon.bottomAnchor.constraint(equalTo: edit.bottomAnchor)
            ])
            topButtons.append(edit)
        }
        if let onReset {
            let reset = UIButton(type: .custom)
            reset.translatesAutoresizingMaskIntoConstraints = false
            reset.backgroundColor = UIColor.black.withAlphaComponent(0.62)
            reset.layer.cornerRadius = 22
            reset.accessibilityIdentifier = "camera.reference.frame.reset"
            reset.addAction(UIAction { _ in onReset() }, for: .touchUpInside)
            let icon = ReferenceResetAIIconView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.isUserInteractionEnabled = false
            icon.tintColor = CameraRenderView.brandGreen
            reset.addSubview(icon)
            view.addSubview(reset)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: reset.leadingAnchor, constant: 9),
                icon.trailingAnchor.constraint(equalTo: reset.trailingAnchor, constant: -9),
                icon.topAnchor.constraint(equalTo: reset.topAnchor, constant: 9),
                icon.bottomAnchor.constraint(equalTo: reset.bottomAnchor, constant: -9)
            ])
            topButtons.append(reset)
        }
        if !topButtons.isEmpty {
            NSLayoutConstraint.activate([
                topButtons[0].leadingAnchor.constraint(
                    equalTo: view.safeAreaLayoutGuide.leadingAnchor,
                    constant: 20
                ),
                topButtons[0].topAnchor.constraint(
                    equalTo: view.safeAreaLayoutGuide.topAnchor,
                    constant: 12
                ),
                topButtons[0].widthAnchor.constraint(equalToConstant: 44),
                topButtons[0].heightAnchor.constraint(equalTo: topButtons[0].widthAnchor)
            ])
            if topButtons.count > 1 {
                NSLayoutConstraint.activate([
                    topButtons[1].leadingAnchor.constraint(
                        equalTo: topButtons[0].trailingAnchor,
                        constant: 8
                    ),
                    topButtons[1].topAnchor.constraint(equalTo: topButtons[0].topAnchor),
                    topButtons[1].widthAnchor.constraint(equalToConstant: 44),
                    topButtons[1].heightAnchor.constraint(equalTo: topButtons[1].widthAnchor)
                ])
            }
        }
        if onSave != nil {
            let save = UIButton(type: .system)
            save.translatesAutoresizingMaskIntoConstraints = false
            save.tintColor = CameraRenderView.brandPink
            save.backgroundColor = UIColor.black.withAlphaComponent(0.52)
            save.layer.cornerRadius = 22
            save.setImage(UIImage(systemName: "bookmark.fill"), for: .normal)
            save.accessibilityLabel = String(localized: "a11y.reference.save")
            save.addTarget(self, action: #selector(saveReference), for: .touchUpInside)
            view.addSubview(save)
            NSLayoutConstraint.activate([
                save.trailingAnchor.constraint(
                    equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                    constant: -28
                ),
                save.bottomAnchor.constraint(
                    equalTo: view.safeAreaLayoutGuide.bottomAnchor,
                    constant: -28
                ),
                save.widthAnchor.constraint(equalToConstant: 44),
                save.heightAnchor.constraint(equalTo: save.widthAnchor)
            ])
        }
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            imageView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            imageView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            imageView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16)
        ])
        imageView.isUserInteractionEnabled = true
        imageView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(close)))
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        imageView.alpha = 0
        imageView.transform = CGAffineTransform(scaleX: 0.82, y: 0.82)
        UIView.animate(
            withDuration: 0.3,
            delay: 0,
            usingSpringWithDamping: 0.84,
            initialSpringVelocity: 0.15
        ) {
            self.imageView.alpha = 1
            self.imageView.transform = .identity
        }
    }

    @objc private func close() { dismiss(animated: true) }
    @objc private func saveReference() {
        onSave?()
        dismiss(animated: true)
    }
}

@MainActor
private final class PhotoComparisonViewController: CameraOverlayViewController {
    private let referenceImage: UIImage?
    private let capturedImage: UIImage
    private let glassCard = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))

    init(referenceImage: UIImage?, capturedImage: UIImage) {
        self.referenceImage = referenceImage
        self.capturedImage = capturedImage
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.56)

        glassCard.translatesAutoresizingMaskIntoConstraints = false
        glassCard.clipsToBounds = true
        glassCard.layer.cornerRadius = 30
        glassCard.layer.cornerCurve = .continuous
        glassCard.layer.borderWidth = 1
        glassCard.layer.borderColor = UIColor.white.withAlphaComponent(0.25).cgColor
        glassCard.layer.shadowColor = UIColor.black.cgColor
        glassCard.layer.shadowOpacity = 0.52
        glassCard.layer.shadowRadius = 30
        glassCard.layer.shadowOffset = CGSize(width: 0, height: 18)
        view.addSubview(glassCard)

        let left = UIImageView(image: referenceImage)
        left.translatesAutoresizingMaskIntoConstraints = false
        left.contentMode = .scaleAspectFit
        left.clipsToBounds = true
        left.backgroundColor = UIColor.white.withAlphaComponent(0.04)

        let right = UIImageView(image: capturedImage)
        right.translatesAutoresizingMaskIntoConstraints = false
        right.contentMode = .scaleAspectFit
        right.clipsToBounds = true
        right.backgroundColor = UIColor.white.withAlphaComponent(0.04)

        let divider = UIView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.backgroundColor = UIColor.white.withAlphaComponent(0.72)

        glassCard.contentView.addSubview(left)
        glassCard.contentView.addSubview(right)
        glassCard.contentView.addSubview(divider)

        let closeButton = UIButton(type: .system)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.tintColor = .white
        closeButton.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        closeButton.layer.cornerRadius = 20
        closeButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        closeButton.accessibilityLabel = String(
            localized: "a11y.camera.close_comparison"
        )
        closeButton.addTarget(self, action: #selector(close), for: .touchUpInside)
        glassCard.contentView.addSubview(closeButton)

        NSLayoutConstraint.activate([
            glassCard.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 14),
            glassCard.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -14),
            glassCard.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            glassCard.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: 0.64),

            left.leadingAnchor.constraint(equalTo: glassCard.contentView.leadingAnchor),
            left.topAnchor.constraint(equalTo: glassCard.contentView.topAnchor),
            left.bottomAnchor.constraint(equalTo: glassCard.contentView.bottomAnchor),
            left.trailingAnchor.constraint(equalTo: glassCard.contentView.centerXAnchor),

            right.leadingAnchor.constraint(equalTo: glassCard.contentView.centerXAnchor),
            right.trailingAnchor.constraint(equalTo: glassCard.contentView.trailingAnchor),
            right.topAnchor.constraint(equalTo: glassCard.contentView.topAnchor),
            right.bottomAnchor.constraint(equalTo: glassCard.contentView.bottomAnchor),

            divider.centerXAnchor.constraint(equalTo: glassCard.contentView.centerXAnchor),
            divider.topAnchor.constraint(equalTo: glassCard.contentView.topAnchor),
            divider.bottomAnchor.constraint(equalTo: glassCard.contentView.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),

            closeButton.trailingAnchor.constraint(equalTo: glassCard.contentView.trailingAnchor, constant: -12),
            closeButton.topAnchor.constraint(equalTo: glassCard.contentView.topAnchor, constant: 12),
            closeButton.widthAnchor.constraint(equalToConstant: 40),
            closeButton.heightAnchor.constraint(equalTo: closeButton.widthAnchor)
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        glassCard.alpha = 0
        glassCard.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
        UIView.animate(
            withDuration: 0.32,
            delay: 0,
            usingSpringWithDamping: 0.82,
            initialSpringVelocity: 0.2
        ) {
            self.glassCard.alpha = 1
            self.glassCard.transform = .identity
        }
    }

    @objc private func close() { dismiss(animated: true) }
}

private enum CapturedPreviewState {
    case automatic, actions, dismissed
}

private final class PendingPhotoSave {
    let sequence: Int
    let image: UIImage
    let libraryData: Data
    let sessionUserID: UUID?
    var referenceItem: ReferenceItem?
    var referencePreparation: Task<ReferenceItem?, Never>?
    var photoAssetLocalIdentifier: String?
    let locationResolutionTask: Task<CameraCaptureLocationEvidence?, Never>
    let backgroundTask: CameraCaptureBackgroundTask
    var captureLocationEvidence: CameraCaptureLocationEvidence?
    var isQueuedForSaving = false

    init(
        sequence: Int,
        image: UIImage,
        libraryData: Data,
        referenceItem: ReferenceItem? = nil,
        sessionUserID: UUID?,
        locationResolutionTask: Task<CameraCaptureLocationEvidence?, Never>,
        backgroundTask: CameraCaptureBackgroundTask
    ) {
        self.sequence = sequence
        self.image = image
        self.libraryData = libraryData
        self.sessionUserID = sessionUserID
        self.referenceItem = referenceItem
        self.locationResolutionTask = locationResolutionTask
        self.backgroundTask = backgroundTask
    }

    var composerPhoto: CapturedPostPhoto {
        CapturedPostPhoto(
            image: image,
            sourceLocationEvidence: captureLocationEvidence?.photoLocationEvidence,
            photoAssetLocalIdentifier: photoAssetLocalIdentifier
        )
    }
}

@MainActor
private final class CameraCaptureBackgroundTask {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    func begin(onExpiration: @escaping () -> Void) {
        guard identifier == .invalid else { return }
        identifier = UIApplication.shared.beginBackgroundTask(
            withName: "FirstgramPhotoLocationAndSave"
        ) { [weak self] in
            onExpiration()
            Task { @MainActor [weak self] in
                self?.end()
            }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        let activeIdentifier = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(activeIdentifier)
    }
}

struct CameraCaptureLocationSample {
    let location: CLLocation
    let isFullAccuracy: Bool
}

struct CameraCaptureLocationEvidence {
    let location: CLLocation
    let allowsAutomaticLandmarkSuggestion: Bool

    var photoLocationEvidence: PhotoLocationEvidence {
        PhotoLocationEvidence(
            coordinate: GeoCoordinate(location.coordinate),
            horizontalAccuracy: location.horizontalAccuracy,
            allowsAutomaticLandmarkSuggestion: allowsAutomaticLandmarkSuggestion
        )
    }
}

enum CameraCaptureLocationPolicy {
    static let maximumAge: TimeInterval = 60
    static let maximumFutureClockSkew: TimeInterval = 5

    static func evidence(
        for sample: CameraCaptureLocationSample,
        at captureDate: Date
    ) -> CameraCaptureLocationEvidence? {
        let coordinate = GeoCoordinate(sample.location.coordinate)
        let age = captureDate.timeIntervalSince(sample.location.timestamp)
        guard coordinate.isValid,
              sample.location.horizontalAccuracy >= 0,
              age <= maximumAge,
              age >= -maximumFutureClockSkew else {
            return nil
        }
        let allowsAutomaticLandmarkSuggestion = sample.isFullAccuracy &&
            sample.location.horizontalAccuracy <= PhotoLocationEvidence.maximumAutomaticLandmarkAccuracy
        return CameraCaptureLocationEvidence(
            location: sample.location,
            allowsAutomaticLandmarkSuggestion: allowsAutomaticLandmarkSuggestion
        )
    }

    static func bestEvidence(
        from samples: [CameraCaptureLocationSample],
        at captureDate: Date
    ) -> CameraCaptureLocationEvidence? {
        samples.compactMap { evidence(for: $0, at: captureDate) }.max { lhs, rhs in
            if lhs.allowsAutomaticLandmarkSuggestion != rhs.allowsAutomaticLandmarkSuggestion {
                return !lhs.allowsAutomaticLandmarkSuggestion
            }
            if lhs.location.timestamp != rhs.location.timestamp {
                return lhs.location.timestamp < rhs.location.timestamp
            }
            return lhs.location.horizontalAccuracy > rhs.location.horizontalAccuracy
        }
    }
}

@MainActor
final class CameraCaptureLocationAccumulator {
    private struct PendingResolution {
        let continuation: CheckedContinuation<CameraCaptureLocationEvidence?, Never>
        let timeoutTask: Task<Void, Never>
    }

    private var samples: [CameraCaptureLocationSample] = []
    private var pendingResolutions: [UUID: PendingResolution] = [:]

    func update(_ locations: [CLLocation], isFullAccuracy: Bool) {
        samples.append(contentsOf: locations.map {
            CameraCaptureLocationSample(location: $0, isFullAccuracy: isFullAccuracy)
        })
        samples = Array(samples.sorted { $0.location.timestamp > $1.location.timestamp }.prefix(16))

        let ready = pendingResolutions.keys.compactMap { id -> (UUID, CameraCaptureLocationEvidence)? in
            guard let evidence = CameraCaptureLocationPolicy.bestEvidence(
                from: samples,
                at: pendingCaptureDate(for: id)
            ) else { return nil }
            return (id, evidence)
        }
        ready.forEach { finish($0.0, with: $0.1) }
    }

    func resolve(
        at captureDate: Date,
        timeoutNanoseconds: UInt64 = 2_000_000_000
    ) async -> CameraCaptureLocationEvidence? {
        if let immediate = CameraCaptureLocationPolicy.bestEvidence(from: samples, at: captureDate) {
            return immediate
        }

        let id = UUID()
        pendingCaptureDates[id] = captureDate
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    pendingCaptureDates.removeValue(forKey: id)
                    continuation.resume(returning: nil)
                    return
                }
                let timeoutTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    self?.finish(id, with: nil)
                }
                pendingResolutions[id] = PendingResolution(
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.finish(id, with: nil)
            }
        }
    }

    func reset() {
        samples.removeAll()
        Array(pendingResolutions.keys).forEach { finish($0, with: nil) }
        pendingCaptureDates.removeAll()
    }

    func discardSamples() {
        samples.removeAll()
    }

    private var pendingCaptureDates: [UUID: Date] = [:]

    private func pendingCaptureDate(for id: UUID) -> Date {
        pendingCaptureDates[id] ?? .distantPast
    }

    private func finish(_ id: UUID, with evidence: CameraCaptureLocationEvidence?) {
        pendingCaptureDates.removeValue(forKey: id)
        guard let pending = pendingResolutions.removeValue(forKey: id) else { return }
        pending.timeoutTask.cancel()
        pending.continuation.resume(returning: evidence)
    }
}

@MainActor
private final class CameraCaptureLocationProvider: NSObject, @preconcurrency CLLocationManagerDelegate {

    private let manager = CLLocationManager()
    private let accumulator = CameraCaptureLocationAccumulator()
    private var isActive = false
    private var lastAccuracyAuthorization: CLAccuracyAuthorization?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 10
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start() {
        isActive = true
        synchronizeAccuracyAuthorization()
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            seedCachedLocation()
            manager.startUpdatingLocation()
        case .denied, .restricted:
            accumulator.reset()
        @unknown default:
            accumulator.reset()
        }
    }

    func stop() {
        isActive = false
        manager.stopUpdatingLocation()
        accumulator.reset()
        lastAccuracyAuthorization = nil
    }

    func resolveLocation(at captureDate: Date) async -> CameraCaptureLocationEvidence? {
        seedCachedLocation()
        return await accumulator.resolve(at: captureDate)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard isActive else { return }
        synchronizeAccuracyAuthorization()
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            seedCachedLocation()
            manager.startUpdatingLocation()
        case .denied, .restricted:
            accumulator.reset()
            manager.stopUpdatingLocation()
        case .notDetermined:
            break
        @unknown default:
            accumulator.reset()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard isActive else { return }
        synchronizeAccuracyAuthorization()
        accumulator.update(locations, isFullAccuracy: manager.accuracyAuthorization == .fullAccuracy)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard isActive, let locationError = error as? CLError else { return }
        if locationError.code == .denied {
            accumulator.reset()
        }
    }

    private func seedCachedLocation() {
        guard isActive,
              manager.authorizationStatus == .authorizedAlways ||
                manager.authorizationStatus == .authorizedWhenInUse,
              let location = manager.location else { return }
        accumulator.update(
            [location],
            isFullAccuracy: manager.accuracyAuthorization == .fullAccuracy
        )
    }

    private func synchronizeAccuracyAuthorization() {
        let currentAuthorization = manager.accuracyAuthorization
        guard lastAccuracyAuthorization != currentAuthorization else { return }
        lastAccuracyAuthorization = currentAuthorization
        accumulator.discardSamples()
    }
}

private final class PhotoCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate {
#if DEBUG
    var diagnosticCapture: [String: Any] = [:]
#endif
    private let outputAspectRatio: CGFloat
    private let completion: (CapturedPhotoResource?) -> Void

    init(outputAspectRatio: CGFloat, completion: @escaping (CapturedPhotoResource?) -> Void) {
        self.outputAspectRatio = outputAspectRatio
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        print("[FirstgramCapture] didFinishProcessing error=\(String(describing: error))")
        guard let data = photo.fileDataRepresentation() else {
            print("[FirstgramCapture] no file data")
            DispatchQueue.main.async { self.completion(nil) }
            return
        }
        guard error == nil else {
            DispatchQueue.main.async { self.completion(nil) }
            return
        }
        let resource = CapturedPhotoResource.make(from: data, outputAspectRatio: outputAspectRatio)
#if DEBUG
        if let resource {
            let info = diagnosticCapture
            let ratio = outputAspectRatio
            DispatchQueue.global(qos: .utility).async {
                let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("FirstgramCameraDiagnostics", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try data.write(to: directory.appendingPathComponent("camera-original.jpg"))
                    try resource.data.write(to: directory.appendingPathComponent("firstgram-saved.\(resource.data.starts(with: [137, 80, 78, 71]) ? "png" : "jpg")"))
                    var details = info
                    let originalSize = UIImage(data: data)?.cgImage
                    details["originalPixels"] = [originalSize?.width ?? 0, originalSize?.height ?? 0]
                    details["savedPixels"] = [resource.image.cgImage?.width ?? 0, resource.image.cgImage?.height ?? 0]
                    details["requestedAspectRatio"] = ratio
                    details["crop"] = String(describing: PhotoFramingGeometry.centeredCropRect(
                        imageSize: CGSize(width: CGFloat(originalSize?.width ?? 0),
                                          height: CGFloat(originalSize?.height ?? 0)),
                        outputAspectRatio: ratio))
                    let json = try JSONSerialization.data(withJSONObject: details, options: [.prettyPrinted, .sortedKeys])
                    try json.write(to: directory.appendingPathComponent("capture.json"))
                } catch {
                    print("[FirstgramCapture] diagnostic write failed: \(error)")
                }
            }
        }
#endif
        DispatchQueue.main.async { self.completion(resource) }
    }
}

private final class ReferenceBoxIconView: UIView {
    var drawsFace = false {
        didSet { setNeedsDisplay() }
    }
    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.setStrokeColor((tintColor ?? .white).cgColor)
        context.setFillColor(UIColor.clear.cgColor)
        context.setLineWidth(2.2)

        let frame = bounds.insetBy(dx: 1.5, dy: 1.5)
        if drawsFace {
            context.setLineWidth(1.4)
            let face = frame.insetBy(dx: 0.5, dy: 1.5)
            UIBezierPath(ovalIn: face).stroke()
            context.setFillColor(tintColor.cgColor)
            for x in [face.minX + face.width * 0.3, face.minX + face.width * 0.7] {
                context.fillEllipse(in: CGRect(x: x - 0.8, y: face.minY + face.height * 0.32, width: 1.6, height: 1.6))
            }
            let features = UIBezierPath()
            features.move(to: CGPoint(x: face.midX, y: face.minY + face.height * 0.43))
            features.addLine(to: CGPoint(x: face.midX, y: face.minY + face.height * 0.57))
            features.move(to: CGPoint(x: face.minX + face.width * 0.28, y: face.minY + face.height * 0.7))
            features.addQuadCurve(to: CGPoint(x: face.minX + face.width * 0.72, y: face.minY + face.height * 0.7), controlPoint: CGPoint(x: face.midX, y: face.maxY - 1))
            features.stroke()
            return
        }
        let box = UIBezierPath(rect: frame)
        box.stroke()
        context.setLineWidth(1.4)
        context.setLineCap(.round)
        UIBezierPath(ovalIn: CGRect(x: frame.midX - 2, y: frame.minY + 3, width: 4, height: 4)).stroke()
        let person = UIBezierPath()
        person.move(to: CGPoint(x: frame.midX, y: frame.minY + 8))
        person.addLine(to: CGPoint(x: frame.midX, y: frame.maxY - 7))
        person.move(to: CGPoint(x: frame.minX + 3, y: frame.minY + 10))
        person.addLine(to: CGPoint(x: frame.maxX - 3, y: frame.minY + 10))
        person.move(to: CGPoint(x: frame.minX + 3, y: frame.maxY - 3))
        person.addLine(to: CGPoint(x: frame.midX, y: frame.maxY - 7))
        person.addLine(to: CGPoint(x: frame.maxX - 3, y: frame.maxY - 3))
        person.stroke()
    }
}

private final class AIAlignmentIconView: UIView {
    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        let title = "AI" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 14, weight: .bold),
            .foregroundColor: tintColor ?? .white
        ]
        let titleSize = title.size(withAttributes: attributes)
        title.draw(
            at: CGPoint(
                x: bounds.midX - titleSize.width / 2,
                y: bounds.midY - titleSize.height / 2 + 0.5
            ),
            withAttributes: attributes
        )
    }
}

private final class ReferenceFrameEditIconView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor((tintColor ?? CameraRenderView.brandGreen).cgColor)
        context.fill(bounds)

        // Cut the crop corners and wand out of the green tile so the photo
        // remains visible through the symbol.
        context.setBlendMode(.clear)
        context.setLineWidth(2)
        context.setLineCap(.square)
        context.setLineJoin(.miter)
        let frame = bounds.insetBy(dx: 10, dy: 10)
        let arm: CGFloat = 6
        for (x, y, dx, dy) in [
            (frame.minX, frame.minY, arm, arm),
            (frame.maxX, frame.minY, -arm, arm),
            (frame.minX, frame.maxY, arm, -arm),
            (frame.maxX, frame.maxY, -arm, -arm)
        ] {
            context.move(to: CGPoint(x: x + dx, y: y))
            context.addLine(to: CGPoint(x: x, y: y))
            context.addLine(to: CGPoint(x: x, y: y + dy))
        }
        context.strokePath()

        context.setLineWidth(3)
        context.setLineCap(.round)
        context.move(to: CGPoint(x: frame.minX + 6, y: frame.maxY - 6))
        context.addLine(to: CGPoint(x: frame.maxX - 6, y: frame.minY + 6))
        context.strokePath()

        context.setLineWidth(1.5)
        let sparkle = CGPoint(x: frame.minX + 7, y: frame.minY + 7)
        context.move(to: CGPoint(x: sparkle.x - 2, y: sparkle.y))
        context.addLine(to: CGPoint(x: sparkle.x + 2, y: sparkle.y))
        context.move(to: CGPoint(x: sparkle.x, y: sparkle.y - 2))
        context.addLine(to: CGPoint(x: sparkle.x, y: sparkle.y + 2))
        context.strokePath()
    }
}

private final class ReferenceResetAIIconView: UIView {
    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let color = tintColor ?? CameraRenderView.brandGreen
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(1.8)
        context.setLineCap(.round)

        let ringRect = bounds.insetBy(dx: 2.5, dy: 2.5)
        let ring = UIBezierPath(
            arcCenter: CGPoint(x: ringRect.midX, y: ringRect.midY),
            radius: ringRect.width / 2,
            startAngle: -.pi * 0.72,
            endAngle: .pi * 1.08,
            clockwise: true
        )
        ring.stroke()
        let arrow = UIBezierPath()
        arrow.move(to: CGPoint(x: ringRect.minX + 1, y: ringRect.minY + 7))
        arrow.addLine(to: CGPoint(x: ringRect.minX + 1, y: ringRect.minY + 1))
        arrow.addLine(to: CGPoint(x: ringRect.minX + 7, y: ringRect.minY + 1))
        arrow.stroke()

        let title = "AI" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 8.5, weight: .bold),
            .foregroundColor: color
        ]
        let titleSize = title.size(withAttributes: attributes)
        title.draw(
            at: CGPoint(
                x: bounds.midX - titleSize.width / 2,
                y: bounds.midY - titleSize.height / 2 + 0.5
            ),
            withAttributes: attributes
        )
    }
}

@MainActor
private final class ReferenceFrameEditorViewController: CameraOverlayViewController {
    private let onCommit: (CGRect, CGFloat) -> Void
    private let editorView: ReferenceFrameEditorView
    private let cancelButton = UIButton(type: .system)
    private let commitButton = UIButton(type: .system)
    private let rotationWheel = ReferenceRotationDialView()

    init(image: UIImage, initialFrame: CGRect, initialAngle: CGFloat, onCommit: @escaping (CGRect, CGFloat) -> Void) {
        self.onCommit = onCommit
        self.editorView = ReferenceFrameEditorView(
            image: image,
            initialFrame: PhotoFramingGeometry.clampedCropRect(initialFrame),
            initialAngle: initialAngle
        )
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        editorView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(editorView)
        rotationWheel.translatesAutoresizingMaskIntoConstraints = false
        rotationWheel.backgroundColor = UIColor.black.withAlphaComponent(0.76)
        rotationWheel.layer.cornerRadius = 18
        rotationWheel.clipsToBounds = true
        rotationWheel.onAngleChanged = { [weak self] angle in self?.editorView.setAngle(angle) }
        rotationWheel.setAngle(editorView.angle)
        view.addSubview(rotationWheel)

        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.tintColor = .white
        cancelButton.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        cancelButton.layer.cornerRadius = 22
        cancelButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        cancelButton.accessibilityIdentifier = "camera.reference.frame.cancel"
        cancelButton.addTarget(self, action: #selector(cancel), for: .touchUpInside)
        view.addSubview(cancelButton)

        commitButton.translatesAutoresizingMaskIntoConstraints = false
        commitButton.tintColor = CameraRenderView.brandGreen
        commitButton.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        commitButton.layer.cornerRadius = 22
        commitButton.setImage(UIImage(systemName: "checkmark"), for: .normal)
        commitButton.accessibilityIdentifier = "camera.reference.frame.commit"
        commitButton.addTarget(self, action: #selector(commit), for: .touchUpInside)
        view.addSubview(commitButton)

        NSLayoutConstraint.activate([
            editorView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            editorView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            editorView.topAnchor.constraint(equalTo: view.topAnchor),
            editorView.bottomAnchor.constraint(equalTo: rotationWheel.topAnchor, constant: -12),
            rotationWheel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            rotationWheel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -18),
            rotationWheel.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.78),
        rotationWheel.heightAnchor.constraint(equalToConstant: 156),
            cancelButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            cancelButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            cancelButton.widthAnchor.constraint(equalToConstant: 44),
            cancelButton.heightAnchor.constraint(equalTo: cancelButton.widthAnchor),
            commitButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            commitButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            commitButton.widthAnchor.constraint(equalToConstant: 44),
            commitButton.heightAnchor.constraint(equalTo: commitButton.widthAnchor)
        ])
    }

    @objc private func cancel() {
        dismiss(animated: true)
    }

    @objc private func commit() {
        let frame = editorView.normalizedFrame
        let angle = editorView.angle
        dismiss(animated: true) { [onCommit] in
            onCommit(frame, angle)
        }
    }
}

private final class ReferenceRotationDialView: UIView {
    var onAngleChanged: ((CGFloat) -> Void)?
    private var angle: CGFloat = 0
    private var startAngle: CGFloat = 0
    private var lastTick = -1
    private var lastHapticTime: CFTimeInterval = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setAngle(_ value: CGFloat) {
        angle = min(max(value, -180), 180)
        lastTick = Int(angle.rounded())
        setNeedsDisplay()
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began: startAngle = angle
        case .changed:
            let next = min(max(startAngle - gesture.translation(in: self).x / 2, -180), 180)
            angle = next
            let tick = Int(next.rounded())
            if tick != lastTick, CACurrentMediaTime() - lastHapticTime > 0.045 {
                lastTick = tick
                lastHapticTime = CACurrentMediaTime()
                UISelectionFeedbackGenerator().selectionChanged()
            }
            onAngleChanged?(angle)
            setNeedsDisplay()
        default: break
        }
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        guard bounds.width > 0, bounds.height > 0 else { return }
        let metrics = CameraZoomWheelGeometry.metrics(in: bounds)
        let center = metrics.center
        let outerRadius = metrics.outerRadius
        let currentTick = Int((angle + 180).rounded())
        let leftAngle = CGFloat.pi * 1.18
        let rightAngle = CGFloat.pi * 1.82
        let plate = UIBezierPath()
        plate.addArc(withCenter: center, radius: outerRadius, startAngle: leftAngle, endAngle: rightAngle, clockwise: true)
        plate.addArc(withCenter: center, radius: metrics.innerRadius, startAngle: rightAngle, endAngle: leftAngle, clockwise: false)
        plate.close()
        UIColor.black.withAlphaComponent(0.76).setFill()
        plate.fill()

        for degree in -180...180 {
            let tickIndex = degree + 180
            let tickAngle = -.pi / 2 + CGFloat(tickIndex - currentTick) / 360 * 2.15
            guard tickAngle >= leftAngle - 2 * .pi, tickAngle <= rightAngle - 2 * .pi else { continue }
            let major = degree.isMultiple(of: 10)
            let medium = degree.isMultiple(of: 5)
            let length: CGFloat = major ? 18 : (medium ? 12 : 7)
            context.setStrokeColor(UIColor.white.withAlphaComponent(major ? 0.92 : 0.48).cgColor)
            context.setLineWidth(major ? 1.7 : 1)
            context.move(to: CGPoint(x: center.x + cos(tickAngle) * (outerRadius - length),
                                     y: center.y + sin(tickAngle) * (outerRadius - length)))
            context.addLine(to: CGPoint(x: center.x + cos(tickAngle) * outerRadius,
                                        y: center.y + sin(tickAngle) * outerRadius))
            context.strokePath()
        }

        let pointer = UIBezierPath()
        pointer.move(to: CGPoint(x: bounds.midX, y: center.y - outerRadius + 12))
        pointer.addLine(to: CGPoint(x: bounds.midX - 4, y: center.y - outerRadius + 2))
        pointer.addLine(to: CGPoint(x: bounds.midX + 4, y: center.y - outerRadius + 2))
        pointer.close()
        CameraRenderView.brandPink.setFill()
        pointer.fill()

        let text = "\(Int(angle.rounded()))°"
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 17, weight: .bold),
            .foregroundColor: CameraRenderView.brandPink
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(at: CGPoint(x: bounds.midX - size.width / 2, y: center.y - outerRadius + 42), withAttributes: attributes)
    }
}

private final class ReferenceFrameEditorView: UIView {
    private enum Handle {
        case move
        case topLeft
        case topRight
        case bottomLeft
        case bottomRight
    }

    private let image: UIImage
    private(set) var normalizedFrame: CGRect
    private(set) var angle: CGFloat
    private var activeHandle: Handle?
    private var gestureStartFrame: CGRect = .zero
    private var lastTickSignature: [Int]?
    private var lastHapticTime: CFTimeInterval = 0

    init(image: UIImage, initialFrame: CGRect, initialAngle: CGFloat) {
        self.image = image
        self.normalizedFrame = PhotoFramingGeometry.clampedCropRect(initialFrame)
        self.angle = min(max(initialAngle, -180), 180)
        super.init(frame: .zero)
        backgroundColor = .black

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard image.size.width > 0, image.size.height > 0 else { return }
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let imageFrame = PhotoFramingGeometry.aspectFitFrame(imageSize: image.size, in: bounds)
        guard !imageFrame.isEmpty else { return }
        image.draw(in: imageFrame)
        let frame = mappedFrame(in: imageFrame)
        let color = CameraRenderView.brandGreen

        color.setStroke()
        let corners = editorCorners(in: imageFrame)
        let box = UIBezierPath()
        for (index, point) in corners.enumerated() {
            if index == 0 { box.move(to: point) } else { box.addLine(to: point) }
        }
        box.close()
        box.lineWidth = 2.8
        box.stroke()
        context.saveGState()
        context.translateBy(x: frame.midX, y: frame.midY)
        context.rotate(by: angle * .pi / 180)
        context.translateBy(x: -frame.midX, y: -frame.midY)
        drawTicks(for: frame, color: color)
        context.restoreGState()

        for point in corners {
            color.setFill()
            UIBezierPath(ovalIn: CGRect(x: point.x - 7, y: point.y - 7, width: 14, height: 14)).fill()
            UIColor.white.setStroke()
            let ring = UIBezierPath(ovalIn: CGRect(x: point.x - 7, y: point.y - 7, width: 14, height: 14))
            ring.lineWidth = 1.4
            ring.stroke()
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let imageFrame = PhotoFramingGeometry.aspectFitFrame(imageSize: image.size, in: bounds)
        guard !imageFrame.isEmpty else { return }
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began:
            activeHandle = handle(at: point, corners: editorCorners(in: imageFrame))
            guard activeHandle != nil else { return }
            gestureStartFrame = normalizedFrame
            lastTickSignature = tickSignature(for: normalizedFrame)
        case .changed:
            guard let activeHandle else { return }
            let translation = gesture.translation(in: self)
            var delta = translation
            let radians = -angle * .pi / 180
            delta = CGPoint(x: delta.x * cos(radians) - delta.y * sin(radians),
                            y: delta.x * sin(radians) + delta.y * cos(radians))
            delta.x /= imageFrame.width
            delta.y /= imageFrame.height
            let next = resizedFrame(
                from: gestureStartFrame,
                delta: delta,
                handle: activeHandle
            )
            normalizedFrame = PhotoFramingGeometry.fittingRotatedFrame(
                next, angle: angle, imageSize: image.size
            )
            emitTickHapticIfNeeded(for: next)
            setNeedsDisplay()
        case .ended, .cancelled, .failed:
            activeHandle = nil
            lastTickSignature = nil
        default:
            break
        }
    }

    private func mappedFrame(in imageFrame: CGRect) -> CGRect {
        CGRect(
            x: imageFrame.minX + normalizedFrame.minX * imageFrame.width,
            y: imageFrame.minY + normalizedFrame.minY * imageFrame.height,
            width: normalizedFrame.width * imageFrame.width,
            height: normalizedFrame.height * imageFrame.height
        )
    }

    func setAngle(_ next: CGFloat) {
        angle = min(max(next, -180), 180)
        normalizedFrame = PhotoFramingGeometry.fittingRotatedFrame(
            normalizedFrame, angle: angle, imageSize: image.size
        )
        setNeedsDisplay()
    }

    private func editorCorners(in imageFrame: CGRect) -> [CGPoint] {
        PhotoFramingGeometry.rotatedCorners(
            for: normalizedFrame, angle: angle * .pi / 180, imageSize: image.size
        ).map { CGPoint(x: imageFrame.minX + $0.x * imageFrame.width,
                        y: imageFrame.minY + $0.y * imageFrame.height) }
    }

    private func handle(at point: CGPoint, corners: [CGPoint]) -> Handle? {
        let radius: CGFloat = 30
        let handles: [(Handle, CGPoint)] = zip([Handle.topLeft, .topRight, .bottomRight, .bottomLeft], corners).map { ($0, $1) }
        if let hit = handles.first(where: { hypot($0.1.x - point.x, $0.1.y - point.y) <= radius }) {
            return hit.0
        }
        let path = UIBezierPath()
        for (index, corner) in corners.enumerated() {
            if index == 0 { path.move(to: corner) } else { path.addLine(to: corner) }
        }
        path.close()
        return path.bounds.insetBy(dx: -12, dy: -12).contains(point) ? .move : nil
    }

    private func resizedFrame(from start: CGRect, delta: CGPoint, handle: Handle) -> CGRect {
        let minimum: CGFloat = 0.05
        var minX = start.minX
        var minY = start.minY
        var maxX = start.maxX
        var maxY = start.maxY
        switch handle {
        case .move:
            let width = start.width
            let height = start.height
            minX = min(max(start.minX + delta.x, 0), 1 - width)
            minY = min(max(start.minY + delta.y, 0), 1 - height)
            return CGRect(x: minX, y: minY, width: width, height: height)
        case .topLeft:
            minX = min(max(start.minX + delta.x, 0), start.maxX - minimum)
            minY = min(max(start.minY + delta.y, 0), start.maxY - minimum)
        case .topRight:
            maxX = min(max(start.maxX + delta.x, start.minX + minimum), 1)
            minY = min(max(start.minY + delta.y, 0), start.maxY - minimum)
        case .bottomLeft:
            minX = min(max(start.minX + delta.x, 0), start.maxX - minimum)
            maxY = min(max(start.maxY + delta.y, start.minY + minimum), 1)
        case .bottomRight:
            maxX = min(max(start.maxX + delta.x, start.minX + minimum), 1)
            maxY = min(max(start.maxY + delta.y, start.minY + minimum), 1)
        }
        return PhotoFramingGeometry.clampedCropRect(
            CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        )
    }

    private func handlePoints(for frame: CGRect) -> [CGPoint] {
        [
            CGPoint(x: frame.minX, y: frame.minY),
            CGPoint(x: frame.maxX, y: frame.minY),
            CGPoint(x: frame.minX, y: frame.maxY),
            CGPoint(x: frame.maxX, y: frame.maxY)
        ]
    }

    private func drawTicks(for frame: CGRect, color: UIColor) {
        color.setStroke()
        for index in 1..<20 {
            let fraction = CGFloat(index) / 20
            let topX = frame.minX + frame.width * fraction
            let leftY = frame.minY + frame.height * fraction
            let tick = UIBezierPath()
            tick.move(to: CGPoint(x: topX, y: frame.minY))
            tick.addLine(to: CGPoint(x: topX, y: frame.minY + 5))
            tick.move(to: CGPoint(x: topX, y: frame.maxY))
            tick.addLine(to: CGPoint(x: topX, y: frame.maxY - 5))
            tick.move(to: CGPoint(x: frame.minX, y: leftY))
            tick.addLine(to: CGPoint(x: frame.minX + 5, y: leftY))
            tick.move(to: CGPoint(x: frame.maxX, y: leftY))
            tick.addLine(to: CGPoint(x: frame.maxX - 5, y: leftY))
            tick.lineWidth = index.isMultiple(of: 5) ? 1.8 : 1.1
            tick.stroke()
        }
    }

    private func tickSignature(for frame: CGRect) -> [Int] {
        [frame.minX, frame.minY, frame.maxX, frame.maxY].map { Int(($0 * 20).rounded()) }
    }

    private func emitTickHapticIfNeeded(for frame: CGRect) {
        let signature = tickSignature(for: frame)
        guard signature != lastTickSignature else { return }
        lastTickSignature = signature
        let now = CACurrentMediaTime()
        guard now - lastHapticTime >= 0.08 else { return }
        lastHapticTime = now
        UISelectionFeedbackGenerator().selectionChanged()
    }
}

private final class ReferencePersonPickerViewController: CameraOverlayViewController {
    let image: UIImage
    private(set) var candidates: [HumanFrame]
    let onSave: (() -> Void)?
    let onEdit: (() -> Void)?
    let onReset: (() -> Void)?
    var onTap: ((CGPoint, Int?) -> Void)?

    private let imageView = ReferenceFaceImageView(frame: .zero)
    private let overlayView: ReferenceCandidateOverlayView
    private let hintLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    private let editButton = UIButton(type: .custom)
    private let resetButton = UIButton(type: .custom)
    private let saveButton = UIButton(type: .system)
    private let activityIndicator = UIActivityIndicatorView(style: .medium)
    private var defaultHint: String { String(localized: "camera.reference.select_hint") }

    init(
        image: UIImage,
        candidates: [HumanFrame],
        faceBoxes: [HumanFaceFrame] = [],
        selectedIndex: Int? = nil,
        horizonAngle: CGFloat? = nil,
        onSave: (() -> Void)? = nil,
        onEdit: (() -> Void)? = nil,
        onReset: (() -> Void)? = nil
    ) {
        self.image = image
        self.candidates = candidates
        self.imageView.faceBoxes = faceBoxes
        self.onSave = onSave
        self.onEdit = onEdit
        self.onReset = onReset
        self.overlayView = ReferenceCandidateOverlayView(
            imageSize: image.size,
            candidates: candidates,
            selectedIndex: selectedIndex,
            horizonAngle: horizonAngle
        )
        super.init(nibName: nil, bundle: nil)
    }

    func setFaceBoxes(_ boxes: [HumanFaceFrame]) { imageView.faceBoxes = boxes }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.92)

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.image = image
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        view.addSubview(imageView)

        overlayView.translatesAutoresizingMaskIntoConstraints = false
        overlayView.onTap = { [weak self] point, index in
            self?.onTap?(point, index)
        }
        overlayView.onAccessibilityCandidate = { [weak self] index in
            guard let self, self.candidates.indices.contains(index) else { return }
            let frame = self.candidates[index]
            self.onTap?(
                CGPoint(x: frame.boundingBox.midX, y: frame.boundingBox.midY),
                index
            )
        }
        view.addSubview(overlayView)

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.tintColor = .white
        closeButton.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        closeButton.layer.cornerRadius = 22
        closeButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        closeButton.accessibilityLabel = String(localized: "Close")
        closeButton.addTarget(self, action: #selector(close), for: .touchUpInside)
        view.addSubview(closeButton)

        if let onEdit {
            editButton.translatesAutoresizingMaskIntoConstraints = false
            editButton.backgroundColor = .clear
            editButton.accessibilityIdentifier = "camera.reference.frame.edit"
            editButton.addAction(UIAction { _ in onEdit() }, for: .touchUpInside)
            let icon = ReferenceFrameEditIconView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.isUserInteractionEnabled = false
            icon.tintColor = CameraRenderView.brandGreen
            editButton.addSubview(icon)
            view.addSubview(editButton)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: editButton.leadingAnchor),
                icon.trailingAnchor.constraint(equalTo: editButton.trailingAnchor),
                icon.topAnchor.constraint(equalTo: editButton.topAnchor),
                icon.bottomAnchor.constraint(equalTo: editButton.bottomAnchor)
            ])
        }
        if let onReset {
            resetButton.translatesAutoresizingMaskIntoConstraints = false
            resetButton.backgroundColor = UIColor.black.withAlphaComponent(0.62)
            resetButton.layer.cornerRadius = 22
            resetButton.accessibilityIdentifier = "camera.reference.frame.reset"
            resetButton.addAction(UIAction { _ in onReset() }, for: .touchUpInside)
            let icon = ReferenceResetAIIconView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.isUserInteractionEnabled = false
            icon.tintColor = CameraRenderView.brandGreen
            resetButton.addSubview(icon)
            view.addSubview(resetButton)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: resetButton.leadingAnchor, constant: 9),
                icon.trailingAnchor.constraint(equalTo: resetButton.trailingAnchor, constant: -9),
                icon.topAnchor.constraint(equalTo: resetButton.topAnchor, constant: 9),
                icon.bottomAnchor.constraint(equalTo: resetButton.bottomAnchor, constant: -9)
            ])
        }

        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.text = defaultHint
        hintLabel.textColor = .white
        hintLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        hintLabel.textAlignment = .center
        hintLabel.numberOfLines = 2
        hintLabel.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        hintLabel.layer.cornerRadius = 17
        hintLabel.clipsToBounds = true
        view.addSubview(hintLabel)

        activityIndicator.translatesAutoresizingMaskIntoConstraints = false
        activityIndicator.color = CameraRenderView.brandPink
        activityIndicator.hidesWhenStopped = true
        view.addSubview(activityIndicator)

        if onSave != nil {
            saveButton.translatesAutoresizingMaskIntoConstraints = false
            saveButton.tintColor = CameraRenderView.brandPink
            saveButton.backgroundColor = UIColor.black.withAlphaComponent(0.62)
            saveButton.layer.cornerRadius = 22
            saveButton.setImage(UIImage(systemName: "bookmark.fill"), for: .normal)
            saveButton.accessibilityLabel = String(localized: "a11y.reference.save")
            saveButton.addTarget(self, action: #selector(saveReference), for: .touchUpInside)
            view.addSubview(saveButton)
        }

        var constraints: [NSLayoutConstraint] = [
            imageView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            imageView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            imageView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            imageView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -80),
            overlayView.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
            overlayView.topAnchor.constraint(equalTo: imageView.topAnchor),
            overlayView.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
            closeButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            closeButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            closeButton.widthAnchor.constraint(equalToConstant: 44),
            closeButton.heightAnchor.constraint(equalTo: closeButton.widthAnchor),
            hintLabel.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            hintLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
            hintLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 34),
            hintLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 208),
            hintLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            activityIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            activityIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ]
        if onEdit != nil {
            constraints += [
                editButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
                editButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
                editButton.widthAnchor.constraint(equalToConstant: 44),
                editButton.heightAnchor.constraint(equalTo: editButton.widthAnchor)
            ]
        }
        if onReset != nil {
            constraints += [
                resetButton.leadingAnchor.constraint(
                    equalTo: onEdit != nil ? editButton.trailingAnchor : view.safeAreaLayoutGuide.leadingAnchor,
                    constant: onEdit != nil ? 8 : 20
                ),
                resetButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
                resetButton.widthAnchor.constraint(equalToConstant: 44),
                resetButton.heightAnchor.constraint(equalTo: resetButton.widthAnchor)
            ]
        }
        if onSave != nil {
            constraints += [
                saveButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
                saveButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20),
                saveButton.widthAnchor.constraint(equalToConstant: 44),
                saveButton.heightAnchor.constraint(equalTo: saveButton.widthAnchor)
            ]
        }
        NSLayoutConstraint.activate(constraints)
    }

    func updateCandidates(_ frames: [HumanFrame], selectedIndex: Int?) {
        candidates = frames
        overlayView.updateCandidates(frames, selectedIndex: selectedIndex)
    }

    func setHorizonAngle(_ angle: CGFloat?) {
        overlayView.horizonAngle = angle
    }

    func showProcessing() {
        overlayView.isUserInteractionEnabled = false
        activityIndicator.startAnimating()
        hintLabel.text = String(localized: "camera.reference.detecting")
    }

    func showDetectionFailure() {
        overlayView.isUserInteractionEnabled = true
        activityIndicator.stopAnimating()
        hintLabel.text = String(localized: "camera.reference.no_person")
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self, self.presentedViewController == nil else { return }
            self.hintLabel.text = self.defaultHint
        }
    }

    func finishSelection() {
        overlayView.isUserInteractionEnabled = false
        activityIndicator.stopAnimating()
        hintLabel.text = String(localized: "camera.reference.locked")
        UIView.animate(withDuration: 0.25, delay: 0.15, options: [.curveEaseIn]) {
            self.view.alpha = 0
        } completion: { _ in
            self.dismiss(animated: false)
        }
    }

    @objc private func close() { dismiss(animated: true) }

    @objc private func saveReference() {
        onSave?()
        dismiss(animated: true)
    }
}

final class ReferenceCandidateOverlayView: UIView {
    let imageSize: CGSize
    private(set) var candidates: [HumanFrame]
    private(set) var selectedIndex: Int?
    var horizonAngle: CGFloat? { didSet { setNeedsDisplay() } }
    var onTap: ((CGPoint, Int?) -> Void)?
    var onAccessibilityCandidate: ((Int) -> Void)?
    private var accessibilityActionIndices: [ObjectIdentifier: Int] = [:]

    init(imageSize: CGSize, candidates: [HumanFrame], selectedIndex: Int? = nil, horizonAngle: CGFloat? = nil) {
        self.imageSize = imageSize
        self.candidates = candidates
        self.selectedIndex = selectedIndex
        self.horizonAngle = horizonAngle
        super.init(frame: .zero)
        backgroundColor = .clear
        isUserInteractionEnabled = true
        isAccessibilityElement = true
        accessibilityTraits = .image
        accessibilityLabel = String(localized: "camera.reference_picture")
        accessibilityHint = String(localized: "camera.reference.select_hint")
        rebuildCandidateActions()
        NotificationCenter.default.addObserver(
            self, selector: #selector(themeDidChange), name: AppThemeStore.didChange, object: nil
        )
    }

    func updateCandidates(_ frames: [HumanFrame], selectedIndex: Int?) {
        candidates = frames
        self.selectedIndex = selectedIndex
        rebuildCandidateActions()
        setNeedsDisplay()
    }

    private func rebuildCandidateActions() {
        accessibilityActionIndices.removeAll()
        let actions = candidates.indices.map { index in
            let label = String(localized: "camera.reference.select_person")
            let name = "\(label) \(index + 1)"
            let action = UIAccessibilityCustomAction(
                name: name,
                target: self,
                selector: #selector(accessibilitySelectCandidate(_:))
            )
            accessibilityActionIndices[ObjectIdentifier(action)] = index
            return action
        }
        accessibilityCustomActions = actions
    }

    @objc private func themeDidChange() {
        setNeedsDisplay()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        guard imageSize.width > 0, imageSize.height > 0 else { return }
        for index in candidates.indices {
            let path = candidatePath(at: index)
            let isSelected = selectedIndex == index
            CameraRenderView.brandGreen
                .withAlphaComponent(isSelected ? 0.98 : 0.72)
                .setStroke()
            path.lineWidth = isSelected ? 4 : 2.5
            path.stroke()
        }
    }

    func candidatePath(at index: Int) -> UIBezierPath {
        guard candidates.indices.contains(index) else { return UIBezierPath() }
        let imageFrame = PhotoFramingGeometry.aspectFitFrame(imageSize: imageSize, in: bounds)
        return ReferenceGuideGeometry.path(for: candidates[index], viewport: imageFrame, aspectFit: true, angle: horizonAngle)
    }

    func candidateIndex(at point: CGPoint) -> Int? {
        candidates.indices.filter { candidatePath(at: $0).contains(point) }.min {
            let lhs = candidates[$0].boundingBox
            let rhs = candidates[$1].boundingBox
            return lhs.width * lhs.height < rhs.width * rhs.height
        }
    }

    @objc private func accessibilitySelectCandidate(_ action: UIAccessibilityCustomAction) -> Bool {
        guard let index = accessibilityActionIndices[ObjectIdentifier(action)] else { return false }
        onAccessibilityCandidate?(index)
        return true
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        let imageFrame = PhotoFramingGeometry.aspectFitFrame(imageSize: imageSize, in: bounds)
        let location = touch.location(in: self)
        guard imageFrame.contains(location), imageFrame.width > 0, imageFrame.height > 0 else { return }
        let point = CGPoint(
            x: (location.x - imageFrame.minX) / imageFrame.width,
            y: (location.y - imageFrame.minY) / imageFrame.height
        )
        onTap?(point, candidateIndex(at: location) ?? ReferenceTargetSelectionPolicy.index(for: point, in: candidates))
    }
}


// Each accepted top-control tap is one playback request: rigid first, then an
// optional silent AI charge. Never overlap UIKit and Core Haptics for this gesture.
@MainActor
protocol CameraControlHapticPlayback: AnyObject {
    func start(completion: @escaping (Error?) -> Void)
    func play(charging: Bool) throws
    func cancel()
}

@MainActor
private final class CoreCameraControlHapticPlayback: CameraControlHapticPlayback {
    private let engine: CHHapticEngine
    private var player: CHHapticPatternPlayer?

    init() throws {
        engine = try CHHapticEngine()
        engine.playsHapticsOnly = true
        engine.isAutoShutdownEnabled = true
        // Idle/interruption callbacks must not cancel a newer tap. Start the
        // engine and create a fresh player for every request, including after reset.
    }

    func start(completion: @escaping (Error?) -> Void) {
        engine.start(completionHandler: completion)
    }

    func play(charging: Bool) throws {
        let pattern = try charging ? CameraControlHaptics.chargingPattern() : CameraControlHaptics.rigidPattern()
        let next = try engine.makePlayer(with: pattern)
        try next.start(atTime: CHHapticTimeImmediate)
        player = next
        // Release the engine after the AI charge so subsequent UIKit controls
        // do not inherit a running Core Haptics audio session.
        engine.notifyWhenPlayersFinished { _ in .stopEngine }
    }

    func cancel() {
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = nil
        engine.stop(completionHandler: nil)
    }
}

@MainActor
final class CameraControlHaptics {
    private var playback: CameraControlHapticPlayback?
    private var generation = 0
    private let makePlayback: () throws -> CameraControlHapticPlayback
    private let fallback: () -> Void

    init(
        makePlayback: (() throws -> CameraControlHapticPlayback)? = nil,
        fallback: (() -> Void)? = nil
    ) {
        self.makePlayback = makePlayback ?? { try CoreCameraControlHapticPlayback() }
        let rigid = UIImpactFeedbackGenerator(style: .rigid)
        self.fallback = fallback ?? {
            rigid.prepare()
            rigid.impactOccurred()
            rigid.prepare()
        }
    }

    private static func rigidEvent() -> CHHapticEvent {
        CHHapticEvent(eventType: .hapticTransient, parameters: [
            .init(parameterID: .hapticIntensity, value: 1),
            .init(parameterID: .hapticSharpness, value: 1)
        ], relativeTime: 0)
    }

    static func rigidPattern() throws -> CHHapticPattern {
        try CHHapticPattern(events: [rigidEvent()], parameters: [])
    }

    static func chargingPattern() throws -> CHHapticPattern {
        let charge = CHHapticEvent(eventType: .hapticContinuous, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.2)
        ], relativeTime: 0.06, duration: 0.42)
        let finish = CHHapticEvent(eventType: .hapticTransient, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.9)
        ], relativeTime: 0.52)
        let intensity = CHHapticParameterCurve(parameterID: .hapticIntensityControl, controlPoints: [
            .init(relativeTime: 0.06, value: 0.15),
            .init(relativeTime: 0.24, value: 0.4),
            .init(relativeTime: 0.44, value: 1),
            .init(relativeTime: 0.52, value: 1)
        ], relativeTime: 0)
        let sharpness = CHHapticParameterCurve(parameterID: .hapticSharpnessControl, controlPoints: [
            .init(relativeTime: 0, value: 0),
            .init(relativeTime: 0.48, value: 0.65)
        ], relativeTime: 0)
        return try CHHapticPattern(events: [rigidEvent(), charge, finish], parameterCurves: [intensity, sharpness])
    }


    func tap(charging: Bool) {
        cancel()
        let request = generation
        do {
            let active: CameraControlHapticPlayback
            if let playback { active = playback }
            else {
                active = try makePlayback()
                playback = active
            }
            active.start { [weak self, weak active] error in
                Task { @MainActor in
                    guard let self, let active, self.generation == request,
                          self.playback === active else { return }
                    do {
                        if let error { throw error }
                        try active.play(charging: charging)
                    } catch {
                        active.cancel()
                        self.playback = nil
                        self.fallback()
                    }
                }
            }
        } catch {
            playback = nil
            fallback()
        }
    }

    func cancel() {
        generation &+= 1
        playback?.cancel()
        playback = nil
    }
}
