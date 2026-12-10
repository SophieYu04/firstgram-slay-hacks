import SwiftUI
import MapKit
import PhotosUI
import Combine

@main
struct FirstgramApp: App {
    @UIApplicationDelegateAdaptor(OfficialTemplateAppDelegate.self) private var templateDelegate
    var body: some Scene {
        WindowGroup {
            FirstgramRootView()
                .preferredColorScheme(.dark)
        }
    }
}

enum FirstgramPage: Int, CaseIterable {
    case camera, home, publish, flower, profile

    static func showsReferenceLoadingOverlay(isOpeningReference: Bool, page: FirstgramPage) -> Bool {
        isOpeningReference && page != .camera
    }

    var systemImage: String {
        switch self {
        case .camera: return "camera.fill"
        case .home: return "house.fill"
        case .publish: return "plus.circle.fill"
        case .flower: return "camera.macro"
        case .profile: return "person.crop.circle.fill"
        }
    }

    var accessibilityKey: LocalizedStringKey {
        switch self {
        case .camera: return "camera.capture"
        case .home: return "app.name"
        case .publish: return "Publish"
        case .flower: return "Flower"
        case .profile: return "profile.posts"
        }
    }

    func adjacentPage(forHorizontalDirection direction: CGFloat) -> FirstgramPage? {
        guard direction != 0 else { return nil }
        let offset = direction < 0 ? 1 : -1
        return FirstgramPage(rawValue: rawValue + offset)
    }
}

enum FirstgramRoute: Identifiable {
    case pose, table, map

    var id: Int {
        switch self {
        case .pose: return 0
        case .table: return 1
        case .map: return 2
        }
    }
}

struct StorePresentation: Identifiable, Equatable {
    enum Focus: Equatable {
        case top
        case fcoin
    }

    let focus: Focus
    let pendingKitID: UUID?

    var id: String {
        let kit = pendingKitID?.uuidString ?? "none"
        return "store-\(focus)-\(kit)"
    }

    static let standard = StorePresentation(focus: .top, pendingKitID: nil)

    static func forKit(_ kitID: UUID) -> StorePresentation {
        StorePresentation(focus: .fcoin, pendingKitID: kitID)
    }
}

struct KitReferenceSwitcher: Equatable {
    let kitID: UUID
    var items: [KitReferenceSwitcherItem]
    var selectedID: String
}

struct KitReferenceSwitcherItem: Identifiable, Equatable {
    let item: ReferenceItem
    let locationName: String?

    var id: String { item.id }
}

@MainActor
final class FirstgramModel: ObservableObject {
    let references = ReferenceStore()
    let instagramHumanBoxes = InstagramHumanBoxStore()
    let social: SocialStore
    let fcoin: FCoinStore
    @Published var page: FirstgramPage = .camera
    @Published var route: FirstgramRoute?
    @Published var composer: ComposerPayload?
    @Published var isCompliancePresented = false
    @Published var kitSwitcher: KitReferenceSwitcher?
    @Published var isKitSwitcherPresented = false
    private var cancellables: Set<AnyCancellable> = []
    private let remoteMediaLoader: BoundedRemoteMediaLoader
    @Published private(set) var isOpeningReference = false
    @Published private(set) var isLoadingKitRemainder = false
    @Published private(set) var failedKit: KitListing?
    private var kitLoadTask: Task<Void, Never>?
    private var kitLoadID = UUID()
    private var activeKit: KitListing?
    private var lastSessionUserID: UUID?

    init(social: SocialStore? = nil, remoteMediaLoader: BoundedRemoteMediaLoader? = nil) {
        let social = social ?? SocialStore()
        self.remoteMediaLoader = remoteMediaLoader ?? BoundedRemoteMediaLoader()
        let revenueCat = RevenueCatSessionCoordinator(
            publicAPIKey: RevenueCatConfiguration.bundledPublicAPIKey
        )
        let fcoin = FCoinStore(
            social: social,
            sessionCoordinator: revenueCat
        )
        self.social = social
        self.fcoin = fcoin
        references.connectOfficialTemplates()
        BehaviorAnalytics.shared.onCatalogChanged = { [weak references] in
            Task { await references?.syncBrandSaves() }
        }
        references.socialTemplateStatusProvider = { [weak social] postIDs in
            await social?.templateStatuses(postIDs: postIDs)
        }
        references.socialReferenceImageProvider = { [weak social] postID, templateRevision in
            guard let social else { return .failed }
            return await social.referenceImage(
                postID: postID,
                templateRevision: templateRevision
            )
        }
        references.socialReferenceThumbnailProvider = { [weak social] postID in
            guard let social,
                  let url = await social.mediaURL(postID: postID, thumbnail: true, purpose: .template) else { return nil }
            return try? await BoundedRemoteMediaLoader().loadImage(from: url)
        }
        references.socialBookmarkToggleProvider = { [weak social] postID, templateRevision in
            guard let social else { return nil }
            return await social.toggleBookmark(
                postID: postID,
                templateRevision: templateRevision
            )
        }
        social.$session
            .map(\.?.userID)
            .removeDuplicates()
            .sink { [weak references] userID in
                references?.updateSocialBookmarkSession(userID: userID)
            }
            .store(in: &cancellables)
        social.$bookmarkReferences
            .combineLatest(social.$session)
            .sink { [weak references] bookmarkReferences, session in
                guard let references,
                      let bookmarkReferences,
                      let userID = session?.userID else { return }
                references.reconcileSocialBookmarks(
                    bookmarkReferences,
                    userID: userID
                )
            }
            .store(in: &cancellables)
        // The authState publisher fires before SocialStore assigns its session
        // during a sign-in transition. Drive commerce identity sync from the
        // session publisher so FCoinStore never races a nil session.
        social.$session
            .removeDuplicates()
            .sink { [weak fcoin] session in
                fcoin?.updateSession(session)
            }
            .store(in: &cancellables)
        social.$session
            .map(\.?.userID)
            .removeDuplicates()
            .sink { [weak self] userID in
                guard let self else { return }
                let previousUserID = lastSessionUserID
                lastSessionUserID = userID
                guard let previousUserID, previousUserID != userID else { return }
                clearPrivateSessionState(for: previousUserID)
            }
            .store(in: &cancellables)
        fcoin.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    func open(_ route: FirstgramRoute) {
        if route == .pose { BehaviorAnalytics.shared.beginTemplateBrowse(kind: "pose") }
        if route == .table { BehaviorAnalytics.shared.beginTemplateBrowse(kind: "table") }
        withAnimation(.easeOut(duration: 0.25)) { self.route = route }
    }

    func foregroundChanged(_ active: Bool) {
        BehaviorAnalytics.shared.foregroundChanged(active)
    }

    func closeRoute() {
        withAnimation(.easeIn(duration: 0.25)) { route = nil }
    }

    func shootBrand(_ template: BrandTemplate) {
        Task { @MainActor in
            guard let item = await references.cacheBrandTemplate(template) else { return }
            BehaviorAnalytics.shared.prepare(entry: "home_template")
            references.select(item); route = nil; page = .camera
        }
    }

    func shoot(referenceID: String? = nil, entry: String = "home_template") {
        BehaviorAnalytics.shared.prepare(entry: referenceID == nil ? "unknown" : entry)
        if let referenceID,
           let item = references.selectableTemplateItems.first(where: {
               $0.id == referenceID
           }) {
            references.select(item)
        } else if references.selected == nil, let first = references.hitItems.first {
            references.select(first)
        }
        route = nil
        withAnimation(.easeInOut(duration: 0.28)) { page = .camera }
    }

    func compose(_ photo: CapturedPostPhoto) {
        guard social.isConfigured, social.canUseSocialFeatures else { return }
        guard social.isModerationEligible else {
            requestComplianceConsent()
            return
        }
        composer = ComposerPayload(capturedPhoto: photo)
    }

    func compose(_ item: PhotosPickerItem) {
        guard social.isConfigured, social.canUseSocialFeatures else { return }
        guard social.isModerationEligible else {
            requestComplianceConsent()
            return
        }
        PhotoImportPipeline.mark("photo_selected")
        composer = ComposerPayload(pickerItem: item)
        PhotoImportPipeline.mark("composer_opened")
    }

    func requestComplianceConsent() {
        if social.needsComplianceConsent {
            isCompliancePresented = true
        } else if social.complianceState == .unavailable {
            Task { await social.refreshCompliancePreferences() }
        }
    }

    private func clearPrivateSessionState(for userID: UUID) {
        kitLoadTask?.cancel()
        kitLoadID = UUID()
        isOpeningReference = false
        isLoadingKitRemainder = false
        failedKit = nil
        activeKit = nil
        composer = nil
        kitSwitcher = nil
        isKitSwitcherPresented = false
        isCompliancePresented = false
        PostDraftDiskStore().delete(for: userID)
        KitDraftDiskStore().delete(for: userID)
        // ReferenceStore handles account boundaries before bookmark reconciliation.
    }

    func shoot(post: SocialPost) {
        guard social.canUseSocialFeatures else { return }
        guard !isOpeningReference else { return }
        isOpeningReference = true
        kitLoadID = UUID()
        let requestID = kitLoadID
        LoadingFeedback.started()
        let userID = social.session?.userID
        Task {
            defer { if kitLoadID == requestID { isOpeningReference = false } }
            guard post.isPublic,
                  let statuses = await social.templateStatuses(postIDs: [post.id]),
                  let status = statuses.first,
                  status.available,
                  let image = await social.referenceImage(for: post) else {
                if kitLoadID == requestID, social.session?.userID == userID {
                    LoadingFeedback.finished(success: false)
                }
                return
            }
            guard kitLoadID == requestID, social.session?.userID == userID, !Task.isCancelled else { return }
            guard let item = try? await references.cacheSocialReference(
                    image,
                    postID: post.id,
                    templateRevision: status.templateRevision
                  ) else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                return
            }
            guard kitLoadID == requestID, social.session?.userID == userID, !Task.isCancelled else { return }
            references.select(item)
            LoadingFeedback.finished(success: true)
            isOpeningReference = false
            route = nil
            withAnimation(.easeInOut(duration: 0.28)) { page = .camera }
        }
    }

