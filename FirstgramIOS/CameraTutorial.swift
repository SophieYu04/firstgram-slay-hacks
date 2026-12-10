import CoreMotion
import SwiftUI
import UIKit

enum CameraTutorialStorage {
    static let suppressAutomaticPresentationKey =
        "app.firstgram.camera-tutorial.suppress-automatic.v2"
}

// Owned by the app root, so camera entry and account changes cannot re-arm it.
struct CameraTutorialPresentationPolicy {
    private(set) var hasRequestedThisLaunch = false
    private(set) var isPending = false

    mutating func alignmentChanged(isEnabled: Bool, suppressesAutomaticPresentation: Bool) {
        guard isEnabled else { isPending = false; return }
        guard !hasRequestedThisLaunch else { return }
        hasRequestedThisLaunch = true
        isPending = !suppressesAutomaticPresentation
    }

    mutating func didPresent() { isPending = false }
}

struct TutorialMotionSample: Equatable {
    let roll: Double
    let pitch: Double
    let timestamp: TimeInterval
}

protocol TutorialMotionSource: AnyObject {
    var isAvailable: Bool { get }
    func start(_ handler: @escaping (TutorialMotionSample) -> Void)
    func stop()
}

final class CoreMotionTutorialMotionSource: TutorialMotionSource {
    private let manager = CMMotionManager()

    var isAvailable: Bool { manager.isDeviceMotionAvailable }

    func start(_ handler: @escaping (TutorialMotionSample) -> Void) {
        stop()
        guard isAvailable else { return }

        manager.deviceMotionUpdateInterval = 1 / 60
        manager.startDeviceMotionUpdates(to: .main) { motion, _ in
            guard let motion else { return }
            handler(
                TutorialMotionSample(
                    roll: motion.attitude.roll,
                    pitch: motion.attitude.pitch,
                    timestamp: motion.timestamp
                )
            )
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
    }

    deinit {
        manager.stopDeviceMotionUpdates()
    }
}

#if DEBUG
final class DebugTutorialMotionSource: TutorialMotionSource {
    private var task: Task<Void, Never>?

    var isAvailable: Bool { true }

