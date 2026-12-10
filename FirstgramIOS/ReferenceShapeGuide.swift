enum ReferenceAnalysisPolicy {
    static func runsLiveHumanDetection(for mode: ReferenceAnalysisMode) -> Bool {
        mode == .humanBoxes
    }

    static func runsAutomaticAlignment(for mode: ReferenceAnalysisMode) -> Bool {
        mode == .humanBoxes
    }
}

enum ManualReferenceGuidanceMode: Int, CaseIterable {
    case box, mask, none
}

struct CameraDetectionSettings: Equatable {
    var faceDetectionEnabled: Bool
    private(set) var manualGuidanceMode: ManualReferenceGuidanceMode
    private(set) var aiZoomEnabled: Bool

    // AI's body detector is independent of the manual overlay selection.
    var boxDetectionEnabled: Bool { aiZoomEnabled || manualGuidanceMode == .box }
    var needsForegroundMask: Bool { aiZoomEnabled || manualGuidanceMode == .mask }

    // Box and None analyze the reference without a mask, so switching to Mask
    // or AI later must reload that reference with one.
    func requiresForegroundMaskReload(referenceMaskRequested: Bool) -> Bool {
        needsForegroundMask && !referenceMaskRequested
    }

    init(faceDetectionEnabled: Bool = false,
         manualGuidanceMode: ManualReferenceGuidanceMode = .mask,
         aiZoomEnabled: Bool = false) {
        self.faceDetectionEnabled = faceDetectionEnabled
        self.manualGuidanceMode = manualGuidanceMode
        self.aiZoomEnabled = aiZoomEnabled
    }

    init(faceDetectionEnabled: Bool, boxDetectionEnabled: Bool, aiZoomEnabled: Bool) {
        self.init(faceDetectionEnabled: faceDetectionEnabled,
                  manualGuidanceMode: boxDetectionEnabled ? .box : .none,
                  aiZoomEnabled: aiZoomEnabled)
    }

    static let rearDefault = CameraDetectionSettings()
    static let frontDefault = CameraDetectionSettings()

    mutating func setAIZoomEnabled(_ enabled: Bool) {
        if aiZoomEnabled && !enabled { manualGuidanceMode = .mask }
        aiZoomEnabled = enabled
    }

    mutating func setManualGuidanceMode(_ mode: ManualReferenceGuidanceMode) {
        guard !aiZoomEnabled else { return }
        manualGuidanceMode = mode
    }

    mutating func setBoxDetectionEnabled(_ enabled: Bool) {
        setManualGuidanceMode(enabled ? .box : .none)
    }

    mutating func setFaceDetectionEnabled(_ enabled: Bool) {
        faceDetectionEnabled = enabled
    }
}

struct CameraDetectionSettingsStore: Equatable {
    private var rear = CameraDetectionSettings.rearDefault
    private var front = CameraDetectionSettings.frontDefault

    func settings(for facing: CameraFacing) -> CameraDetectionSettings {
        facing == .front ? front : rear
    }

    mutating func update(
        for facing: CameraFacing,
        _ update: (inout CameraDetectionSettings) -> Void
    ) {
        if facing == .front {
            update(&front)
        } else {
            update(&rear)
        }
    }

    mutating func reset() {
        rear = .rearDefault
        front = .frontDefault
    }
}

enum CameraFacing: Equatable {
    case rear
    case front

    var toggled: CameraFacing {
        self == .rear ? .front : .rear
    }

    var showsReferenceGuidance: Bool { self == .rear }
}

enum CameraModePolicy {
    static func effectiveAnalysisMode(
        selectedMode: ReferenceAnalysisMode?,
        facing: CameraFacing
    ) -> ReferenceAnalysisMode {
        return selectedMode ?? .humanBoxes
    }

    static func runsFeatureExtraction(
        facing: CameraFacing,
        analysisMode: ReferenceAnalysisMode,
        boxDetectionEnabled: Bool,
        aiZoomEnabled: Bool = false
    ) -> Bool {
        guard boxDetectionEnabled || aiZoomEnabled else { return false }
        if facing == .front { return true }
        return facing.showsReferenceGuidance && ReferenceAnalysisPolicy.runsLiveHumanDetection(for: analysisMode)
    }
}

struct CameraControlState: Equatable {
    let isCameraActive: Bool
    let isSessionConfigured: Bool
    let isSessionRunning: Bool
    let isCapturingPhoto: Bool
    let isPreviewActive: Bool
    let isSwitchingCamera: Bool
    let isPresentingOverlay: Bool

    var allowsCapture: Bool {
        isCameraActive &&
            isSessionConfigured &&
            isSessionRunning &&
            !isCapturingPhoto &&
            !isPreviewActive &&
            !isSwitchingCamera &&
            !isPresentingOverlay
    }

    var allowsCameraFlip: Bool {
        allowsCapture
    }
}

enum CameraHardwareCapturePhase: Equatable {
    case began
    case ended
    case cancelled

    var triggersCapture: Bool {
        self == .ended
    }
}

struct ReferenceAnalysisGeneration {
    private(set) var current = 0

    mutating func advance() -> Int {
        current += 1
        return current
    }

    func accepts(_ generation: Int) -> Bool {
        generation == current
    }
}