    @discardableResult
    func useKit(_ kit: KitListing, initialPosition: Int? = nil, entry: String = "home_template") async -> Bool {
        BehaviorAnalytics.shared.prepare(entry: entry)
        guard social.canUseSocialFeatures, kit.owned, !isOpeningReference,
              let userID = social.session?.userID else { return false }
        kitLoadTask?.cancel()
        let requestID = UUID()
        kitLoadID = requestID
        activeKit = kit
        failedKit = nil
        isLoadingKitRemainder = false
        isOpeningReference = true
        LoadingFeedback.started()
        defer { if kitLoadID == requestID { isOpeningReference = false } }
        guard let photos = try? await social.kitPhotos(kitID: kit.id),
              !photos.isEmpty, photos.count <= 6 else {
            if kitLoadID == requestID { LoadingFeedback.finished(success: false) }
            return false
        }
        guard kitLoadID == requestID, social.session?.userID == userID, !Task.isCancelled else { return false }
        let sorted = photos.sorted { $0.position < $1.position }
        let first = sorted.first { $0.position == initialPosition } ?? sorted[0]
        guard let item = await downloadKitReference(first, kit: kit, requestID: requestID, userID: userID) else {
            if kitLoadID == requestID, !Task.isCancelled { LoadingFeedback.finished(success: false) }
            return false
        }
        references.select(item.item)
        kitSwitcher = KitReferenceSwitcher(kitID: kit.id, items: [item], selectedID: item.id)
        isKitSwitcherPresented = true
        isOpeningReference = false
        route = nil
        withAnimation(.easeInOut(duration: 0.28)) { page = .camera }
        LoadingFeedback.finished(success: true)

        // Only the requested photo blocks opening. Remaining photos arrive silently.
        let remaining = sorted.filter { $0.position != first.position }
        isLoadingKitRemainder = !remaining.isEmpty
        kitLoadTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.kitLoadID == requestID { self.isLoadingKitRemainder = false } }
            for photo in remaining {
                guard !Task.isCancelled, self.kitLoadID == requestID,
                      self.social.session?.userID == userID else { return }
                guard let next = await self.downloadKitReference(photo, kit: kit, requestID: requestID, userID: userID) else {
                    guard !Task.isCancelled, self.kitLoadID == requestID else { return }
                    self.failedKit = kit
                    continue
                }
                self.kitSwitcher?.items.append(next)
                self.kitSwitcher?.items.sort { lhs, rhs in
                    (Int(lhs.id.split(separator: "-").last ?? "0") ?? 0) <
                    (Int(rhs.id.split(separator: "-").last ?? "0") ?? 0)
                }
            }
        }
        return true
    }

    private func downloadKitReference(_ photo: KitPhotoAsset, kit: KitListing,
                                      requestID: UUID, userID: UUID) async -> KitReferenceSwitcherItem? {
        guard let url = photo.fullURL,
              let result = try? await remoteMediaLoader.loadNormalizedJPEGResult(from: url),
              !Task.isCancelled, kitLoadID == requestID,
              social.session?.userID == userID,
              let item = references.importKitReference(
                imageData: result.normalizedJPEG, kitID: kit.id, position: photo.position,
                displayName: photo.locationName ?? kit.title, analysisMode: .humanBoxes
              ) else { return nil }
        return .init(item: item, locationName: photo.locationName)
    }

    func cancelReferenceLoading() {
        if isLoadingKitRemainder { failedKit = activeKit }
        kitLoadID = UUID()
        kitLoadTask?.cancel()
        isOpeningReference = false
        isLoadingKitRemainder = false
    }

    func retryKitLoading() {
        guard let kit = failedKit else { return }
        let position = kitSwitcher?.selectedID.split(separator: "-").last.flatMap { Int($0) }
        Task { await useKit(kit, initialPosition: position) }
    }

    func selectKitReference(_ item: KitReferenceSwitcherItem) {
        references.select(item.item)
        kitSwitcher?.selectedID = item.id
        withAnimation(.easeInOut(duration: 0.2)) { isKitSwitcherPresented = false }
    }

    func syncSocialReferenceAccess() async {
        let postIDs = references.cachedSocialPostIDs
        guard !postIDs.isEmpty,
              let statuses = await social.templateStatuses(postIDs: postIDs) else { return }
        references.reconcileSocialReferences(statuses)
    }

    func refreshCommerceForForeground() async {
        guard social.authState != .unresolved else { return }
        await fcoin.refreshForForeground()
    }

}

private struct FirstgramRootView: View {
    @StateObject private var model = FirstgramModel()
    @StateObject private var updateGate = AppUpdateGate()
    @State private var isMapPrepared = false
    @State private var storePresentation: StorePresentation?
    @State private var isPublishPickerPresented = false
    @State private var publishPhoto: PhotosPickerItem?
    @State private var cameraTutorialPolicy = CameraTutorialPresentationPolicy()
    @State private var onboarding: CameraOnboardingPolicy.Destination?
    @State private var onboardingPresentationActive = false
    @State private var analyticsPromptedAccounts: Set<UUID> = []
    @State private var homeRefreshRequestID = 0
    @AppStorage(CameraTutorialStorage.suppressAutomaticPresentationKey)
    private var suppressesAutomaticTutorial = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()

                TabView(selection: pageSelection) {
                    CameraHost(
                        referenceStore: model.references,
                        isActive: model.page == .camera && AppThemeStore.shared.selection != nil,
                        isOnboardingPresented: onboardingPresentationActive,
                        canShare: model.social.canUseSocialFeatures,
                        shareSessionUserID: model.social.session?.userID,
                        onAIAlignmentChanged: { enabled in
                            cameraTutorialPolicy.alignmentChanged(
                                isEnabled: enabled,
                                suppressesAutomaticPresentation: suppressesAutomaticTutorial
                            )
                        },
                        onCapturedPhoto: model.compose
                    )
                    .ignoresSafeArea()
                    .tag(FirstgramPage.camera)
                    .tabItem {
                        Image(systemName: FirstgramPage.camera.systemImage)
                            .accessibilityLabel(FirstgramPage.camera.accessibilityKey)
                    }

                    HomeFeedView(
                        model: model,
                        refreshRequestID: homeRefreshRequestID,
                        openStore: { storePresentation = .standard },
                        requestSignIn: { model.page = .profile }
                    )
                        .tag(FirstgramPage.home)
                        .tabItem {
                            Image(systemName: FirstgramPage.home.systemImage)
                                .accessibilityLabel(FirstgramPage.home.accessibilityKey)
                        }

                    Color.clear
                        .tag(FirstgramPage.publish)
                        .tabItem {
                            Image(systemName: FirstgramPage.publish.systemImage)
                                .accessibilityLabel(FirstgramPage.publish.accessibilityKey)
                        }

                    FlowerActivityView(
                        store: model.social,
                        showsCommerceDeletionWarning:
                            model.fcoin.shouldShowCommerceDeletionWarning,
                        shoot: model.shoot(post:)
                    )
                        .tag(FirstgramPage.flower)
                        .tabItem {
                            Image(systemName: FirstgramPage.flower.systemImage)
                                .accessibilityLabel(FirstgramPage.flower.accessibilityKey)
                        }

                    SocialProfileView(
                        store: model.social,
                        showsCommerceDeletionWarning:
                            model.fcoin.shouldShowCommerceDeletionWarning,
                        shoot: model.shoot(post:)
                    )
                        .tag(FirstgramPage.profile)
                        .tabItem {
                            Image(systemName: FirstgramPage.profile.systemImage)
                                .accessibilityLabel(FirstgramPage.profile.accessibilityKey)
                        }
                }
                .background {
                    FirstgramPageSwipeBridge(
                        isEnabled: model.route == nil,
                        onSwipe: switchPage(forHorizontalDirection:)
                    )
                }
                .toolbar(
                    model.page == .camera || model.route != nil ? .hidden : .visible,
                    for: .tabBar
                )