    func start(_ handler: @escaping (TutorialMotionSample) -> Void) {
        stop()
        task = Task { @MainActor in
            let start = ProcessInfo.processInfo.systemUptime
            handler(TutorialMotionSample(roll: 0, pitch: 0, timestamp: start))

            for frame in 1...90 {
                do {
                    try await Task.sleep(nanoseconds: 16_666_667)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }

                let progress = min(1, Double(frame) / 75)
                handler(
                    TutorialMotionSample(
                        roll: sin(Double(frame) / 8) * 0.10,
                        pitch: progress * (TutorialAlignmentModel.initialTopOffset
                            / TutorialAlignmentModel.motionSensitivity),
                        timestamp: start + Double(frame) / 60
                    )
                )
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    deinit {
        task?.cancel()
    }
}
#endif

enum TutorialMotionSourceFactory {
    static func make() -> TutorialMotionSource {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-cameraTutorialMockMotion") {
            return DebugTutorialMotionSource()
        }
#endif
        return CoreMotionTutorialMotionSource()
    }
}

final class TutorialMotionController: ObservableObject {
    private let source: TutorialMotionSource

    init(source: TutorialMotionSource = TutorialMotionSourceFactory.make()) {
        self.source = source
    }

    var isAvailable: Bool { source.isAvailable }

    func start(_ handler: @escaping (TutorialMotionSample) -> Void) {
        source.start(handler)
    }

    func stop() {
        source.stop()
    }

    deinit {
        source.stop()
    }
}

struct TutorialAlignmentModel: Equatable {
    enum Phase: Equatable {
        case active
        case snapping
        case completed
    }

    static let motionSensitivity = 0.90
    static let initialTopOffset = 0.12
    static let horizontalLimit = 0.18
    static let minimumVerticalOffset = -0.08
    static let maximumVerticalOffset = 0.18
    static let alignmentTolerance = 0.04
    static let alignmentHoldDuration: TimeInterval = 0.12

    private(set) var normalizedHorizontalOffset = 0.0
    private(set) var normalizedTopOffset = Self.initialTopOffset
    private(set) var phase: Phase = .active

    private var baselineRoll: Double?
    private var baselinePitch: Double?
    private var alignedSince: TimeInterval?

    var isCompleted: Bool { phase == .completed }
    var acceptsMotion: Bool { phase == .active }

    @discardableResult
    mutating func update(with sample: TutorialMotionSample) -> Bool {
        guard acceptsMotion else { return false }

        guard let baselineRoll, let baselinePitch else {
            self.baselineRoll = sample.roll
            self.baselinePitch = sample.pitch
            return false
        }

        let rollDelta = sample.roll - baselineRoll
        let pitchDelta = sample.pitch - baselinePitch
        normalizedHorizontalOffset = clamp(
            rollDelta * Self.motionSensitivity,
            minimum: -Self.horizontalLimit,
            maximum: Self.horizontalLimit
        )
        normalizedTopOffset = clamp(
            Self.initialTopOffset - pitchDelta * Self.motionSensitivity,
            minimum: Self.minimumVerticalOffset,
            maximum: Self.maximumVerticalOffset
        )

        if abs(normalizedTopOffset) <= Self.alignmentTolerance {
            if let alignedSince,
               sample.timestamp - alignedSince >= Self.alignmentHoldDuration {
                normalizedTopOffset = 0
                phase = .completed
                return true
            }
            if alignedSince == nil {
                alignedSince = sample.timestamp
            }
        } else {
            alignedSince = nil
        }

        return false
    }

    mutating func beginFallbackAlignment() {
        guard phase == .active else { return }
        phase = .snapping
        normalizedTopOffset = 0
        alignedSince = nil
    }

    mutating func finishFallbackAlignment() {
        guard phase == .snapping else { return }
        normalizedTopOffset = 0
        phase = .completed
    }

    private func clamp(_ value: Double, minimum: Double, maximum: Double) -> Double {
        min(max(value, minimum), maximum)
    }
}

enum TutorialCameraDemoTiming {
    static let initialHold: UInt64 = 800_000_000
    static let transition: UInt64 = 300_000_000
    static let angleTransition: UInt64 = 180_000_000
    static let postActionHold: UInt64 = 800_000_000
    static let endpointHold: UInt64 = 1_600_000_000
}

enum TutorialCaptureDemoPhase: Equatable {
    case idle
    case shutterCue
    case afterShot
    case compareCue
    case comparison
}

struct TutorialCaptureDemoSequence {
    static func next(after phase: TutorialCaptureDemoPhase) -> TutorialCaptureDemoPhase {
        switch phase {
        case .idle: return .shutterCue
        case .shutterCue: return .afterShot
        case .afterShot: return .compareCue
        case .compareCue: return .comparison
        case .comparison: return .idle
        }
    }
}

enum TutorialCaptureControlAnchor {
    static let shutter = CGPoint(x: 0.50, y: 0.931)
    static let compare = CGPoint(x: 0.885, y: 0.931)
}

enum CameraTutorialStep: Int, CaseIterable, Identifiable, Hashable {
    case chooseReference
    case alignFrame
    case adjustSize
    case adjustAngle
    case capture

    var id: Int { rawValue }

    var visualAspectRatio: CGFloat {
        switch self {
        case .chooseReference:
            return 1179 / 2087
        case .alignFrame, .adjustSize:
            return 1178 / 2015
        case .adjustAngle, .capture:
            return 964 / 1644
        }
    }

    var titleKey: LocalizedStringKey? {
        switch self {
        case .chooseReference: return "tutorial.choose_reference.title"
        case .alignFrame: return nil
        case .adjustSize: return "tutorial.adjust_size.title"
        case .adjustAngle: return nil
        case .capture: return "tutorial.capture.title"
        }
    }

    var bodyKey: LocalizedStringKey? {
        switch self {
        case .chooseReference: return "tutorial.choose_reference.body"
        case .alignFrame: return nil
        case .adjustSize: return nil
        case .adjustAngle: return nil
        case .capture: return "tutorial.capture.body"
        }
    }
}

struct CameraTutorialView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(CameraTutorialStorage.suppressAutomaticPresentationKey)
    private var suppressesAutomaticPresentation = false
    @State private var step: CameraTutorialStep
    @State private var alignmentModel = TutorialAlignmentModel()
    @State private var isAlignmentFallbackVisible = false
    @State private var fallbackCompletionTask: Task<Void, Never>?

    init(initialStep: CameraTutorialStep = .chooseReference) {
        _step = State(initialValue: initialStep)
    }

    var body: some View {
        GeometryReader { geometry in
            let hasBelowVisualCopy = step.titleKey != nil || step.bodyKey != nil
            let visualHeight = max(
                280,
                min(
                    hasBelowVisualCopy ? 522 : 598,
                    geometry.size.height - (hasBelowVisualCopy ? 330 : 254)
                )
            )

            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 12) {
                    topBar

                    TabView(selection: $step) {
                        ForEach(CameraTutorialStep.allCases) { tutorialStep in
                            CameraTutorialVisual(
                                step: tutorialStep,
                                isActive: step == tutorialStep,
                                alignmentModel: $alignmentModel
                            )
                                .aspectRatio(
                                    tutorialStep.visualAspectRatio,
                                    contentMode: .fit
                                )
                                .frame(
                                    maxWidth: geometry.size.width - 36,
                                    maxHeight: visualHeight
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .tag(tutorialStep)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .scrollDisabled(isAlignmentBlocked)
                    .frame(height: visualHeight)

                    if step.titleKey != nil || step.bodyKey != nil {
                        VStack(alignment: .leading, spacing: 7) {
                            if let titleKey = step.titleKey {
                                Text(titleKey)
                                    .font(.system(size: 24, weight: .bold))
                                    .foregroundStyle(.white)
                            }

                            if let bodyKey = step.bodyKey {
                                Text(bodyKey)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(
                            maxWidth: .infinity,
                            minHeight: 76,
                            alignment: .topLeading
                        )
                    }

                    suppressionButton
                    navigationButtons
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
        }
        .interactiveDismissDisabled()
        .preferredColorScheme(.dark)
        .task(id: step) {
            isAlignmentFallbackVisible = false
            guard step == .alignFrame, !alignmentModel.isCompleted else { return }

            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  step == .alignFrame,
                  !alignmentModel.isCompleted else { return }

            withAnimation(.easeInOut(duration: 0.2)) {
                isAlignmentFallbackVisible = true
            }
        }
        .onChange(of: alignmentModel.isCompleted) { wasCompleted, isCompleted in
            guard !wasCompleted, isCompleted else { return }
            isAlignmentFallbackVisible = false
            let generator = UIImpactFeedbackGenerator(style: .medium)
            generator.prepare()
            generator.impactOccurred()
        }
        .onChange(of: step) { oldStep, newStep in
            guard oldStep == .alignFrame, newStep != .alignFrame else { return }
            if alignmentModel.phase == .snapping {
                fallbackCompletionTask?.cancel()
                alignmentModel.finishFallbackAlignment()
            }
        }
        .onDisappear {
            fallbackCompletionTask?.cancel()
        }
    }

    private var topBar: some View {
        HStack {
            HStack(spacing: 7) {
                ForEach(CameraTutorialStep.allCases) { tutorialStep in
                    Capsule()
                        .fill(tutorialStep == step ? AppTheme.greenPink.current : Color.white.opacity(0.24))
                        .frame(width: tutorialStep == step ? 20 : 6, height: 6)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: step)
            .accessibilityHidden(true)

            Spacer()

            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("nav.close")
        }
        .frame(height: 40)
    }

    private var suppressionButton: some View {
        Button {
            suppressesAutomaticPresentation.toggle()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: suppressesAutomaticPresentation
                    ? "checkmark.square.fill"
                    : "square")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(
                        suppressesAutomaticPresentation ? AppTheme.greenPink.target : .secondary
                    )
                Text("tutorial.do_not_show_again")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(
            suppressesAutomaticPresentation ? .isSelected : []
        )
    }

    private var navigationButtons: some View {
        HStack(spacing: 12) {
            Button {
                move(by: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .bold))
                    .frame(width: 50, height: 50)
                    .background(Color.white.opacity(0.10), in: Circle())
            }
            .buttonStyle(.plain)
            .opacity(step == .chooseReference ? 0 : 1)
            .disabled(step == .chooseReference)
            .accessibilityLabel("nav.back")

            Button {
                if showsAlignmentFallbackAction {
                    beginFallbackAlignment()
                } else if step == .capture {
                    dismiss()
                } else {
                    move(by: 1)
                }
            } label: {
                HStack(spacing: 8) {
                    if showsAlignmentFallbackAction {
                        Text("tutorial.align_frame.fallback")
                    } else {
                        Text(
                            step == .capture
                                ? LocalizedStringKey("nav.done")
                                : LocalizedStringKey("tutorial.next")
                        )
                        Image(
                            systemName: step == .capture
                                ? "checkmark"
                                : "chevron.right"
                        )
                    }
                }
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(Brand.ink.opacity(isPrimaryActionEnabled ? 1 : 0.48))
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(
                    AppTheme.greenPink.current.opacity(isPrimaryActionEnabled ? 1 : 0.34),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(!isPrimaryActionEnabled)
        }
    }

    private var isAlignmentBlocked: Bool {
        step == .alignFrame && !alignmentModel.isCompleted
    }

    private var showsAlignmentFallbackAction: Bool {
        isAlignmentBlocked && isAlignmentFallbackVisible
    }

    private var isPrimaryActionEnabled: Bool {
        !isAlignmentBlocked || showsAlignmentFallbackAction
    }

    private func move(by offset: Int) {
        guard offset <= 0 || !isAlignmentBlocked else { return }
        guard let next = CameraTutorialStep(rawValue: step.rawValue + offset) else {
            return
        }
        withAnimation(.easeInOut(duration: 0.22)) { step = next }
    }

    private func beginFallbackAlignment() {
        guard showsAlignmentFallbackAction else { return }
        fallbackCompletionTask?.cancel()

        withAnimation(.easeOut(duration: reduceMotion ? 0 : 0.25)) {
            alignmentModel.beginFallbackAlignment()
        }

        fallbackCompletionTask = Task { @MainActor in
            if !reduceMotion {
                do {
                    try await Task.sleep(nanoseconds: 250_000_000)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            alignmentModel.finishFallbackAlignment()
        }
    }
}

private struct CameraTutorialVisual: View {
    let step: CameraTutorialStep
    let isActive: Bool
    @Binding var alignmentModel: TutorialAlignmentModel

    var body: some View {
        Group {
            switch step {
            case .chooseReference:
                TutorialReferenceSelectionDemo(isActive: isActive)
            case .alignFrame:
                TutorialInteractiveAlignmentScene(
                    isActive: isActive,
                    model: $alignmentModel
                )
            case .adjustSize, .adjustAngle, .capture:
                TutorialCameraScene(step: step, isActive: isActive)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.34), radius: 22, y: 12)
        .accessibilityHidden(true)
    }
}

private struct TutorialReferenceSelectionDemo: View {
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsReference = false
    @State private var showsTouch = false
    @State private var expandsRipple = false

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size

            ZStack(alignment: .bottom) {
                TutorialBundledImage(
                    resource: showsReference
                        ? "tutorial-step1-reference.jpg"
                        : "tutorial-step1-blank.jpg"
                )
                .scaledToFill()
                .frame(width: size.width, height: size.height, alignment: .bottom)
                .clipped()

                if showsTouch && !showsReference {
                    ZStack {
                        Circle()
                            .stroke(AppTheme.greenPink.current.opacity(expandsRipple ? 0 : 0.90), lineWidth: 3)
                            .frame(width: size.width * 0.10, height: size.width * 0.10)
                            .scaleEffect(expandsRipple ? 2.15 : 0.72)

                        Circle()
                            .fill(Color.white.opacity(0.90))
                            .frame(width: size.width * 0.065, height: size.width * 0.065)
                            .overlay {
                                Circle().stroke(AppTheme.greenPink.current, lineWidth: 2)
                            }
                            .scaleEffect(expandsRipple ? 0.82 : 1)
                    }
                    .position(x: size.width * 0.11, y: size.height * 0.79)
                }
            }
        }
        .task(id: isActive) {
            guard isActive else { return }
            await runDemo()
        }
    }

    @MainActor
    private func runDemo() async {
        setDemoState(reference: false, touch: reduceMotion, ripple: false)

        if reduceMotion {
            do {
                try await Task.sleep(nanoseconds: 800_000_000)
            } catch {
                return
            }
            setDemoState(reference: true, touch: false, ripple: false)
            return
        }

        while !Task.isCancelled {
            setDemoState(reference: false, touch: false, ripple: false)

            do {
                try await Task.sleep(nanoseconds: 800_000_000)
            } catch {
                return
            }

            var touchTransaction = Transaction()
            touchTransaction.disablesAnimations = true
            withTransaction(touchTransaction) {
                showsTouch = true
                expandsRipple = false
            }
            withAnimation(.easeOut(duration: 0.30)) {
                expandsRipple = true
            }

            do {
                try await Task.sleep(nanoseconds: 300_000_000)
            } catch {
                return
            }

            setDemoState(reference: true, touch: false, ripple: false)

            do {
                try await Task.sleep(nanoseconds: 1_600_000_000)
            } catch {
                return
            }
        }
    }

    @MainActor
    private func setDemoState(reference: Bool, touch: Bool, ripple: Bool) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            showsReference = reference
            showsTouch = touch
            expandsRipple = ripple
        }
    }
}

private struct TutorialInteractiveAlignmentScene: View {
    let isActive: Bool
    @Binding var model: TutorialAlignmentModel
    @StateObject private var motionController = TutorialMotionController()

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let frameWidth = size.width * 0.18
            let frameHeight = size.height * 0.19
            let targetCenterX = size.width * 0.575
            let targetTopY = size.height * 0.543

            ZStack {
                TutorialBundledImage(resource: "tutorial-align-frame-interactive.png")
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()

                TutorialAlignmentCallout()
                    .frame(width: size.width * 0.72)
                    .position(x: size.width * 0.50, y: size.height * 0.39)

                RoundedRectangle(
                    cornerRadius: size.width * 0.025,
                    style: .continuous
                )
                .stroke(
                    AppTheme.greenPink.current,
                    style: StrokeStyle(
                        lineWidth: max(3, size.width * 0.009),
                        lineCap: .round,
                        lineJoin: .round,
                        dash: [10, 7]
                    )
                )
                .frame(width: frameWidth, height: frameHeight)
                .shadow(color: AppTheme.greenPink.current.opacity(0.72), radius: 7)
                .position(
                    x: targetCenterX
                        + size.width * model.normalizedHorizontalOffset,
                    y: targetTopY
                        + size.height * model.normalizedTopOffset
                        + frameHeight / 2
                )
                .animation(.linear(duration: 1 / 60), value: model.normalizedHorizontalOffset)
                .animation(.linear(duration: 1 / 60), value: model.normalizedTopOffset)
            }
        }
        .onChange(of: isActive, initial: true) { _, _ in
            updateMotionState()
        }
        .onChange(of: model.acceptsMotion, initial: true) { _, _ in
            updateMotionState()
        }
        .onDisappear {
            motionController.stop()
        }
    }

    private func updateMotionState() {
        guard isActive, model.acceptsMotion else {
            motionController.stop()
            return
        }

        motionController.start { sample in
            var updatedModel = model
            _ = updatedModel.update(with: sample)
            model = updatedModel
        }
    }
}

private struct TutorialAlignmentCallout: View {
    var body: some View {
        HStack(spacing: 5) {
            Text("tutorial.align_frame.edge")
                .foregroundStyle(AppTheme.greenPink.current)
            Text("tutorial.align_frame.connector")
                .foregroundStyle(.white)
            Text("tutorial.align_frame.edge")
                .foregroundStyle(AppTheme.greenPink.target)
        }
        .font(.system(size: 18, weight: .black))
        .minimumScaleFactor(0.72)
        .lineLimit(1)
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(Color.black.opacity(0.70), in: Capsule())
        .overlay {
            Capsule().stroke(Color.white.opacity(0.20), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.34), radius: 10, y: 5)
    }
}

private struct TutorialCameraScene: View {
    let step: CameraTutorialStep
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false
    @State private var angleProgress: CGFloat = 0
    @State private var capturePhase: TutorialCaptureDemoPhase = .idle

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size

            ZStack {
                cameraFrame(size: size)

                if (step == .adjustAngle || step == .capture) && capturePhase != .comparison {
                    maskEmphasis(size: size)
                }

                switch step {
                case .chooseReference, .alignFrame:
                    EmptyView()
                case .adjustSize:
                    zoomEmphasis(size: size)
                    autoScaleCallout(size: size)
                case .adjustAngle:
                    angleCallout(size: size, progress: angleProgress)
                case .capture:
                    if capturePhase == .shutterCue {
                        shutterEmphasis(size: size)
                        Color.white
                            .opacity(reduceMotion ? 0 : 0.72)
                            .allowsHitTesting(false)
                    } else if capturePhase == .compareCue {
                        compareEmphasis(size: size)
                    }
                }
            }
            .onAppear { startPulsing() }
            .task(id: "\(step.rawValue)-\(isActive)") {
                await runDemo()
            }
        }
    }

    @ViewBuilder
    private func cameraFrame(size: CGSize) -> some View {
        if step == .adjustAngle {
            TutorialBundledImage(resource: "tutorial-adjust-angle.jpg")
                .scaledToFill()
                .frame(width: size.width, height: size.height)
                .clipped()

            TutorialBundledImage(resource: "tutorial-adjust-angle-down.png")
                .scaledToFill()
                .frame(width: size.width, height: size.height)
                .clipped()
                .opacity(angleProgress)
        } else if step == .capture && capturePhase == .comparison {
            Color.black

            TutorialBundledImage(resource: "tutorial-step5-comparison.jpg")
                .scaledToFit()
                .frame(width: size.width, height: size.height)
                .clipped()
        } else {
            TutorialBundledImage(resource: imageResource)
                .scaledToFill()
                .frame(width: size.width, height: size.height)
                .clipped()
        }
    }

    private var imageResource: String {
        step == .adjustSize ? "tutorial-align-frame.jpg" : "tutorial-adjust-angle.jpg"
    }

    private func maskEmphasis(size: CGSize) -> some View {
        ZStack {
            RadialGradient(
                colors: [.clear, .clear, .black.opacity(0.32)],
                center: UnitPoint(x: 0.55, y: 0.70),
                startRadius: size.width * 0.24,
                endRadius: size.height * 0.64
            )

            TutorialBundledImage(
                resource: step == .adjustAngle && angleProgress > 0.5
                    ? "tutorial-adjust-angle-down.png"
                    : imageResource
            )
                .scaledToFill()
                .frame(width: size.width, height: size.height)
                .clipped()
                .brightness(isPulsing ? 0.14 : 0.07)
                .contrast(1.12)
                .opacity(isPulsing ? 0.50 : 0.30)
                .mask {
                    Ellipse()
                        .fill(.white)
                        .frame(width: size.width * 0.44, height: size.height * 0.60)
                        .blur(radius: size.width * 0.055)
                        .position(x: size.width * 0.55, y: size.height * 0.72)
                }
                .blendMode(.screen)
        }
    }

    private func zoomEmphasis(size: CGSize) -> some View {
        RoundedRectangle(cornerRadius: size.width * 0.045, style: .continuous)
            .stroke(AppTheme.greenPink.target, lineWidth: 3)
            .frame(width: size.width * 0.55, height: size.height * 0.08)
            .scaleEffect(isPulsing ? 1.04 : 0.98)
            .opacity(isPulsing ? 1 : 0.58)
            .shadow(color: .black.opacity(0.28), radius: 4, y: 2)
            .position(x: size.width * 0.50, y: size.height * 0.82)
    }

    private func autoScaleCallout(size: CGSize) -> some View {
        ZStack {
            TutorialHintCard(accent: AppTheme.greenPink.target) {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.system(size: size.width * 0.050, weight: .bold))
                        .foregroundStyle(AppTheme.greenPink.target)
                        .frame(width: size.width * 0.095, height: size.width * 0.095)
                        .background(AppTheme.greenPink.target.opacity(0.14), in: Circle())

                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: "AI")
                            .font(.system(size: size.width * 0.032, weight: .bold))
                            .foregroundStyle(AppTheme.greenPink.target)

                        Text("tutorial.adjust_size.callout")
                            .font(.system(size: size.width * 0.050, weight: .bold))
                            .foregroundStyle(.white)
                            .minimumScaleFactor(0.78)
                            .lineLimit(1)
                    }
                }
            }
            .frame(width: size.width * 0.62)
            .position(x: size.width * 0.50, y: size.height * 0.68)