                // Keep MapKit alive just outside the viewport. Constructing Map on the
                // same frame as a fast swipe is visibly expensive on a real device.
                if isMapPrepared {
                    SocialMapView(
                        store: model.social,
                        fcoin: model.fcoin,
                        isActive: model.route == .map,
                        close: model.closeRoute,
                        shoot: model.shoot(post:),
                        openStore: { presentation in
                            storePresentation = presentation
                        },
                        useKit: { kit, position in
                            Task { await model.useKit(kit, initialPosition: position, entry: "map") }
                        }
                    )
                        .offset(x: model.route == .map ? 0 : geometry.size.width)
                        .allowsHitTesting(model.route == .map)
                        .accessibilityHidden(model.route != .map)
                        .animation(.snappy(duration: 0.30, extraBounce: 0), value: model.route?.id)
                        .zIndex(20)
                }

                if let route = model.route, route != .map {
                    routeView(route)
                        .transition(.move(edge: .trailing))
                        .zIndex(20)
                }

                if model.social.session != nil,
                   !model.social.hasClaimedProfileID {
                    ProfileIDCreationView(store: model.social) {
                        model.isCompliancePresented = true
                    }
                        .zIndex(100)
                }

                if model.page == .camera, let switcher = model.kitSwitcher {
                    if model.isKitSwitcherPresented {
                        KitReferenceSwitcherView(
                            store: model.references,
                            items: switcher.items,
                            selectedID: switcher.selectedID,
                            isLoading: model.isLoadingKitRemainder,
                            canRetry: model.failedKit != nil,
                            onRetry: model.retryKitLoading,
                            onSelect: { model.selectKitReference($0) },
                            onClose: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    model.isKitSwitcherPresented = false
                                }
                            }
                        )
                        .transition(.opacity)
                        .zIndex(30)
                    } else {
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        model.isKitSwitcherPresented = true
                                    }
                                } label: {
                                    Image(systemName: "square.grid.2x2.fill")
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(12)
                                        .background(.ultraThinMaterial, in: Circle())
                                }
                                .padding(.trailing, 16)
                            }
                            Spacer()
                        }
                        .zIndex(30)
                    }
                }
            }
            .overlay {
                if FirstgramPage.showsReferenceLoadingOverlay(
                    isOpeningReference: model.isOpeningReference, page: model.page
                ) {
                    ProgressView().tint(Brand.pink)
                        .padding(22)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                        .allowsHitTesting(false)
                }
            }
            .task {
                // Let the first home frame render before preparing the off-screen map.
                await Task.yield()
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { isMapPrepared = true }
            }
            .onChange(of: model.page) { _, page in
                if page != .camera { model.cancelReferenceLoading() }
            }
            .onChange(of: model.route?.id) { _, routeID in
                if routeID == nil, model.isOpeningReference, model.page != .camera {
                    model.cancelReferenceLoading()
                }
                // Covers an immediate tap before the preparation task gets a turn.
                if routeID == FirstgramRoute.map.id, !isMapPrepared {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { isMapPrepared = true }
                }
            }
            .overlayPreferenceValue(PublishHeaderBoundsKey.self) { header in
                GeometryReader { proxy in
                    let headerBottom = model.page == .home && model.route == nil
                        ? header.map { proxy[$0].maxY } ?? 96
                        : 64
                    PostPublishProgressView(store: model.social)
                        .padding(.top, max(8, headerBottom + 8))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .allowsHitTesting(false)
            }
            .sheet(item: $model.composer) { payload in
                PostComposerView(
                    payload: payload,
                    store: model.social,
                    close: { model.composer = nil },
                    requestCompliance: model.requestComplianceConsent
                )
            }
            .photosPicker(
                isPresented: $isPublishPickerPresented,
                selection: $publishPhoto,
                matching: .images,
                preferredItemEncoding: .current
            )
            .onChange(of: publishPhoto) { _, item in
                guard let item else { return }
                model.compose(item)
                publishPhoto = nil
            }
            .sheet(item: $storePresentation) { presentation in
                StoreView(model: model, presentation: presentation)
            }
            .sheet(isPresented: $model.isCompliancePresented) {
                ComplianceConsentView(store: model.social) {
                    model.isCompliancePresented = false
                }
            }
            // The analytics choice lives in the same sheet as age and content safety.
            .task(id: analyticsConsentPromptUserID) {
                guard let userID = analyticsConsentPromptUserID else { return }
                analyticsPromptedAccounts.insert(userID)
                model.isCompliancePresented = true
            }
            .fullScreenCover(item: $onboarding, onDismiss: {
                onboardingPresentationActive = false
            }) { destination in
                switch destination {
                case .theme: ThemePickerView()
                case .tutorial: CameraTutorialView(initialStep: debugTutorialInitialStep)
                }
            }
            .task(id: onboardingRequest) {
                guard let request = onboardingRequest else { return }
                onboardingPresentationActive = true
                if request == .tutorial { cameraTutorialPolicy.didPresent() }
                onboarding = request
            }
            .task(id: isSpotlightTourReady) {
                guard isSpotlightTourReady else { return }
                // Let the camera controls settle after the theme sheet closes.
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled, isSpotlightTourReady else { return }
                CameraSpotlightTour.shared.startIfNeeded()
            }
            .onChange(of: updateGate.requiresUpdate) { _, requiresUpdate in
                if requiresUpdate { CameraSpotlightTour.shared.cancel() }
            }
            // A sheet, page or route opened over the camera would sit under the
            // tour window, so close the tour. Backgrounding alone keeps it.
            .onChange(of: isSpotlightTourReady) { _, ready in
                if !ready && scenePhase == .active { CameraSpotlightTour.shared.cancel() }
            }
            .onAppear {
                model.foregroundChanged(scenePhase == .active)
            }
            .onChange(of: model.social.session?.userID) { _, userID in
                if userID == nil {
                    isPublishPickerPresented = false
                    publishPhoto = nil
                    storePresentation = nil
                    model.closeRoute()
                    model.page = .camera
                }
                // claim_profile_id requires a confirmed age, so a new account
                // must confirm it before the ID screen can succeed.
                if userID != nil, model.social.needsAgeConfirmation {
                    model.isCompliancePresented = true
                }
            }
            .onChange(of: model.social.needsAgeConfirmation) { _, needsAge in
                if needsAge, model.social.session != nil {
                    model.isCompliancePresented = true
                }
            }
            .onOpenURL { model.social.handleAuthCallback($0) }
            .task { await updateGate.refresh() }
            .task { await model.syncSocialReferenceAccess() }
            .task { await model.references.requestPhotoTrackingAccessIfNeeded() }
            .task { await model.references.restoreSelectedReferenceImage() }
            .onChange(of: scenePhase) { _, phase in
                model.foregroundChanged(phase == .active)
                if phase == .active {
                    UIApplication.shared.registerForRemoteNotifications()
                    Task { await updateGate.refresh() }
                    Task {
                        await OfficialTemplateStore.shared.check()
                        model.references.reconcileSavedPhotoAssets()
                        await model.syncSocialReferenceAccess()
                        await model.references.restoreSelectedReferenceImage()
                        await model.social.refreshCompliancePreferences()
                        await model.social.retryPendingDrafts()
                        await model.refreshCommerceForForeground()
                    }
                }
            }
            .overlay {
                if updateGate.requiresUpdate {
                    AppUpdateRequiredView()
                }
            }
            .tint(Brand.pink)
        }
    }

    private var analyticsConsentPromptUserID: UUID? {
        guard let userID = model.social.session?.userID,
              case .loaded(let preferences) = model.social.complianceState,
              preferences.age13OrOver, model.social.hasConfirmedAge,
              !preferences.hasCurrentAnalyticsChoice,
              model.social.hasClaimedProfileID,
              !analyticsPromptedAccounts.contains(userID),
              !onboardingPresentationActive, onboarding == nil,
              !model.isCompliancePresented, model.composer == nil,
              storePresentation == nil, !isPublishPickerPresented,
              model.route == nil, scenePhase == .active else { return nil }
        return userID
    }

    private var isOnboardingBlocked: Bool {
        let needsProfile = model.social.session != nil && !model.social.hasClaimedProfileID
        return onboardingPresentationActive || model.social.authState == .unresolved
            || model.isCompliancePresented
            || analyticsConsentPromptUserID != nil || needsProfile
            || model.composer != nil || storePresentation != nil || isPublishPickerPresented
            || model.route != nil || scenePhase != .active
    }

    private var onboardingRequest: CameraOnboardingPolicy.Destination? {
        CameraOnboardingPolicy.next(
            isCamera: model.page == .camera && model.route == nil,
            hasTheme: AppThemeStore.shared.selection != nil,
            tutorialPending: cameraTutorialPolicy.isPending && !suppressesAutomaticTutorial,
            isBlocked: isOnboardingBlocked
        )
    }

    /// The spotlight tour waits until the theme picker and every other
    /// first-run sheet are out of the way on the camera page, and never runs
    /// over the forced-update screen.
    private var isSpotlightTourReady: Bool {
        !updateGate.requiresUpdate
            && model.page == .camera && model.route == nil
            && AppThemeStore.shared.selection != nil
            && onboardingRequest == nil && !isOnboardingBlocked
    }

    private var debugTutorialInitialStep: CameraTutorialStep {
#if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let flagIndex = arguments.firstIndex(of: "-cameraTutorialStep"),
           arguments.indices.contains(flagIndex + 1),
           let rawValue = Int(arguments[flagIndex + 1]),
           let step = CameraTutorialStep(rawValue: rawValue) {
            return step
        }
#endif
        return .chooseReference
    }

    private func switchPage(forHorizontalDirection direction: CGFloat) {
        guard model.route == nil,
              let page = model.page.adjacentPage(forHorizontalDirection: direction)
        else { return }
        withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
            selectPage(page)
        }
    }

    private var pageSelection: Binding<FirstgramPage> {
        Binding(
            get: { model.page },
            set: { selectPage($0) }
        )
    }

    private func selectPage(_ page: FirstgramPage) {
        if page == .publish {
            guard model.social.canUseSocialFeatures else {
                model.page = model.social.session == nil ? .profile : .camera
                return
            }
        }
        if page == .home, model.page == .home, model.route == nil {
            let feedback = UIImpactFeedbackGenerator(style: .light)
            feedback.prepare()
            feedback.impactOccurred()
            homeRefreshRequestID &+= 1
            return
        }
        if page == .publish {
            guard model.social.session != nil else {
                model.page = .profile
                return
            }
            isPublishPickerPresented = true
            return
        }
        model.page = page
    }

    @ViewBuilder
    private func routeView(_ route: FirstgramRoute) -> some View {
        switch route {
        case .pose:
            TemplateLibraryView(kind: .pose, model: model)
        case .table:
            TemplateLibraryView(kind: .table, model: model)
        case .map:
            EmptyView()
        }
    }
}