            Image(systemName: "arrow.down")
                .font(.system(size: size.width * 0.10, weight: .bold))
                .foregroundStyle(AppTheme.greenPink.target)
                .shadow(color: .black.opacity(0.45), radius: 4, y: 2)
                .scaleEffect(isPulsing ? 1.04 : 0.96)
                .position(x: size.width * 0.50, y: size.height * 0.77)
        }
    }

    private func angleCallout(size: CGSize, progress: CGFloat) -> some View {
        TutorialHintCard(accent: AppTheme.greenPink.target) {
            VStack(spacing: 8) {
                HStack(alignment: .top, spacing: 9) {
                    Text("tutorial.adjust_angle.manual")
                        .font(.system(size: size.width * 0.032, weight: .bold))
                        .foregroundStyle(AppTheme.greenPink.target)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(AppTheme.greenPink.target.opacity(0.14), in: Capsule())
                        .overlay {
                            Capsule()
                                .stroke(AppTheme.greenPink.target.opacity(0.42), lineWidth: 1)
                        }

                    Text("tutorial.adjust_angle.callout")
                        .font(.system(size: size.width * 0.052, weight: .bold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.leading)
                        .minimumScaleFactor(0.80)
                        .lineLimit(2)
                }

                TutorialPhoneTiltAnimation(accent: AppTheme.greenPink.current, progress: progress)
                    .frame(height: size.width * 0.21)
            }
        }
        .frame(width: size.width * 0.70)
        .position(x: size.width * 0.62, y: size.height * 0.30)
    }

    private func shutterEmphasis(size: CGSize) -> some View {
        ZStack {
            if !reduceMotion {
                Circle()
                    .stroke(AppTheme.greenPink.target.opacity(0.82), lineWidth: 3)
                    .frame(width: size.width * 0.20, height: size.width * 0.20)
                    .scaleEffect(1.18)
            }

            Circle()
                .stroke(AppTheme.greenPink.current.opacity(0.92), lineWidth: 3)
                .frame(width: size.width * 0.20, height: size.width * 0.20)
                .scaleEffect(0.88)

            Circle()
                .fill(Color.white.opacity(0.24))
                .frame(width: size.width * 0.16, height: size.width * 0.16)
                .scaleEffect(0.84)
        }
        .shadow(color: .black.opacity(0.28), radius: 6, y: 2)
        .position(
            x: size.width * TutorialCaptureControlAnchor.shutter.x,
            y: size.height * TutorialCaptureControlAnchor.shutter.y
        )
    }

    private func compareEmphasis(size: CGSize) -> some View {
        Circle()
            .stroke(AppTheme.greenPink.current, lineWidth: 3)
            .frame(width: size.width * 0.20, height: size.width * 0.20)
            .scaleEffect(0.92)
            .shadow(color: .black.opacity(0.30), radius: 6, y: 2)
            .position(
                x: size.width * TutorialCaptureControlAnchor.compare.x,
                y: size.height * TutorialCaptureControlAnchor.compare.y
            )
    }

    private func startPulsing() {
        guard !reduceMotion else {
            isPulsing = false
            return
        }

        isPulsing = false
        withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
            isPulsing = true
        }
    }

    @MainActor
    private func runDemo() async {
        resetDemoState()
        guard isActive else { return }

        switch step {
        case .adjustAngle:
            await runAngleDemo()
        case .capture:
            await runCaptureDemo()
        default:
            break
        }
    }

    @MainActor
    private func runAngleDemo() async {
        guard await sleep(for: TutorialCameraDemoTiming.initialHold) else { return }

        if reduceMotion {
            angleProgress = 1
            return
        }

        while !Task.isCancelled {
            withAnimation(.easeInOut(duration: 0.18)) {
                angleProgress = 0
            }

            guard await sleep(for: TutorialCameraDemoTiming.angleTransition) else { return }
            guard await sleep(for: TutorialCameraDemoTiming.endpointHold) else { return }

            resetDemoState()
            guard await sleep(for: TutorialCameraDemoTiming.initialHold) else { return }
        }
    }

    @MainActor
    private func runCaptureDemo() async {
        while !Task.isCancelled {
            resetDemoState()
            guard await sleep(for: TutorialCameraDemoTiming.initialHold) else { return }

            setCapturePhase(.shutterCue)
            guard await sleep(for: TutorialCameraDemoTiming.transition) else { return }

            setCapturePhase(.afterShot)
            guard await sleep(for: TutorialCameraDemoTiming.postActionHold) else { return }

            setCapturePhase(.compareCue)
            guard await sleep(for: TutorialCameraDemoTiming.transition) else { return }

            setCapturePhase(.comparison)
            guard await sleep(for: TutorialCameraDemoTiming.endpointHold) else { return }
        }
    }

    @MainActor
    private func sleep(for nanoseconds: UInt64) async -> Bool {
        do {
            try await Task.sleep(nanoseconds: nanoseconds)
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    @MainActor
    private func resetDemoState() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            angleProgress = step == .adjustAngle ? 1 : 0
            capturePhase = .idle
        }
    }

    @MainActor
    private func setCapturePhase(_ phase: TutorialCaptureDemoPhase) {
        var transaction = Transaction()
        transaction.disablesAnimations = reduceMotion
        withTransaction(transaction) {
            capturePhase = phase
        }
    }
}

private struct TutorialHintCard<Content: View>: View {
    let accent: Color
    let content: Content

    init(accent: Color, @ViewBuilder content: () -> Content) {
        self.accent = accent
        self.content = content()
    }

    var body: some View {
        content
            .padding(.leading, 18)
            .padding(.trailing, 13)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.black.opacity(0.62))
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .opacity(0.38)
                }
            }
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(accent)
                    .frame(width: 3)
                    .padding(.leading, 7)
                    .padding(.vertical, 10)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.30), radius: 12, y: 6)
        }
}

private struct TutorialPhoneTiltAnimation: View {
    let accent: Color
    let progress: CGFloat

    init(accent: Color, progress: CGFloat) {
        self.accent = accent
        self.progress = progress
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size

            ZStack {
                RoundedRectangle(
                    cornerRadius: size.height * 0.13,
                    style: .continuous
                )
                .stroke(accent, lineWidth: max(3, size.height * 0.065))
                .frame(width: size.height * 0.52, height: size.height * 0.84)
                .position(x: size.width * 0.43, y: size.height * 0.50)
                .opacity(1 - progress)

                Capsule()
                    .fill(accent)
                    .frame(width: size.height * 0.18, height: size.height * 0.055)
                    .position(x: size.width * 0.43, y: size.height * 0.24)
                    .opacity(1 - progress)

                TutorialDownTiltPhoneShape()
                    .stroke(
                        accent,
                        style: StrokeStyle(
                            lineWidth: max(3, size.height * 0.065),
                            lineCap: .round,
                            lineJoin: .round
                        )
                    )
                    .frame(width: size.width * 0.52, height: size.height * 0.86)
                    .position(x: size.width * 0.43, y: size.height * 0.50)
                    .opacity(progress)

                Capsule()
                    .fill(accent)
                    .frame(width: size.width * 0.10, height: size.height * 0.055)
                    .position(x: size.width * 0.43, y: size.height * 0.28)
                    .opacity(progress)

                Image(systemName: "arrow.down")
                    .font(.system(size: size.height * 0.30, weight: .black))
                    .foregroundStyle(.white)
                    .position(x: size.width * 0.79, y: size.height * 0.52)
                    .opacity(0.42 + progress * 0.58)
            }
        }
    }
}