enum Brand {
    static var pink: Color { AppThemeStore.shared.current.current }
    static var green: Color { AppThemeStore.shared.current.target }
    static let muted = Color(red: 166 / 255, green: 154 / 255, blue: 162 / 255)
    static let ink = Color(red: 10 / 255, green: 10 / 255, blue: 10 / 255)
    static let mapGreen = Color(red: 0.70, green: 0.82, blue: 0.62)
}

/// Dotted numeric version ("1.0.4"); missing trailing components compare as 0.
struct AppVersion: Comparable {
    let components: [Int]

    init?(_ raw: String) {
        let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var values: [Int] = []
        for part in parts {
            guard let value = Int(part), value >= 0 else { return nil }
            values.append(value)
        }
        components = values
    }

    static var installed: AppVersion? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap(AppVersion.init)
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }
}

/// Reads `public.app_version_policy` and blocks installs below the minimum.
/// Fails open: a missing client, network error or malformed row never blocks,
/// and a previously confirmed block is kept until a successful read lifts it.
@MainActor
final class AppUpdateGate: ObservableObject {
    static let appStoreURL = URL(string: "https://apps.apple.com/app/id6797576033")!

    @Published private(set) var requiresUpdate = false
    private let fetchMinimum: () async throws -> String?
    private let installed: AppVersion?

    init(
        installed: AppVersion? = .installed,
        fetchMinimum: (() async throws -> String?)? = nil
    ) {
        self.installed = installed
        self.fetchMinimum = fetchMinimum ?? {
            guard let client = SupabaseClientProvider.bundled else { return nil }
            struct Row: Decodable { let minimum_supported_version: String }
            let rows: [Row] = try await client
                .from("app_version_policy")
                .select("minimum_supported_version")
                .eq("platform", value: "ios")
                .limit(1)
                .execute()
                .value
            return rows.first?.minimum_supported_version
        }
    }

    func refresh() async {
        guard let installed,
              let raw = try? await fetchMinimum(),
              let minimum = AppVersion(raw) else { return }
        requiresUpdate = installed < minimum
    }
}

private struct AppUpdateRequiredView: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        ZStack {
            Brand.ink.ignoresSafeArea()
            VStack(spacing: 24) {
                Image(systemName: "arrow.down.app.fill")
                    .font(.system(size: 56, weight: .semibold))
                    .foregroundStyle(Brand.pink)
                Text("app_update.required.message")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Button {
                    openURL(AppUpdateGate.appStoreURL)
                } label: {
                    Text("app_update.required.action")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Brand.pink, in: Capsule())
                }
            }
            .padding(.horizontal, 32)
        }
        .accessibilityAddTraits(.isModal)
    }
}

/// Loads loose JPG/PNG files from the application bundle. SwiftUI's name-based
/// image lookup is primarily optimized for asset catalogs and can render a blank
/// view for directly bundled resources on some build configurations.
private struct BundledPhoto: View {
    let resource: String

    private var uiImage: UIImage? {
        if OfficialTemplateStore.isManaged(resource) {
            guard !OfficialTemplateStore.shared.isRevoked(path: resource) else { return nil }
            return UIImage(contentsOfFile: resource)
        }
        let name = resource as NSString
        guard let url = Bundle.main.url(
            forResource: name.deletingPathExtension,
            withExtension: name.pathExtension
        ) else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    var body: some View {
        if let uiImage {
            Image(uiImage: uiImage)
                .resizable()
        } else {
            ZStack {
                Color.white.opacity(0.06)
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.title2)
                    .foregroundStyle(Brand.pink)
            }
        }
    }
}

private struct FirstgramPageSwipeBridge: UIViewRepresentable {
    let isEnabled: Bool
    let onSwipe: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isEnabled: isEnabled, onSwipe: onSwipe)
    }

    func makeUIView(context: Context) -> AttachmentView {
        let view = AttachmentView()
        view.isUserInteractionEnabled = false
        view.onContainerChanged = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }
            coordinator?.install(on: view.window ?? view.superview)
        }
        return view
    }

    func updateUIView(_ uiView: AttachmentView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.onSwipe = onSwipe
        DispatchQueue.main.async { [weak coordinator = context.coordinator, weak uiView] in
            guard let uiView else { return }
            coordinator?.install(on: uiView.window ?? uiView.superview)
        }
    }

    static func dismantleUIView(_ uiView: AttachmentView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    final class AttachmentView: UIView {
        var onContainerChanged: (() -> Void)?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            onContainerChanged?()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onContainerChanged?()
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled: Bool
        var onSwipe: (CGFloat) -> Void
        private weak var installedView: UIView?
        private lazy var recognizer: UIPanGestureRecognizer = {
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            return recognizer
        }()

        init(isEnabled: Bool, onSwipe: @escaping (CGFloat) -> Void) {
            self.isEnabled = isEnabled
            self.onSwipe = onSwipe
        }

        func install(on view: UIView?) {
            guard installedView !== view else { return }
            uninstall()
            guard let view else { return }
            view.addGestureRecognizer(recognizer)
            installedView = view
        }

        func uninstall() {
            installedView?.removeGestureRecognizer(recognizer)
            installedView = nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isEnabled,
                  let view = installedView,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer
            else { return false }

            let velocity = pan.velocity(in: view)
            guard abs(velocity.x) > abs(velocity.y) * 1.2 else { return false }
            let location = pan.location(in: view)
            guard let touchedView = view.hitTest(location, with: nil) else { return true }
            return !isExcludedFromPageSwipe(touchedView, until: view)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard recognizer.state == .ended,
                  let view = installedView
            else { return }
            let translation = recognizer.translation(in: view)
            let velocity = recognizer.velocity(in: view)
            guard abs(translation.x) >= 60 || abs(velocity.x) >= 650 else { return }
            let direction = abs(translation.x) >= 12 ? translation.x : velocity.x
            onSwipe(direction)
        }

        private func isExcludedFromPageSwipe(_ touchedView: UIView, until root: UIView) -> Bool {
            var candidate: UIView? = touchedView
            while let view = candidate, view !== root {
                if view is UIControl || view is UITextView || view is UITextField || view is MKMapView {
                    return true
                }
                if let scrollView = view as? UIScrollView,
                   scrollView.contentSize.width > scrollView.bounds.width + 1 {
                    // The native TabView's page container is also a horizontal
                    // UIScrollView on some iOS releases. Allow that full-height
                    // container through so the bridge can restore page swipes,
                    // while keeping Home's compact card carousel independent.
                    let isFullHeightPageContainer =
                        scrollView.bounds.height >= root.bounds.height * 0.70 &&
                        scrollView.bounds.width >= root.bounds.width * 0.85
                    if !isFullHeightPageContainer { return true }
                }
                if !(view is UIScrollView),
                   view.gestureRecognizers?.contains(where: {
                    $0 !== recognizer && $0 is UIPanGestureRecognizer
                }) == true {
                    return true
                }
                candidate = view.superview
            }
            return false
        }
    }
}

private struct PublishHeaderBoundsKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private struct HomeFeedView: View {
    @ObservedObject var model: FirstgramModel
    let refreshRequestID: Int
    let openStore: () -> Void
    let requestSignIn: () -> Void

    private struct LoadIdentity: Hashable {
        let sessionUserID: UUID?
        let refreshRequestID: Int
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                Color.clear.frame(height: 0).id("home-top")
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("app.name")
                            .font(.system(size: 36, weight: .black))
                            .tracking(-1.7)
                            .foregroundStyle(Brand.pink)
                        Text("home.tagline")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Brand.muted)
                    }
                    Spacer()
                    if model.social.isConfigured, model.social.session != nil {
                        Button {
                            openStore()
                        } label: {
                            Image(systemName: "bag")
                                .font(.title2.bold())
                                .frame(width: 48, height: 48)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("a11y.home.open_store")
                    }
                }
                .padding(.top, 4.8)
                .anchorPreference(key: PublishHeaderBoundsKey.self, value: .bounds) { $0 }

                DesignedHero(model: model)

                Text("home.hit")
                    .font(.title3.bold())
                    .foregroundStyle(.white)

                SocialFeedSection(
                    store: model.social,
                    isActive: model.page == .home,
                    showsCommerceDeletionWarning:
                        model.fcoin.shouldShowCommerceDeletionWarning,
                    requestSignIn: requestSignIn,
                    shoot: model.shoot(post:)
                )
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 34)
        }
        .background(
            RadialGradient(
                colors: [Brand.pink.opacity(0.11), Brand.ink],
                center: .top,
                startRadius: 0,
                endRadius: 430
            )
            .ignoresSafeArea()
        )
        .refreshable {
            LoadingFeedback.refreshStarted()
            let generation = model.social.feedGeneration
            await refresh()
            if model.social.feedGeneration != generation {
                withAnimation { scrollProxy.scrollTo("home-top", anchor: .top) }
            }
        }
        .task(id: LoadIdentity(
            sessionUserID: model.social.session?.userID,
            refreshRequestID: refreshRequestID
        )) {
            await refresh()
        }
        }
    }

    private func refresh() async {
        guard model.social.isConfigured,
              model.social.session == nil || model.social.canUseSocialFeatures else { return }
        if model.social.canUseSocialFeatures {
            await model.social.retryPendingDrafts()
        }
        guard !Task.isCancelled else { return }
        await model.social.loadExplore(reset: true)
    }
}

private struct DesignedHero: View {
    @ObservedObject var model: FirstgramModel

    private static let cardWidth: CGFloat = 142
    private static let cardHeight: CGFloat = 278.67
    private static let containerHeight: CGFloat = 310.67

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                DesignedHeroPanel(
                    image: OfficialTemplateStore.shared.cover(category: "pose") ?? BuiltInTemplateCatalog.poseCoverImageName,
                    label: String(localized: "home.pose")
                ) { model.open(.pose) }

                DesignedHeroPanel(
                    image: OfficialTemplateStore.shared.cover(category: "table") ?? BuiltInTemplateCatalog.tableCoverImageName,
                    label: String(localized: "home.table")
                ) { model.open(.table) }

                Button { model.open(.map) } label: {
                    ZStack {
                        Brand.green.opacity(0.9)
                        Image(systemName: "map.fill")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(Brand.ink.opacity(0.72))
                    }
                    .frame(width: Self.cardWidth, height: Self.cardHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("a11y.home.open_photo_spots")
            }
            .padding(16)
        }
        .frame(height: Self.containerHeight)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(.white.opacity(0.12), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.22), radius: 20, y: 14)
        .simultaneousGesture(
            DragGesture(minimumDistance: 16)
                .onEnded { value in
                    let distance = -value.translation.width
                    let projectedDistance = -value.predictedEndTranslation.width
                    let isHorizontal = distance > 0 && distance > abs(value.translation.height) * 1.25
                    let isIntentional = distance > 88 || (distance > 24 && projectedDistance > 150)
                    if isHorizontal && isIntentional {
                        model.open(.map)
                    }
                }
        )
    }
}

private struct DesignedHeroPanel: View {
    private static let cardWidth: CGFloat = 142
    private static let cardHeight: CGFloat = 278.67

    let image: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .bottomLeading) {
                BundledPhoto(resource: image)
                    .scaledToFill()
                    .frame(width: Self.cardWidth, height: Self.cardHeight)
                    .clipped()

                Text(label)
                    .font(.system(size: 16, weight: .black))
                    .tracking(0.5)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(Color(red: 31 / 255, green: 23 / 255, blue: 23 / 255).opacity(0.95), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.2), lineWidth: 1))
                    .padding(12)
            }
            .frame(width: Self.cardWidth, height: Self.cardHeight)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(.white.opacity(0.12), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }
}

private struct GlassLauncher: View {
    @ObservedObject var model: FirstgramModel

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                LauncherButton(
                    title: String(localized: "home.pose"),
                    subtitle: String(localized: "home.pose.subtitle"),
                    icon: "figure.stand"
                ) { model.open(.pose) }

                LauncherButton(
                    title: String(localized: "home.table"),
                    subtitle: String(localized: "home.table.subtitle"),
                    icon: "fork.knife"
                ) { model.open(.table) }
            }

            Button { model.open(.map) } label: {
                HStack(spacing: 14) {
                    Image(systemName: "map.fill")
                        .font(.title2)
                        .foregroundStyle(Brand.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("home.nearby")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("home.nearby.hint")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.58))
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundStyle(Brand.pink)
                }
                .padding(16)
                .frame(maxWidth: .infinity)
                .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 20))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("a11y.home.open_photo_spots")
        }
        .padding(13)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .stroke(.white.opacity(0.15), lineWidth: 1)
        }
        .gesture(
            DragGesture(minimumDistance: 16)
                .onEnded { value in
                    let distance = -value.translation.width
                    let projectedDistance = -value.predictedEndTranslation.width
                    let isHorizontal = distance > 0 && distance > abs(value.translation.height) * 1.25
                    let isIntentional = distance > 88 || (distance > 24 && projectedDistance > 150)
                    if isHorizontal && isIntentional {
                        model.open(.map)
                    }
                }
        )
    }
}