private struct TutorialDownTiltPhoneShape: Shape {
    func path(in rect: CGRect) -> Path {
        let width = rect.width
        let height = rect.height

        return Path { path in
            path.move(to: CGPoint(x: width * 0.30, y: height * 0.08))
            path.addQuadCurve(
                to: CGPoint(x: width * 0.70, y: height * 0.08),
                control: CGPoint(x: width * 0.50, y: height * 0.02)
            )
            path.addLine(to: CGPoint(x: width * 0.91, y: height * 0.72))
            path.addQuadCurve(
                to: CGPoint(x: width * 0.84, y: height * 0.80),
                control: CGPoint(x: width * 0.92, y: height * 0.80)
            )
            path.addLine(to: CGPoint(x: width * 0.16, y: height * 0.80))
            path.addQuadCurve(
                to: CGPoint(x: width * 0.09, y: height * 0.72),
                control: CGPoint(x: width * 0.08, y: height * 0.80)
            )
            path.closeSubpath()

            path.move(to: CGPoint(x: width * 0.09, y: height * 0.72))
            path.addLine(to: CGPoint(x: width * 0.09, y: height * 0.86))
            path.addQuadCurve(
                to: CGPoint(x: width * 0.18, y: height * 0.94),
                control: CGPoint(x: width * 0.10, y: height * 0.94)
            )
            path.addLine(to: CGPoint(x: width * 0.82, y: height * 0.94))
            path.addQuadCurve(
                to: CGPoint(x: width * 0.91, y: height * 0.86),
                control: CGPoint(x: width * 0.90, y: height * 0.94)
            )
            path.addLine(to: CGPoint(x: width * 0.91, y: height * 0.72))
        }
    }
}