private struct LauncherButton: View {
    let title: String
    let subtitle: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: icon)
                    .font(.title)
                    .foregroundStyle(Brand.green)
                Text(title)
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.58))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
    }
}

private enum TemplateKind {
    case pose, table

    var title: String {
        switch self {
        case .pose: return String(localized: "templates.pose.title")
        case .table: return String(localized: "templates.table.title")
        }
    }

    var icon: String {
        switch self {
        case .pose: return "figure.stand"
        case .table: return "fork.knife"
        }
    }

    var analyticsKind: String { self == .pose ? "pose" : "table" }
}

private struct TemplateCard: Identifiable {
    let id: Int
    let image: String
    let referenceID: String
    var brandTemplate: BrandTemplate? = nil
}

private struct TemplateLibraryView: View {
    let kind: TemplateKind
    @ObservedObject var model: FirstgramModel
    @State private var selected: TemplateCard?
    @State private var scrollBounds: CGRect = .zero
    @ObservedObject private var analytics = BehaviorAnalytics.shared

    private var cards: [TemplateCard] {
        let remote = analytics.templates.filter { $0.kind == (kind == .pose ? "pose" : "table") && $0.isActive }
        if !remote.isEmpty {
            return remote.enumerated().map { TemplateCard(id: $0.offset, image: "", referenceID: $0.element.template_id.uuidString, brandTemplate: $0.element) }
        }
        let items = kind == .table ? model.references.tableTemplateItems : model.references.poseTemplateItems
        return items.enumerated().map { index, item in
            let resource = item.imageLocation.hasPrefix("bundle:") ? String(item.imageLocation.dropFirst(7)) : item.imageLocation
            return TemplateCard(id: index, image: resource, referenceID: item.id)
        }
    }

    var body: some View {
        ZStack {
            Brand.ink.ignoresSafeArea()
            VStack(spacing: 0) {
                GlassHeader(title: kind.title) { model.closeRoute() }
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        LazyVGrid(
                            columns: [GridItem(.flexible()), GridItem(.flexible())],
                            spacing: 12
                        ) {
                            ForEach(cards) { card in
                                Button {
                                    if card.brandTemplate == nil {
                                        BehaviorAnalytics.shared.recordTemplateInteraction(
                                            "template_photo_opened",
                                            kind: kind.analyticsKind,
                                            referenceID: card.referenceID
                                        )
                                    }
                                    withAnimation(
                                        .spring(response: 0.34, dampingFraction: 0.86)
                                    ) {
                                        selected = card
                                    }
                                } label: {
                                    TemplateArtwork(card: card, kind: kind, tracksImpression: selected == nil, visibleBounds: scrollBounds)
                                        .id(card.brandTemplate?.creative_id.uuidString ?? card.referenceID)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                    }
                    .padding(14)
                    .padding(.bottom, 24)
                }
                .background {
                    GeometryReader { geometry in
                        Color.clear.onAppear { scrollBounds = geometry.frame(in: .global) }
                            .onChange(of: geometry.frame(in: .global)) { _, frame in scrollBounds = frame }
                    }
                }
            }

            if let selected {
                TemplateExpandedPreview(
                    card: selected,
                    kind: kind,
                    references: model.references,
                    close: {
                        withAnimation(.easeOut(duration: 0.22)) { self.selected = nil }
                    },
                    save: saveSelected,
                    shoot: {
                        if let brand = selected.brandTemplate { model.shootBrand(brand) }
                        else { model.shoot(referenceID: selected.referenceID) }
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(10)
            }

        }

    }

    @MainActor
    private func saveSelected() async -> Bool {
        guard let selected else { return false }
        if let brand = selected.brandTemplate {
            // Removing an existing save must also work offline.
            let item = model.references.savedItems.first {
                $0.brandTemplate?.template_id == brand.template_id
            }
            let resolved: ReferenceItem?
            if let item { resolved = item }
            else { resolved = await model.references.cacheBrandTemplate(brand) }
            guard !Task.isCancelled, let resolved else { return false }
            model.references.toggleSaved(resolved, entry: "home_template")
            return true
        }
        guard let item = model.references.hitItems.first(where: {
            $0.id == selected.referenceID
        }) else { return false }
        model.references.toggleSaved(item, entry: "home_template")
        return true
    }

}

private struct TemplateExpandedPreview: View {
    let card: TemplateCard
    let kind: TemplateKind
    let references: ReferenceStore
    let close: () -> Void
    let save: () async -> Bool
    let shoot: () -> Void
    @GestureState private var pinchScale: CGFloat = 1
    @State private var isSaved = false
    @State private var isSaving = false
    @State private var saveFailed = false

    private func refreshSavedState() {
        isSaved = references.savedItems.contains { item in
            if let brand = card.brandTemplate {
                return item.brandTemplate?.template_id == brand.template_id
            }
            return item.id == card.referenceID || item.id == "saved-\(card.referenceID)"
        }
    }

    private var resource: String {
        switch kind {
        case .pose, .table: return card.image
        }
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.opacity(0.96)
                    .ignoresSafeArea()
                    .onTapGesture(perform: close)

                VStack(spacing: 18) {
                    HStack {
                        Button(action: close) {
                            Image(systemName: "chevron.left")
                                .font(.title3.bold())
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .accessibilityLabel("nav.back")
                        Spacer()
                    }

                    TemplatePhoto(card: card, tracksImpression: false, templateKind: kind.analyticsKind)
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .frame(height: proxy.size.height * 0.70)
                        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 28, style: .continuous)
                                .stroke(.white.opacity(0.16), lineWidth: 1)
                        }
                        .scaleEffect(pinchScale)
                        .gesture(
                            MagnifyGesture()
                                .updating($pinchScale) { value, state, _ in
                                    state = min(max(value.magnification, 1), 4)
                                }
                        )
                        .shadow(color: .black.opacity(0.55), radius: 24, y: 14)

                    HStack(spacing: 10) {
                        PreviewActionButton(
                            title: saveFailed ? "Retry" : (isSaved ? "Saved" : "Save"),
                            icon: saveFailed ? "arrow.clockwise" : (isSaved ? "bookmark.fill" : "bookmark"),
                            foreground: Brand.green,
                            fill: isSaved ? Brand.green.opacity(0.18) : .white.opacity(0.075),
                            disabled: isSaving,
                            isLoading: isSaving,
                            action: {
                                guard !isSaving else { return }
                                saveFailed = false
                                isSaving = true
                            }
                        )
                        PreviewActionButton(
                            title: "visit",
                            icon: card.brandTemplate == nil ? "" : "arrow.up.right",
                            foreground: Brand.pink,
                            showsVisitEye: card.brandTemplate == nil,
                            accessibilityLabel: "visit",
                            action: {
                                if let brand = card.brandTemplate {
                                    guard let url = brand.destination_url, url.scheme == "https" else { return }
                                    BehaviorAnalytics.shared.adEvent("ad_visit_clicked", template: brand, entry: "home_template")
                                    UIApplication.shared.open(url)
                                } else {
                                    BehaviorAnalytics.shared.recordTemplateInteraction("template_visit_clicked", kind: kind.analyticsKind, referenceID: card.referenceID)
                                    UIApplication.shared.open(BuiltInTemplateCatalog.visitURL(referenceID: card.referenceID))
                                }
                            }
                        )
                        PreviewActionButton(
                            title: "reference", icon: "camera.fill",
                            foreground: .black,
                            fill: Brand.pink,
                            action: shoot
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, max(proxy.safeAreaInsets.bottom, 14))
            }
        }
        .onAppear(perform: refreshSavedState)
        .onReceive(NotificationCenter.default.publisher(for: .firstgramReferenceChanged)) { _ in
            refreshSavedState()
        }
        .task(id: isSaving) {
            guard isSaving else { return }
            let succeeded = await save()
            guard !Task.isCancelled else { return }
            refreshSavedState()
            saveFailed = !succeeded
            isSaving = false
            UINotificationFeedbackGenerator().notificationOccurred(succeeded ? .success : .error)
        }
    }
}

private struct PreviewActionButton: View {
    let title: String
    let icon: String
    let foreground: Color
    var fill: Color = .white.opacity(0.075)
    var disabled = false
    var isLoading = false
    var showsVisitEye = false
    var accessibilityLabel: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Group {
                    if isLoading { ProgressView().tint(foreground) }
                    else if showsVisitEye { VisitEyeIcon() }
                    else { Image(systemName: icon).font(.system(size: 19, weight: .bold)) }
                }
                .frame(width: 30, height: 28)
                Text(title)
                    .font(.caption.bold())
            }
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
            .frame(height: 68)
            .background(fill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(.white.opacity(0.13), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .frame(minWidth: 44, minHeight: 68)
        .accessibilityLabel(accessibilityLabel ?? title)
        .disabled(disabled)
        .opacity(disabled ? 0.46 : 1)
    }
}

private struct VisitEyeIcon: View {
    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width, h = proxy.size.height
            ZStack {
                Circle()
                    .fill(Brand.pink.opacity(0.22))
                    .overlay { Circle().stroke(Brand.pink, lineWidth: 1.4) }
                    .frame(width: h * 0.43, height: h * 0.43)
                    .position(x: w * 0.5, y: h * 0.54)
                Circle()
                    .fill(Color.black.opacity(0.9))
                    .frame(width: h * 0.21, height: h * 0.21)
                    .position(x: w * 0.5, y: h * 0.54)
                Circle()
                    .fill(Brand.pink)
                    .frame(width: h * 0.065, height: h * 0.065)
                    .position(x: w * 0.55, y: h * 0.49)
                Circle()
                    .fill(Color.white)
                    .frame(width: h * 0.10, height: h * 0.10)
                    .position(x: w * 0.43, y: h * 0.46)
                Path { path in
                    path.move(to: CGPoint(x: w * 0.05, y: h * 0.56))
                    path.addCurve(to: CGPoint(x: w * 0.95, y: h * 0.56), control1: CGPoint(x: w * 0.27, y: h * 0.05), control2: CGPoint(x: w * 0.72, y: h * 0.05))
                    path.addCurve(to: CGPoint(x: w * 0.05, y: h * 0.56), control1: CGPoint(x: w * 0.72, y: h * 0.94), control2: CGPoint(x: w * 0.27, y: h * 0.94))
                }
                .stroke(Brand.pink, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                Path { path in
                    path.move(to: CGPoint(x: w * 0.24, y: h * 0.24))
                    path.addQuadCurve(to: CGPoint(x: w * 0.76, y: h * 0.24), control: CGPoint(x: w * 0.5, y: h * 0.02))
                }
                .stroke(Color.white.opacity(0.78), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                Path { path in
                    path.move(to: CGPoint(x: w * 0.31, y: h * 0.31))
                    path.addQuadCurve(to: CGPoint(x: w * 0.69, y: h * 0.31), control: CGPoint(x: w * 0.5, y: h * 0.15))
                }
                .stroke(Brand.pink.opacity(0.85), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
                Path { path in
                    for (x, dx, dy) in [(0.21, -0.08, -0.12), (0.34, -0.04, -0.16), (0.48, 0.0, -0.17), (0.62, 0.04, -0.15), (0.76, 0.08, -0.11)] {
                        path.move(to: CGPoint(x: w * x, y: h * 0.20))
                        path.addQuadCurve(to: CGPoint(x: w * (x + dx), y: h * (0.20 + dy)), control: CGPoint(x: w * (x + dx * 0.4), y: h * (0.12 + dy)))
                    }
                }
                .stroke(Brand.pink, style: StrokeStyle(lineWidth: 1.55, lineCap: .round))
                sparkle(center: CGPoint(x: w * 0.88, y: h * 0.23), radius: 3.3).fill(.white)
                sparkle(center: CGPoint(x: w * 0.08, y: h * 0.34), radius: 2.1).fill(Brand.pink)
            }
        }
        .accessibilityHidden(true)
    }

    private func sparkle(center: CGPoint, radius: CGFloat) -> Path {
        Path { path in
            path.move(to: CGPoint(x: center.x, y: center.y - radius))
            path.addQuadCurve(to: CGPoint(x: center.x + radius, y: center.y), control: center)
            path.addQuadCurve(to: CGPoint(x: center.x, y: center.y + radius), control: center)
            path.addQuadCurve(to: CGPoint(x: center.x - radius, y: center.y), control: center)
            path.addQuadCurve(to: CGPoint(x: center.x, y: center.y - radius), control: center)
            path.closeSubpath()
        }
    }
}

private struct TemplatePhoto: View {
    let card: TemplateCard
    let tracksImpression: Bool
    let templateKind: String
    var visibleBounds: CGRect = UIScreen.main.bounds
    @State private var exposure: Task<Void, Never>?
    @State private var imageLoaded = false
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        Group {
            if let brand = card.brandTemplate {
                AsyncImage(url: brand.image_url) { phase in
                    if let image = phase.image { image.resizable().onAppear { imageLoaded = true } } else { Color.clear.onAppear { imageLoaded = false } }
                }
            } else { BundledPhoto(resource: card.image) }
        }
        .overlay {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { mark(geometry.frame(in: .global)) }
                    .onChange(of: geometry.frame(in: .global)) { _, frame in mark(frame) }
                    .onChange(of: scenePhase) { _, _ in mark(geometry.frame(in: .global)) }
                    .onChange(of: tracksImpression) { _, _ in mark(geometry.frame(in: .global)) }
                    .onChange(of: visibleBounds) { _, _ in mark(geometry.frame(in: .global)) }
                    .onChange(of: imageLoaded) { _, _ in mark(geometry.frame(in: .global)) }
            }
        }
        .onDisappear { exposure?.cancel(); exposure = nil }
    }
    private func mark(_ frame: CGRect) {
        let visible = frame.intersection(visibleBounds)
        guard tracksImpression, (card.brandTemplate == nil || imageLoaded), scenePhase == .active, frame.width > 0, frame.height > 0,
              !visible.isNull, visible.width * visible.height >= frame.width * frame.height * 0.5 else {
            exposure?.cancel(); exposure = nil; return
        }
        guard exposure == nil else { return }
        exposure = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            if let brand = card.brandTemplate {
                if brand.isActive { BehaviorAnalytics.shared.markBrandExposure(brand) }
            } else {
                BehaviorAnalytics.shared.markTemplateExposure(kind: templateKind, referenceID: card.referenceID)
            }
        }
    }
}