private struct TutorialBundledImage: View {
    let resource: String

    private var image: UIImage? {
        let name = resource as NSString
        guard let url = Bundle.main.url(
            forResource: name.deletingPathExtension,
            withExtension: name.pathExtension
        ) else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    var body: some View {
        if let image {
            Image(uiImage: image)
                .resizable()
        } else {
            ZStack {
                Color.white.opacity(0.06)
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.title2)
                    .foregroundStyle(AppTheme.greenPink.current)
            }
        }
    }
}

// MARK: - First-launch spotlight tour

/// Identifiers the spotlight tour looks up across the live UIKit hierarchy.
enum CameraSpotlightTarget {
    static let library = "camera.reference.library"
    static let referencePreview = "camera.reference.preview"
    static let choosePhotos = "reference.choose_photos"
    static let popularTab = "reference.tab.popular"
    static let firstTemplate = "reference.template.first"
}

enum CameraSpotlightStorage {
    static let completedKey = "app.firstgram.camera-spotlight.completed.v1"
}

enum CameraSpotlightStep: Int, CaseIterable {
    case openPicker, uploadNote, popularTab, poseTemplate, enlargeReference

    /// Tap steps advance on a tap anywhere; action steps pass the tap through
    /// to the highlighted control and advance with it.
    enum Advance: Equatable { case tapAnywhere, tapTarget }

    var targetID: String {
        switch self {
        case .openPicker: return CameraSpotlightTarget.library
        case .uploadNote: return CameraSpotlightTarget.choosePhotos
        case .popularTab: return CameraSpotlightTarget.popularTab
        case .poseTemplate: return CameraSpotlightTarget.firstTemplate
        case .enlargeReference: return CameraSpotlightTarget.referencePreview
        }
    }

    var advance: Advance {
        switch self {
        case .uploadNote: return .tapAnywhere
        case .openPicker, .popularTab, .poseTemplate, .enlargeReference: return .tapTarget
        }
    }

    var messageKey: String.LocalizationValue {
        switch self {
        case .openPicker: return "camera_spotlight.open_picker"
        case .uploadNote: return "camera_spotlight.upload_note"
        case .popularTab: return "camera_spotlight.popular_tab"
        case .poseTemplate: return "camera_spotlight.pose_template"
        case .enlargeReference: return "camera_spotlight.enlarge_reference"
        }
    }

    var next: CameraSpotlightStep? { CameraSpotlightStep(rawValue: rawValue + 1) }
    var previous: CameraSpotlightStep? { CameraSpotlightStep(rawValue: rawValue - 1) }
}

/// Pure step bookkeeping, kept apart from UIKit so it can be unit tested.
struct CameraSpotlightProgress: Equatable {
    /// How long a tapped control may take to reveal the next target before
    /// the tour assumes the tap missed and steps back.
    static let revealTimeout: TimeInterval = 2.5
    /// How long a step's target may stay missing, with no reveal pending,
    /// before the tour restarts from the library button or closes.
    static let lostTimeout: TimeInterval = 3

    private(set) var step: CameraSpotlightStep? = .openPicker
    private(set) var awaitingRevealSince: Date?
    private(set) var missingSince: Date?

    var isFinished: Bool { step == nil }

    mutating func tappedAnywhere() {
        guard step?.advance == .tapAnywhere else { return }
        step = step?.next
        awaitingRevealSince = nil
        missingSince = nil
    }

    mutating func tappedTarget(at now: Date) {
        guard let current = step, current.advance == .tapTarget else { return }
        step = current.next
        awaitingRevealSince = step == nil ? nil : now
        missingSince = nil
    }

    mutating func targetVisible() {
        awaitingRevealSince = nil
        missingSince = nil
    }

    /// Steps back once when the previous action never revealed this target.
    /// A target that then stays missing (the picker already closed, a slow
    /// template load) restarts the tour at the library button, or closes it
    /// if even that button is gone, so the dim never sits there without a hint.
    mutating func targetMissing(at now: Date) {
        if let since = awaitingRevealSince {
            guard now.timeIntervalSince(since) > Self.revealTimeout else { return }
            step = step?.previous
            awaitingRevealSince = nil
            missingSince = now
            return
        }
        guard let lost = missingSince else {
            missingSince = now
            return
        }
        guard now.timeIntervalSince(lost) > Self.lostTimeout else { return }
        step = step == .openPicker ? nil : .openPicker
        missingSince = nil
    }

    mutating func skip() {
        step = nil
        awaitingRevealSince = nil
        missingSince = nil
    }
}

@MainActor
final class CameraSpotlightTour {
    static let shared = CameraSpotlightTour()

    private var window: CameraSpotlightWindow?
    private var overlay: CameraSpotlightOverlayView?
    private var displayLink: CADisplayLink?
    private var progress = CameraSpotlightProgress()
    private weak var cachedTarget: UIView?
    private var cachedTargetID: String?
    private let defaults: UserDefaults
    /// X and "Done" hide the tour until the app is launched again; automatic
    /// closes (another screen, missing target) let it return when ready.
    private(set) var isDismissedThisLaunch = false
#if DEBUG
    private var didApplyDebugReset = false
#endif

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isRunning: Bool { window != nil }

    var hasCompleted: Bool { defaults.bool(forKey: CameraSpotlightStorage.completedKey) }

    func startIfNeeded() {
#if DEBUG
        // Reset once per launch so a finished tour stays finished afterwards.
        if !didApplyDebugReset, ProcessInfo.processInfo.arguments.contains("-cameraSpotlightTour") {
            didApplyDebugReset = true
            defaults.removeObject(forKey: CameraSpotlightStorage.completedKey)
        }
#endif
        guard !hasCompleted, !isDismissedThisLaunch, !isRunning,
              let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) else { return }