private struct TemplateArtwork: View {
    let card: TemplateCard
    let kind: TemplateKind
    var tracksImpression = true
    var visibleBounds: CGRect = UIScreen.main.bounds

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                TemplatePhoto(card: card, tracksImpression: tracksImpression, templateKind: kind.analyticsKind, visibleBounds: visibleBounds)
                    .scaledToFill()
            }
            .frame(height: 245)
            .frame(maxWidth: .infinity)
            .clipped()

            if kind == .pose {
                PoseBadge()
                    .frame(width: 48, height: 64)
            } else {
                Image(systemName: "circle.grid.3x3.fill")
                    .font(.title2)
                    .foregroundStyle(Brand.green)
                    .padding(11)
                    .background(.black.opacity(0.62), in: Circle())
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Brand.green.opacity(0.46), lineWidth: 1)
        }
    }
}

private struct PoseBadge: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            let x = size.width / 2
            path.addEllipse(in: CGRect(x: x - 5, y: 5, width: 10, height: 10))
            path.move(to: CGPoint(x: x, y: 16)); path.addLine(to: CGPoint(x: x, y: 37))
            path.move(to: CGPoint(x: x, y: 22)); path.addLine(to: CGPoint(x: 10, y: 31))
            path.move(to: CGPoint(x: x, y: 22)); path.addLine(to: CGPoint(x: size.width - 10, y: 29))
            path.move(to: CGPoint(x: x, y: 37)); path.addLine(to: CGPoint(x: 14, y: size.height - 6))
            path.move(to: CGPoint(x: x, y: 37)); path.addLine(to: CGPoint(x: size.width - 12, y: size.height - 6))
            context.stroke(path, with: .color(Brand.green), lineWidth: 2.4)
        }
        .padding(5)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
        .padding(9)
    }
}

private struct TableStillLife: View {
    let seed: Int

    var body: some View {
        ZStack {
            LinearGradient(
                colors: seed.isMultiple(of: 2)
                    ? [Color.brown.opacity(0.9), Color.orange.opacity(0.35)]
                    : [Color(red: 0.18, green: 0.26, blue: 0.18), Color.black],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            Circle().fill(.white.opacity(0.94)).frame(width: 96).offset(x: -30, y: -42)
            Circle().fill(Brand.pink.opacity(0.84)).frame(width: 74).offset(x: 38, y: 20)
            Circle().fill(Brand.green.opacity(0.82)).frame(width: 58).offset(x: -43, y: 62)
            ForEach(0..<3) { index in
                Circle()
                    .stroke(.black.opacity(0.34), lineWidth: 2)
                    .frame(width: CGFloat(30 + index * 5))
                    .offset(x: CGFloat([-30, 38, -43][index]), y: CGFloat([-42, 20, 62][index]))
            }
        }
    }
}

private struct GlassHeader: View {
    let title: String
    let back: () -> Void

    var body: some View {
        HStack {
            Button(action: back) {
                Image(systemName: "chevron.left")
                    .font(.title3.bold())
                    .frame(width: 42, height: 42)
                    .background(.white.opacity(0.08), in: Circle())
            }
            .accessibilityLabel("nav.back")
            Spacer()
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
            Spacer()
            Color.clear.frame(width: 42, height: 42)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(.ultraThinMaterial)
    }
}

private struct PhotoSpot: Identifiable {
    let id: Int
    let name: String
    let subtitle: String
    let coordinate: CLLocationCoordinate2D
    let popularity: Double
    let referenceID: String
    let previewResources: [String]
    var instagramReference: InstagramPermalink? = nil
}

private struct HotSpotMapView: View {
    @ObservedObject var model: FirstgramModel
    @State private var position: MapCameraPosition = .region(
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 25.038, longitude: 121.565),
            span: MKCoordinateSpan(latitudeDelta: 0.085, longitudeDelta: 0.085)
        )
    )
    @State private var selected: PhotoSpot?
    @State private var ranking = 0

    private var spots: [PhotoSpot] {
        let defaultPreviews = [
            "pose-template-01.jpg",
            "pose-template-04.jpg",
            "pose-template-06.jpg"
        ]
        let taipeiReferenceID = model.references.hasTaipei101Pilot
            ? ReferenceStore.taipei101PilotReferenceID
            : "hit-pose-01"
        let taipeiPreviews = model.references.hasTaipei101Pilot
            ? [ReferenceStore.taipei101PilotResource]
            : defaultPreviews
        return [
            PhotoSpot(id: 0, name: String(localized: "spot.taipei_101"), subtitle: shotCount(1_200), coordinate: .init(latitude: 25.0339, longitude: 121.5645), popularity: 1.0, referenceID: taipeiReferenceID, previewResources: taipeiPreviews),
            PhotoSpot(id: 1, name: String(localized: "spot.huashan"), subtitle: shotCount(842), coordinate: .init(latitude: 25.0441, longitude: 121.5294), popularity: 0.82, referenceID: "hit-pose-06", previewResources: defaultPreviews),
            PhotoSpot(id: 2, name: String(localized: "spot.songshan"), subtitle: shotCount(735), coordinate: .init(latitude: 25.0437, longitude: 121.5607), popularity: 0.76, referenceID: "hit-pose-02", previewResources: defaultPreviews),
            PhotoSpot(id: 3, name: String(localized: "spot.elephant_mountain"), subtitle: shotCount(689), coordinate: .init(latitude: 25.0274, longitude: 121.5708), popularity: 0.72, referenceID: "hit-pose-04", previewResources: defaultPreviews),
            PhotoSpot(id: 4, name: String(localized: "spot.daan_park"), subtitle: shotCount(451), coordinate: .init(latitude: 25.0297, longitude: 121.5357), popularity: 0.61, referenceID: "hit-pose-04", previewResources: defaultPreviews),
            PhotoSpot(id: 5, name: String(localized: "spot.raohe"), subtitle: shotCount(398), coordinate: .init(latitude: 25.0509, longitude: 121.5775), popularity: 0.56, referenceID: "hit-pose-06", previewResources: defaultPreviews)
        ]
    }

    private func shotCount(_ count: Int64) -> String {
        String.localizedStringWithFormat(
            String(localized: "spots.shot_count"),
            count
        )
    }

    var body: some View {
        ZStack(alignment: .top) {
            Map(position: $position) {
                ForEach(spots) { spot in
                    Annotation(spot.name, coordinate: spot.coordinate) {
                        Button { selected = spot } label: {
                            ZStack {
                                Circle()
                                    .fill(Brand.pink)
                                    .frame(width: 30 + 26 * spot.popularity, height: 30 + 26 * spot.popularity)
                                    .shadow(color: Brand.pink.opacity(0.55), radius: 8)
                                Image(systemName: "camera.fill")
                                    .font(.system(size: 12 + 7 * spot.popularity, weight: .bold))
                                    .foregroundStyle(.black)
                            }
                        }
                    }
                }
            }
            .mapStyle(.standard(pointsOfInterest: .all, showsTraffic: false))
            .overlay(Brand.mapGreen.opacity(0.10).allowsHitTesting(false))
            .ignoresSafeArea()

            GlassHeader(
                title: String(localized: "spots.title")
            ) { model.closeRoute() }

            if let selected {
                VStack {
                    Spacer()
                    SpotSheet(
                        spot: selected,
                        ranking: $ranking,
                        instagramHumanBoxes: model.instagramHumanBoxes
                    ) {
                        model.shoot(referenceID: selected.referenceID, entry: "map")
                    }
                    .padding(14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: selected?.id)
    }
}

private struct SpotSheet: View {
    let spot: PhotoSpot
    @Binding var ranking: Int
    let instagramHumanBoxes: InstagramHumanBoxStore
    let shoot: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(spot.name).font(.title3.bold())
                    Text(spot.subtitle).font(.caption).foregroundStyle(Brand.green)
                }
                Spacer()
                Button(action: shoot) {
                    Image(systemName: "camera.fill")
                        .font(.title3)
                        .foregroundStyle(.black)
                        .frame(width: 50, height: 50)
                        .background(Brand.pink, in: Circle())
                }
                .accessibilityLabel("a11y.location.shoot")
            }

            Picker("spots.ranking", selection: $ranking) {
                Text("spots.popular").tag(0)
                Text("spots.new").tag(1)
            }
            .pickerStyle(.segmented)

            if let instagramReference = spot.instagramReference {
                InstagramEmbedReferenceView(
                    permalink: instagramReference
                ) { rectangles in
                    instagramHumanBoxes.replace(
                        rectangles,
                        for: instagramReference
                    )
                }
                .frame(height: 520)
                .clipShape(RoundedRectangle(cornerRadius: 13))
            } else {
                HStack(spacing: 8) {
                    ForEach(spot.previewResources, id: \.self) { name in
                        BundledPhoto(resource: name)
                            .scaledToFill()
                            .frame(maxWidth: .infinity)
                            .frame(height: 92)
                            .clipShape(RoundedRectangle(cornerRadius: 13))
                    }
                }
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(.white.opacity(0.18), lineWidth: 1)
        }
    }
}

private struct CameraHost: UIViewControllerRepresentable {
    let referenceStore: ReferenceStore
    let isActive: Bool
    let isOnboardingPresented: Bool
    let canShare: Bool
    let shareSessionUserID: UUID?
    let onAIAlignmentChanged: (Bool) -> Void
    let onCapturedPhoto: (CapturedPostPhoto) -> Void

    func makeUIViewController(context: Context) -> CameraViewController {
        let controller = CameraViewController(referenceStore: referenceStore)
        controller.onAIAlignmentChanged = { enabled in
            DispatchQueue.main.async { onAIAlignmentChanged(enabled) }
        }
        controller.setOnboardingPresented(isOnboardingPresented)
        controller.onCapturedPhoto = onCapturedPhoto
        controller.canShareCapturedPhoto = canShare
        controller.setShareSessionUserID(shareSessionUserID)
        controller.loadViewIfNeeded()
        controller.setCameraActive(isActive)
        return controller
    }

    func updateUIViewController(_ uiViewController: CameraViewController, context: Context) {
        uiViewController.onAIAlignmentChanged = { enabled in
            DispatchQueue.main.async { onAIAlignmentChanged(enabled) }
        }
        uiViewController.setOnboardingPresented(isOnboardingPresented)
        uiViewController.onCapturedPhoto = onCapturedPhoto
        uiViewController.canShareCapturedPhoto = canShare
        uiViewController.setShareSessionUserID(shareSessionUserID)
        uiViewController.setCameraActive(isActive)
    }
}