        progress = CameraSpotlightProgress()
        let window = CameraSpotlightWindow(windowScene: scene)
        window.windowLevel = .normal + 1
        window.backgroundColor = .clear
        let overlay = CameraSpotlightOverlayView(frame: window.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.onTap = { [weak self] in self?.handleTapAnywhere() }
        overlay.onSkip = { [weak self] in self?.dismissForThisLaunch() }
        overlay.onDone = { [weak self] in self?.dismissForThisLaunch() }
        overlay.onDismissForever = { [weak self] in self?.finish() }
        let root = UIViewController()
        root.view = overlay
        window.rootViewController = root
        window.onTargetTap = { [weak self] in self?.handleTargetTap() }
        window.isHidden = false
        self.window = window
        self.overlay = overlay

        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
        render(animated: false)
    }

    private func handleTapAnywhere() {
        progress.tappedAnywhere()
        render(animated: true)
    }

    private func handleTargetTap() {
        progress.tappedTarget(at: Date())
        if progress.isFinished {
            // Let the reference preview receive its touch, then ask how to leave.
            DispatchQueue.main.async { [weak self] in self?.showExitChoices() }
        } else {
            render(animated: true)
        }
    }

    /// Closes the tour without marking it seen. Unless the person dismissed it
    /// this launch, it returns once the camera page is ready again. Only
    /// "Don't show again" retires it for good.
    func cancel() {
        guard isRunning else { return }
        progress.skip()
        tearDown()
    }

    private func showExitChoices() {
        guard isRunning else { return }
        window?.targetsPassThrough = false
        window?.passthroughRect = nil
        overlay?.showExitChoices()
    }

    private func dismissForThisLaunch() {
        isDismissedThisLaunch = true
        cancel()
    }

    private func finish() {
        progress.skip()
        defaults.set(true, forKey: CameraSpotlightStorage.completedKey)
        tearDown()
    }

    private func tearDown() {
        displayLink?.invalidate()
        displayLink = nil
        window?.isHidden = true
        window = nil
        overlay = nil
        cachedTarget = nil
        cachedTargetID = nil
    }

    private func render(animated: Bool) {
        guard let step = progress.step else { return cancel() }
        overlay?.show(step: step, animated: animated)
        window?.targetsPassThrough = step.advance == .tapTarget
    }

    @objc private func tick() {
        guard let step = progress.step, let window, let overlay else { return }
        // An alert or other screen raised over the camera sits under the tour
        // window and would look frozen, so step aside for it.
        if Self.isAlertShowing(besides: window) { return cancel() }
        if let frame = visibleFrame(of: step.targetID, in: window) {
            progress.targetVisible()
            overlay.track(frame)
            window.passthroughRect = overlay.holeRect
        } else {
            let before = progress.step
            progress.targetMissing(at: Date())
            overlay.track(nil)
            window.passthroughRect = nil
            if progress.step != before { render(animated: true) }
        }
    }

    private func visibleFrame(of identifier: String, in overlayWindow: UIWindow) -> CGRect? {
        if cachedTargetID != identifier || cachedTarget?.window == nil {
            cachedTargetID = identifier
            cachedTarget = overlayWindow.windowScene?.windows
                .filter { $0 !== overlayWindow && !$0.isHidden }
                .sorted { $0.windowLevel > $1.windowLevel }
                .lazy
                .compactMap { Self.find(identifier, in: $0) }
                .first
        }
        guard let view = cachedTarget, let window = view.window, Self.isShowing(view) else { return nil }
        let frame = view.convert(view.bounds, to: window)
        guard frame.width > 1, frame.height > 1, window.bounds.intersects(frame) else { return nil }
        return overlayWindow.convert(window.convert(frame, to: nil), from: nil)
    }

    private static func isAlertShowing(besides overlayWindow: UIWindow) -> Bool {
        guard let windows = overlayWindow.windowScene?.windows else { return false }
        for window in windows where window !== overlayWindow && !window.isHidden {
            var controller = window.rootViewController?.presentedViewController
            while let current = controller {
                if current is UIAlertController { return true }
                controller = current.presentedViewController
            }
        }
        return false
    }

    private static func find(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        for subview in view.subviews.reversed() {
            if let match = find(identifier, in: subview) { return match }
        }
        return nil
    }

    private static func isShowing(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let node = current {
            if node.isHidden || node.alpha < 0.01 { return false }
            current = node.superview
        }
        return true
    }
}

/// Lets touches inside the highlighted hole reach the app beneath the tour.
private final class CameraSpotlightWindow: UIWindow {
    var passthroughRect: CGRect?
    var targetsPassThrough = false
    var onTargetTap: (() -> Void)?
    private var lastPassthroughTimestamp: TimeInterval?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if targetsPassThrough, let rect = passthroughRect, rect.contains(point) {
            if let event, event.type == .touches, event.timestamp != lastPassthroughTimestamp {
                lastPassthroughTimestamp = event.timestamp
                DispatchQueue.main.async { [weak self] in self?.onTargetTap?() }
            }
            return nil
        }
        return super.hitTest(point, with: event)
    }
}

private final class CameraSpotlightOverlayView: UIView {
    var onTap: (() -> Void)?
    var onSkip: (() -> Void)?
    var onDone: (() -> Void)?
    var onDismissForever: (() -> Void)?
    private(set) var holeRect: CGRect?

    private let dimLayer = CAShapeLayer()
    private let ringLayer = CAShapeLayer()
    private let bubble = UIView()
    private let messageLabel = UILabel()
    private let skipButton = UIButton(type: .system)
    private let doneButton = UIButton(type: .system)
    private let dismissForeverButton = UIButton(type: .system)
    private var step: CameraSpotlightStep?
    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = UIColor.black.withAlphaComponent(0.78).cgColor
        layer.addSublayer(dimLayer)

        ringLayer.fillColor = UIColor.clear.cgColor
        ringLayer.strokeColor = CameraRenderView.brandPink.cgColor
        ringLayer.lineWidth = 2.5
        layer.addSublayer(ringLayer)

        bubble.backgroundColor = UIColor(white: 0.09, alpha: 0.96)
        bubble.layer.cornerRadius = 18
        bubble.layer.cornerCurve = .continuous
        bubble.layer.borderWidth = 1
        bubble.layer.borderColor = CameraRenderView.brandPink.withAlphaComponent(0.7).cgColor
        bubble.alpha = 0
        addSubview(bubble)

        messageLabel.numberOfLines = 0
        messageLabel.textColor = .white
        messageLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        messageLabel.adjustsFontForContentSizeCategory = true
        bubble.addSubview(messageLabel)

        skipButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        skipButton.tintColor = .white
        skipButton.backgroundColor = UIColor.white.withAlphaComponent(0.14)
        skipButton.layer.cornerRadius = 18
        skipButton.accessibilityLabel = String(localized: "nav.close")
        skipButton.addAction(UIAction { [weak self] _ in self?.onSkip?() }, for: .touchUpInside)
        addSubview(skipButton)

        // Shown in the middle after the reference preview is tapped:
        // "Completed, Bye" retires the tour, "Remind again" brings it back next launch.
        doneButton.configuration = Self.choiceConfiguration(
            title: String(localized: "camera_spotlight.remind_again"),
            background: UIColor.white.withAlphaComponent(0.14), foreground: .white
        )
        doneButton.addAction(UIAction { [weak self] _ in self?.onDone?() }, for: .touchUpInside)
        addSubview(doneButton)
        dismissForeverButton.configuration = Self.choiceConfiguration(
            title: String(localized: "camera_spotlight.finish_forever"),
            background: CameraRenderView.brandPink, foreground: .black
        )
        dismissForeverButton.addAction(UIAction { [weak self] _ in self?.onDismissForever?() }, for: .touchUpInside)
        addSubview(dismissForeverButton)
        setChoicesVisible(false)

        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func choiceConfiguration(
        title: String, background: UIColor, foreground: UIColor
    ) -> UIButton.Configuration {
        var configuration = UIButton.Configuration.filled()
        configuration.title = title
        configuration.baseBackgroundColor = background
        configuration.baseForegroundColor = foreground
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .systemFont(ofSize: 16, weight: .semibold)
            return attributes
        }
        return configuration
    }

    private func setChoicesVisible(_ visible: Bool) {
        doneButton.isHidden = !visible
        dismissForeverButton.isHidden = !visible
        skipButton.isHidden = visible
    }

    func showExitChoices() {
        step = nil
        holeRect = nil
        ringLayer.removeAnimation(forKey: "pulse")
        updatePaths()
        bubble.alpha = 0
        setChoicesVisible(true)
        setNeedsLayout()
        UIAccessibility.post(notification: .screenChanged, argument: dismissForeverButton)
    }

    func show(step: CameraSpotlightStep, animated: Bool) {
        self.step = step
        setChoicesVisible(false)
        var text = String(localized: step.messageKey)
        if step.advance == .tapAnywhere {
            text += "\n" + String(localized: "camera_spotlight.tap_to_continue")
        }
        let paragraph = NSMutableParagraphStyle()
        // CJK glyphs fill the full em box, so Chinese copy needs a little more air.
        if Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true {
            paragraph.lineHeightMultiple = 1.1
        }
        let attributed = NSMutableAttributedString(string: text, attributes: [
            .font: messageLabel.font as Any, .foregroundColor: UIColor.white,
            .paragraphStyle: paragraph
        ])
        if step.advance == .tapAnywhere {
            let hint = (text as NSString).range(of: String(localized: "camera_spotlight.tap_to_continue"), options: .backwards)
            attributed.addAttributes([
                .font: UIFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: CameraRenderView.brandPink
            ], range: hint)
        }
        messageLabel.attributedText = attributed
        UIAccessibility.post(notification: .announcement, argument: text)
        bubble.alpha = 0
        startPulse()
        setNeedsLayout()
    }

    /// Glides the hole toward the target each frame, like a stage spotlight
    /// following a performer; nil fades to a full blackout while waiting.
    func track(_ target: CGRect?) {
        guard let target else {
            holeRect = nil
            updatePaths()
            UIView.animate(withDuration: 0.15) { self.bubble.alpha = 0 }
            return
        }
        let padded = target.insetBy(dx: -8, dy: -8)
        if holeRect == nil { startPulse() }
        if let current = holeRect, !reduceMotion {
            let t: CGFloat = 0.2
            holeRect = CGRect(
                x: current.minX + (padded.minX - current.minX) * t,
                y: current.minY + (padded.minY - current.minY) * t,
                width: current.width + (padded.width - current.width) * t,
                height: current.height + (padded.height - current.height) * t
            )
        } else {
            holeRect = padded
        }
        updatePaths()
        layoutBubble()
        if bubble.alpha == 0, let hole = holeRect, abs(hole.midY - padded.midY) < 6 {
            UIView.animate(withDuration: 0.2) { self.bubble.alpha = 1 }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        dimLayer.frame = bounds
        ringLayer.frame = bounds
        skipButton.frame = CGRect(
            x: bounds.maxX - safeAreaInsets.right - 16 - 36,
            y: safeAreaInsets.top + 8, width: 36, height: 36
        )
        let choiceWidth = min(bounds.width - 64, 260)
        dismissForeverButton.frame = CGRect(
            x: bounds.midX - choiceWidth / 2, y: bounds.midY - 48 - 6,
            width: choiceWidth, height: 48
        )
        doneButton.frame = dismissForeverButton.frame.offsetBy(dx: 0, dy: 48 + 12)
        updatePaths()
        layoutBubble()
    }

    private func updatePaths() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = UIBezierPath(rect: bounds)
        if let hole = holeRect {
            let radius = min(22, min(hole.width, hole.height) / 2)
            let holePath = UIBezierPath(roundedRect: hole, cornerRadius: radius)
            path.append(holePath)
            ringLayer.path = holePath.cgPath
        } else {
            ringLayer.path = nil
        }
        dimLayer.path = path.cgPath
        CATransaction.commit()
    }

    private func layoutBubble() {
        guard let hole = holeRect else { return }
        let maxWidth = min(bounds.width - 32, 340)
        let size = messageLabel.sizeThatFits(CGSize(width: maxWidth - 32, height: .greatestFiniteMagnitude))
        let bubbleSize = CGSize(width: min(maxWidth, size.width + 32), height: size.height + 28)
        let x = min(max(16, hole.midX - bubbleSize.width / 2), bounds.width - 16 - bubbleSize.width)
        let below = hole.midY < bounds.midY
        let y = below
            ? hole.maxY + 16
            : hole.minY - 16 - bubbleSize.height
        bubble.frame = CGRect(origin: CGPoint(x: x, y: y), size: bubbleSize)
        messageLabel.frame = bubble.bounds.insetBy(dx: 16, dy: 14)
    }

    /// Restarts the ring's breathing cycle at full brightness, so every
    /// spotlight appears at its peak rather than wherever the loop happened to be.
    private func startPulse() {
        ringLayer.removeAnimation(forKey: "pulse")
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.35
        pulse.duration = 0.9
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        if !reduceMotion { ringLayer.add(pulse, forKey: "pulse") }
    }

    @objc private func tapped() {
        guard step?.advance == .tapAnywhere, holeRect != nil else { return }
        onTap?()
    }
}

#Preview {
    CameraTutorialView()
}
