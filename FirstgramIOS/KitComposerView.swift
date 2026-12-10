import SwiftUI
import PhotosUI
import MapKit
import UIKit
import UniformTypeIdentifiers

struct KitPhotoEdit: Identifiable, @unchecked Sendable {
    let id = UUID()
    var image: UIImage? = nil
    var previewImage: UIImage? = nil
    var imageJPEG: Data? = nil
    var previewJPEG: Data? = nil
    var location: LocationSummary?
    var description: String = ""
    var aspect: PhotoAspectOption = .ratio4x3
    var quarterTurns: Int = 0
    var cropRect: CGRect?

    init() {}

    init(asset: CreatorKitImportedAsset) {
        image = asset.sourceImage
        previewImage = asset.previewImage
        imageJPEG = asset.sourceJPEG
        previewJPEG = asset.previewJPEG
    }
}

private actor KitDraftSaveQueue {
    private var latestRevisionByUser: [UUID: TimeInterval] = [:]

    func save(
        _ drafts: [KitDraft],
        for userID: UUID,
        revision: TimeInterval,
        store: KitDraftDiskStore
    ) {
        guard revision >= (latestRevisionByUser[userID] ?? 0) else { return }
        latestRevisionByUser[userID] = revision
        store.save(drafts, for: userID)
    }
}

enum CreatorKitPublishPolicy {
    static func canPublish(
        title: String,
        photos: [KitPhotoEdit],
        requiredPhotoCount: Int,
        hasAcceptedRights: Bool,
        isModerationEligible: Bool
    ) -> Bool {
        CreatorKitPublishReadiness.evaluate(
            title: title,
            photos: photos,
            requiredPhotoCount: requiredPhotoCount,
            hasAcceptedRights: hasAcceptedRights,
            isModerationEligible: isModerationEligible
        ).isReady
    }
}

enum CreatorKitPublishRequirement: Equatable, Hashable {
    case title
    case photos(actual: Int, required: Int)
    case photoProcessing
    case rights
    case moderationConsent

    var message: String {
        switch self {
        case .title:
            return String(localized: "kit_editor.publish_missing_title")
        case .photos(let actual, let required):
            return String.localizedStringWithFormat(
                String(localized: "kit_editor.publish_missing_photos"),
                actual,
                required
            )
        case .photoProcessing:
            return String(localized: "kit_editor.publish_photo_processing")
        case .rights:
            return String(localized: "kit_editor.publish_rights_required")
        case .moderationConsent:
            return String(localized: "kit_editor.publish_compliance_required")
        }
    }
}

struct CreatorKitPublishReadiness: Equatable {
    let requirements: [CreatorKitPublishRequirement]

    var isReady: Bool { requirements.isEmpty }

    var message: String {
        requirements.map(\.message).joined(separator: "\n")
    }

    static func evaluate(
        title: String,
        photos: [KitPhotoEdit],
        requiredPhotoCount: Int,
        hasAcceptedRights: Bool,
        isModerationEligible: Bool
    ) -> CreatorKitPublishReadiness {
        var requirements: [CreatorKitPublishRequirement] = []
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            requirements.append(.title)
        }
        if photos.count != requiredPhotoCount {
            requirements.append(.photos(actual: photos.count, required: requiredPhotoCount))
        }
        if photos.contains(where: { $0.image == nil }) {
            requirements.append(.photoProcessing)
        }
        if !hasAcceptedRights {
            requirements.append(.rights)
        }
        if !isModerationEligible {
            requirements.append(.moderationConsent)
        }
        return .init(requirements: requirements)
    }
}

enum CreatorKitImportPolicy {
    /// Returns the number of assets that may be committed as one atomic batch.
    /// A partial or empty preparation is rejected so the existing draft remains
    /// unchanged when an import is cancelled or one asset fails.
    static func commitCount(
        selectedCount: Int,
        preparedCount: Int,
        existingCount: Int,
        maximum: Int
    ) -> Int? {
        guard selectedCount > 0,
              preparedCount == selectedCount,
              existingCount >= 0,
              existingCount < maximum else { return nil }
        return min(preparedCount, maximum - existingCount)
    }
}

struct KitComposerView: View {
    @ObservedObject var social: SocialStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var title = ""
    @State private var kitDescription = ""
    @State private var price = 30
    @State private var photos: [KitPhotoEdit] = []
    @State private var batchPickerItems: [PhotosPickerItem] = []
    @State private var importTask: Task<Void, Never>?
    @State private var isImporting = false
    @State private var editing: EditIndex?
    @State private var draggingID: KitPhotoEdit.ID?
    @State private var isSubmitting = false
    @State private var publishAlert: PublishAlert?
    @State private var hasAcceptedRights = false
    @State private var showingRightsTerms = false
    @State private var drafts: [KitDraft] = []
    @State private var currentDraftID: UUID?
    @State private var didFinishComposer = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case title
        case description
    }

    private let priceTiers = [30, 40, 60]
    private let maxPhotos = 6
    private let columns = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
    private let draftStore = KitDraftDiskStore()
    private let rightsAcceptanceStore = CreatorKitRightsAcceptanceStore()
    private static let draftSaveQueue = KitDraftSaveQueue()

    private var currentUserID: UUID? { social.session?.userID }

    private var publishReadiness: CreatorKitPublishReadiness {
        CreatorKitPublishReadiness.evaluate(
            title: title,
            photos: photos,
            requiredPhotoCount: maxPhotos,
            hasAcceptedRights: hasAcceptedRights,
            isModerationEligible: social.isModerationEligible
        )
    }

    private var canSaveDraft: Bool {
        currentDraftID != nil ||
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !kitDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            photos.contains { $0.image != nil }
    }

    private var isComposerEmpty: Bool {
        currentDraftID == nil &&
            title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            kitDescription.isEmpty &&
            photos.allSatisfy { $0.image == nil }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    draftsSection
                    VStack(alignment: .leading, spacing: 6) {
                        requiredLabel("kit_editor.name")
                        TextField("kit_editor.name", text: $title)
                            .textFieldStyle(.roundedBorder)
                            .focused($focusedField, equals: .title)
                    }
                    TextField("kit_editor.description", text: $kitDescription, axis: .vertical)
                        .lineLimit(2...4)
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedField, equals: .description)
                    Picker("kit_editor.price", selection: $price) {
                        ForEach(priceTiers, id: \.self) { tier in
                            Text("\(tier)").tag(tier)
                        }
                    }
                    .pickerStyle(.segmented)

                    if !hasAcceptedRights || !social.isModerationEligible {
                        Button("kit_editor.rights.open", action: openRightsTerms)
                            .disabled(isSubmitting || isImporting)
                    }

                    HStack {
                        requiredLabel("kit_editor.photos")
                        Spacer()
                        Text("\(photos.count)/\(maxPhotos)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(Array(photos.enumerated()), id: \.element.id) { index, photo in
                            filledTile(photo, isCover: index == 0)
                                .onTapGesture { editing = EditIndex(id: photo.id) }
                                .onDrag {
                                    draggingID = photo.id
                                    return NSItemProvider(object: photo.id.uuidString as NSString)
                                }
                                .onDrop(
                                    of: [.text],
                                    delegate: KitPhotoDropDelegate(
                                        item: photo,
                                        photos: $photos,
                                        dragging: $draggingID
                                    )
                                )
                        }
                        if isImporting {
                            importProgressTile(isCover: photos.isEmpty)
                        } else if photos.count < maxPhotos {
                            PhotosPicker(
                                selection: $batchPickerItems,
                                maxSelectionCount: maxPhotos - photos.count,
                                selectionBehavior: .ordered,
                                matching: .images
                            ) {
                            addTile(isCover: photos.isEmpty)
                            }
                            .onChange(of: batchPickerItems) { _, items in
                                guard !items.isEmpty, !isImporting else {
                                    batchPickerItems = []
                                    return
                                }
                                isImporting = true
                                importTask = Task { await importPhotos(items) }
                            }
                        }
                    }
                    coverNotice
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .disabled(isSubmitting)
            .interactiveDismissDisabled(isSubmitting)
            .navigationTitle("kit_editor.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("nav.cancel") { saveDraftAndDismiss() }
                        .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSubmitting {
                        ProgressView()
                    } else {
                        Button("kit_editor.publish") { Task { await publish() } }
                            .disabled(isImporting)
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("kit_editor.save_draft") { saveDraftAndDismiss() }
                        .disabled(!canSaveDraft || isSubmitting)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button {
                        focusedField = nil
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                    }
                }
            }
            .onAppear {
                reloadDrafts()
                reloadRightsAcceptance()
            }
            .task(id: currentUserID) {
                guard currentUserID != nil else { return }
                await social.refreshCompliancePreferences()
                reloadRightsAcceptance()
            }
            .onDisappear {
                cancelImport()
                persistDraftIfNeeded()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .inactive || phase == .background {
                    persistDraftIfNeeded()
                }
            }
            .sheet(item: $editing, onDismiss: {
                photos.removeAll { $0.image == nil }
                persistDraftIfNeeded()
            }) { edit in
                if let index = photos.firstIndex(where: { $0.id == edit.id }) {
                    KitPhotoEditorView(photo: $photos[index], position: index + 1)
                }
            }
            .sheet(isPresented: $showingRightsTerms) {
                ComplianceConsentView(
                    store: social,
                    mode: .creatorKit,
                    onConsentSaved: acceptCreatorKitRights
                ) {
                    showingRightsTerms = false
                }
            }
            .alert(item: $publishAlert) { alert in
                Alert(
                    title: Text(alert.title),
                    message: Text(alert.message),
                    dismissButton: .default(Text("common.ok"))
                )
            }
        }
    }

    private func requiredLabel(_ key: LocalizedStringKey) -> some View {
        HStack(spacing: 3) {
            Text(key)
            Text("*")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
        }
        .font(.subheadline.weight(.semibold))
    }

    private enum PublishAlert: Identifiable {
        case requirements(String)
        case failure(String)

        var id: String {
            switch self {
            case .requirements: return "requirements"
            case .failure: return "failure"
            }
        }

        var title: LocalizedStringKey {
            switch self {
            case .requirements: return "kit_editor.publish_requirements"
            case .failure: return "kit_editor.publish_failed"
            }
        }

        var message: String {
            switch self {
            case .requirements(let message), .failure(let message): return message
            }
        }
    }

    @ViewBuilder
    private var draftsSection: some View {
        if isComposerEmpty && !drafts.isEmpty {
            VStack(spacing: 8) {
                ForEach(drafts) { draft in
                    HStack(spacing: 10) {
                        draftThumb(draft)
                        VStack(alignment: .leading, spacing: 2) {
                            let trimmedTitle = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmedTitle.isEmpty {
                                Text(trimmedTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                            }
                            Label("\(draft.photos.count)/\(maxPhotos)", systemImage: "photo.on.rectangle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            deleteDraft(draft)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("a11y.kit.delete_draft")
                    }
                    .padding(10)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                    .onTapGesture { loadDraft(draft) }
                }
                Divider().padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private func draftThumb(_ draft: KitDraft) -> some View {
        if let data = draft.photos.first?.imageJPEG, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            RoundedRectangle(cornerRadius: 8)
                .fill(.gray.opacity(0.15))
                .frame(width: 44, height: 44)
        }
    }

    @ViewBuilder
    private func filledTile(_ photo: KitPhotoEdit, isCover: Bool) -> some View {
        ZStack {
            if let processed = processed(photo) {
                Image(uiImage: processed)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle().fill(.gray.opacity(0.15))
                ProgressView()
            }
        }
        .frame(height: 120)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(isCover ? Brand.pink.opacity(0.12) : .clear)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .fill(isCover ? Brand.pink.opacity(0.12) : .clear)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(
                    isCover ? Brand.pink : .clear,
                    lineWidth: isCover ? 3 : 0
                )
        }
        .overlay(alignment: .bottomLeading) {
            if photo.location != nil {
                Image(systemName: "mappin.circle.fill")
                    .foregroundStyle(.white)
                    .padding(6)
            }
        }
        .overlay(alignment: .topTrailing) {
            Button {
                photos.removeAll { $0.id == photo.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.45))
                    .padding(5)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("a11y.kit.remove_photo")
        }
    }

    @ViewBuilder
    private func addTile(isCover: Bool) -> some View {
        ZStack {
            Rectangle().fill(isCover ? Brand.pink.opacity(0.16) : .gray.opacity(0.15))
            Image(systemName: "plus")
                .font(.title2)
                .foregroundStyle(isCover ? Brand.pink : .secondary)
        }
        .frame(height: 120)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(
                    isCover ? Brand.pink : .clear,
                    lineWidth: isCover ? 3 : 0
                )
        }
    }

    private var coverNotice: some View {
        Label("kit_editor.cover_notice", systemImage: "eye")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Brand.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("kit-editor-cover-notice")
    }

    private func importProgressTile(isCover: Bool) -> some View {
        ZStack(alignment: .topTrailing) {
            Rectangle().fill(isCover ? Brand.pink.opacity(0.16) : .gray.opacity(0.15))
            ProgressView().tint(Brand.pink)
            Button(action: cancelImport) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.45))
                    .padding(5)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("nav.cancel")
        }
        .frame(height: 120)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(
                    isCover ? Brand.pink : .clear,
                    lineWidth: isCover ? 3 : 0
                )
        }
    }

    @MainActor
    private func importPhotos(_ items: [PhotosPickerItem]) async {
        defer {
            isImporting = false
            importTask = nil
            batchPickerItems = []
        }
        let remainingCount = maxPhotos - photos.count
        guard remainingCount > 0 else { return }

        let selected = Array(items.prefix(remainingCount))
        var loadedData = Array<Data?>(repeating: nil, count: selected.count)
        await withTaskGroup(of: (Int, Data?).self) { group in
            for (index, item) in selected.enumerated() {
                group.addTask {
                    (index, try? await item.loadTransferable(type: Data.self))
                }
            }
            for await (index, data) in group {
                loadedData[index] = data
            }
        }
        guard !Task.isCancelled else { return }

        // ImageIO preparation is capped at two concurrent photos and returns
        // optional slots so one failed asset cannot reorder or discard others.
        let prepared = await PhotoImportPipeline.prepareCreatorKitBatch(loadedData)
        guard !Task.isCancelled,
              prepared.count == selected.count,
              prepared.allSatisfy({ $0 != nil }) else { return }
        guard let commitCount = CreatorKitImportPolicy.commitCount(
            selectedCount: selected.count,
            preparedCount: prepared.count,
            existingCount: photos.count,
            maximum: maxPhotos
        ) else { return }
        photos.append(contentsOf: prepared.compactMap { $0 }
            .prefix(commitCount)
            .map(KitPhotoEdit.init(asset:)))
        persistDraftIfNeeded()
    }

    private func cancelImport() {
        importTask?.cancel()
        importTask = nil
        isImporting = false
        batchPickerItems = []
    }

    private func publish() async {
        guard !isSubmitting else { return }
        if isImporting {
            cancelImport()
            return
        }
        let readiness = publishReadiness
        guard readiness.isReady else {
            let requiresConsent = readiness.requirements.contains {
                $0 == .rights || $0 == .moderationConsent
            }
            if requiresConsent {
                openRightsTerms()
            } else {
                publishAlert = .requirements(readiness.message)
            }
            return
        }
        // Freeze the validated draft before the first suspension. UI edits or
        // account-driven view updates must not change the in-flight submission.
        let edits = photos
        let submissionTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let submissionDescription = kitDescription.isEmpty ? nil : kitDescription
        let submissionPrice = price
        let submissionRights = hasAcceptedRights
        let submissionUserID = currentUserID
        isSubmitting = true
        defer { isSubmitting = false }
        var stage = "upload_ticket"
        do {
            let slots = try await social.creatorKitUploadSlots(count: 6)
            guard let uploadTicketID = slots.first?.ticketID else {
                throw URLError(.badServerResponse)
            }
            guard slots.count == 6 else {
                throw URLError(.badServerResponse)
            }
            var slotByPosition: [Int: KitUploadSlot] = [:]
            var slotIDs: Set<UUID> = []
            for slot in slots {
                guard (1...6).contains(slot.position),
                      slot.ticketID == uploadTicketID,
                      slotByPosition[slot.position] == nil,
                      slotIDs.insert(slot.slotID).inserted else {
                    throw URLError(.badServerResponse)
                }
                slotByPosition[slot.position] = slot
            }
            stage = "prepare_media"
            guard !Task.isCancelled, currentUserID == submissionUserID else { throw CancellationError() }
            let prepared: [(index: Int, media: CreatorKitPreparedMedia)] = try await withThrowingTaskGroup(
                of: (Int, CreatorKitPreparedMedia).self
            ) { group in
                for (index, edit) in edits.enumerated() {
                    group.addTask(priority: .userInitiated) {
                        try await Task.detached(priority: .userInitiated) {
                            guard let processedImage = KitImageEditing.processedSource(edit) else {
                                throw URLError(.cannotDecodeContentData)
                            }
                            return (
                                index,
                                try SocialMediaProcessor.creatorKitMedia(
                                    from: processedImage,
                                    isCover: index == 0
                                )
                            )
                        }.value
                    }
                }
                var result: [(index: Int, media: CreatorKitPreparedMedia)] = []
                for try await item in group {
                    result.append(item)
                }
                return result.sorted { $0.index < $1.index }
            }

            guard !Task.isCancelled, currentUserID == submissionUserID else { throw CancellationError() }
            stage = "upload_media"
            var inputs: [CreatorKitPhotoInput] = []
            for batchStart in stride(from: 0, to: prepared.count, by: 3) {
                let batch = prepared[batchStart ..< min(batchStart + 3, prepared.count)]
                let batchInputs = try await withThrowingTaskGroup(
                    of: CreatorKitPhotoInput.self
                ) { group in
                    for item in batch {
                        let edit = edits[item.index]
                        let position = item.index + 1
                        guard let slot = slotByPosition[position] else {
                            throw URLError(.badURL)
                        }
                        group.addTask {
                            async let fullUpload = social.uploadKitPhoto(
                                item.media.fullJPEG,
                                target: slot.full
                            )
                            async let thumbnailUpload = social.uploadKitPhoto(
                                item.media.thumbnailJPEG,
                                target: slot.thumbnail
                            )
                            async let previewUpload = social.uploadKitPhoto(
                                item.media.previewJPEG,
                                target: slot.preview
                            )
                            _ = try await (fullUpload, thumbnailUpload, previewUpload)
                            return CreatorKitPhotoInput(
                                position: position,
                                slotID: slot.slotID,
                                pixelWidth: item.media.pixelWidth,
                                pixelHeight: item.media.pixelHeight,
                                locationName: edit.location?.name,
                                locationLatitude: edit.location?.latitude,
                                locationLongitude: edit.location?.longitude,
                                locationKind: edit.location?.kind,
                                locationID: edit.location?.id,
                                mapKitIdentifier: edit.location?.mapKitIdentifier,
                                description: edit.description.isEmpty ? nil : edit.description,
                                aspectRatio: edit.aspect.rawValue
                            )
                        }
                    }
                    var result: [CreatorKitPhotoInput] = []
                    for try await input in group {
                        result.append(input)
                    }
                    return result.sorted { $0.position < $1.position }
                }
                guard !Task.isCancelled, currentUserID == submissionUserID else { throw CancellationError() }
                inputs.append(contentsOf: batchInputs)
            }
            let input = CreatorKitInput(
                kitID: nil,
                uploadTicketID: uploadTicketID,
                title: submissionTitle,
                description: submissionDescription,
                priceCoins: submissionPrice,
                photos: inputs,
                rightsAttestationAccepted: submissionRights,
                rightsAgreementVersion: CreatorKitRightsAgreement.version
            )
            stage = "save"
            let kitID = try await social.saveCreatorKit(input)
            guard !Task.isCancelled, currentUserID == submissionUserID else { throw CancellationError() }
            stage = "publish"
            try await social.publishCreatorKit(kitID: kitID)
            guard !Task.isCancelled, currentUserID == submissionUserID else { throw CancellationError() }
            if let userID = currentUserID, let draftID = currentDraftID {
                let remaining = draftStore.load(for: userID).filter { $0.id != draftID }
                draftStore.save(remaining, for: userID)
            }
            didFinishComposer = true
            dismiss()
        } catch {
#if DEBUG
            let diagnosticError = error as NSError
            print(
                "creator_kit_publish_failed stage=\(stage) " +
                "domain=\(diagnosticError.domain) code=\(diagnosticError.code)"
            )
#endif
            publishAlert = .failure(publishFailureMessage(error, stage: stage))
        }
    }

    private func publishFailureMessage(_ error: Error, stage: String) -> String {
        if let error = error as? CreatorKitPublishError {
            switch error {
            case .notApprovedCreator:
                return String(localized: "kit_editor.publish_not_approved")
            case .draftNotFound:
                return String(localized: "kit_editor.publish_draft_not_found")
            case .invalidDraft:
                return String(localized: "kit_editor.publish_invalid_draft")
            case .rightsAttestationRequired, .rightsAttestationStale:
                return String(localized: "kit_editor.publish_rights_required")
            case .requestFailed:
                return String(localized: "kit_editor.publish_failed")
            }
        }

        switch stage {
        case "upload_ticket", "upload_media":
            return String(localized: "kit_editor.publish_upload_failed")
        case "save":
            return String(localized: "kit_editor.publish_save_failed")
        default:
            return String(localized: "kit_editor.publish_failed")
        }
    }

    private func reloadDrafts() {
        guard let userID = currentUserID else {
            drafts = []
            return
        }
        Task {
            let loaded = await Task.detached(priority: .utility) {
                draftStore.load(for: userID)
            }.value
            guard social.session?.userID == userID else { return }
            drafts = loaded.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    private func openRightsTerms() {
        guard !isSubmitting, !isImporting else { return }
        if case .loaded = social.complianceState {
            showingRightsTerms = true
            return
        }
        Task {
            await social.refreshCompliancePreferences()
            if case .loaded = social.complianceState {
                showingRightsTerms = true
            } else {
                publishAlert = .failure(
                    String(localized: "kit_editor.publish_compliance_unavailable")
                )
            }
        }
    }

    private func persistDraftIfNeeded() {
        guard !didFinishComposer,
              canSaveDraft,
              let userID = currentUserID else { return }
        let draftPhotos = photos.prefix(maxPhotos).compactMap { KitDraftPhoto(edit: $0) }
        let id = currentDraftID ?? UUID()
        let draft = KitDraft(
            id: id,
            title: title,
            description: kitDescription,
            price: price,
            photos: draftPhotos,
            updatedAt: Date()
        )
        var updated = drafts.filter { $0.id != id }
        updated.insert(draft, at: 0)
        let revision = Date().timeIntervalSince1970
        Task {
            await Self.draftSaveQueue.save(
                updated,
                for: userID,
                revision: revision,
                store: draftStore
            )
        }
        currentDraftID = id
        drafts = updated
    }

    private func saveDraftAndDismiss() {
        cancelImport()
        persistDraftIfNeeded()
        didFinishComposer = true
        dismiss()
    }

    private func reloadRightsAcceptance() {
        guard let userID = currentUserID else {
            hasAcceptedRights = false
            return
        }
        hasAcceptedRights = rightsAcceptanceStore.hasAccepted(
            agreementVersion: CreatorKitRightsAgreement.version,
            for: userID
        )
        showingRightsTerms =
            (social.compliancePreferences != nil && !hasAcceptedRights)
            || social.needsComplianceConsent
    }

    private func acceptCreatorKitRights() {
        guard social.isModerationEligible,
              let userID = currentUserID else { return }
        rightsAcceptanceStore.accept(
            agreementVersion: CreatorKitRightsAgreement.version,
            for: userID
        )
        hasAcceptedRights = true
        showingRightsTerms = false
    }

    private func loadDraft(_ draft: KitDraft) {
        title = draft.title
        kitDescription = draft.description
        price = priceTiers.contains(draft.price) ? draft.price : priceTiers[0]
        photos = draft.photos.prefix(maxPhotos).compactMap { $0.toEdit() }
        currentDraftID = draft.id
    }

    private func deleteDraft(_ draft: KitDraft) {
        guard let userID = currentUserID else { return }
        let updated = drafts.filter { $0.id != draft.id }
        let revision = Date().timeIntervalSince1970
        Task {
            await Self.draftSaveQueue.save(
                updated,
                for: userID,
                revision: revision,
                store: draftStore
            )
        }
        drafts = updated
        if currentDraftID == draft.id { currentDraftID = nil }
    }

    private func processed(_ edit: KitPhotoEdit) -> UIImage? {
        KitImageEditing.processedPreview(edit)
    }
}

private struct EditIndex: Identifiable {
    let id: UUID
}

private struct KitPhotoDropDelegate: DropDelegate {
    let item: KitPhotoEdit
    @Binding var photos: [KitPhotoEdit]
    @Binding var dragging: KitPhotoEdit.ID?

    func dropEntered(info: DropInfo) {
        guard let dragging,
              dragging != item.id,
              let from = photos.firstIndex(where: { $0.id == dragging }),
              let to = photos.firstIndex(where: { $0.id == item.id })
        else { return }
        withAnimation {
            photos.move(
                fromOffsets: IndexSet(integer: from),
                toOffset: to > from ? to + 1 : to
            )
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}

private struct KitCropRepresentable: UIViewControllerRepresentable {
    let image: UIImage
    let aspectRatio: CGFloat
    let initialCrop: CGRect
    let onCommit: (CGRect) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> ReferenceCropViewController {
        let controller = ReferenceCropViewController(
            image: image,
            outputAspectRatio: aspectRatio,
            initialCropRect: initialCrop
        )
        controller.onCommit = onCommit
        controller.onCancel = onCancel
        return controller
    }

    func updateUIViewController(_ uiViewController: ReferenceCropViewController, context: Context) {}
}

private struct KitPhotoEditorView: View {
    @Binding var photo: KitPhotoEdit
    let position: Int
    @Environment(\.dismiss) private var dismiss
    @StateObject private var search = LocationSearchModel()
    @State private var pickerItem: PhotosPickerItem?
    @State private var isLocationExpanded = false
    @State private var hasPreparedMap = false
    @State private var showCrop = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case description
        case locationSearch
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        ZStack {
                            if let preview = KitImageEditing.processedPreview(photo) {
                                Image(uiImage: preview)
                                    .resizable()
                                    .scaledToFit()
                            } else {
                                Rectangle().fill(.gray.opacity(0.15))
                                    .frame(height: 240)
                                Label("kit_editor.choose_photo", systemImage: "photo")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }
                    .onChange(of: pickerItem) { _, item in
                        Task {
                            guard let data = try? await item?.loadTransferable(type: Data.self),
                                  let asset = try? await PhotoImportPipeline.prepareCreatorKit(data) else {
                                return
                            }
                            photo.image = asset.sourceImage
                            photo.previewImage = asset.previewImage
                            photo.imageJPEG = asset.sourceJPEG
                            photo.previewJPEG = asset.previewJPEG
                            photo.quarterTurns = 0
                            photo.cropRect = nil
                            showCrop = true
                        }
                    }

                    if photo.image != nil {
                        Picker("kit_editor.aspect", selection: $photo.aspect) {
                            ForEach(PhotoAspectOption.allCases, id: \.self) { option in
                                Text(option.title).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: photo.aspect) { _, _ in
                            photo.cropRect = nil
                        }

                        HStack {
                            Button {
                                photo.quarterTurns = (photo.quarterTurns + 1) % 4
                                photo.cropRect = nil
                            } label: {
                                Label("kit_editor.rotate", systemImage: "rotate.right")
                            }
                            .buttonStyle(.bordered)

                            Button {
                                showCrop = true
                            } label: {
                                Label("kit_editor.crop", systemImage: "crop")
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    locationSection

                    TextField("kit_editor.description", text: $photo.description, axis: .vertical)
                        .lineLimit(2...4)
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedField, equals: .description)
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(
                String.localizedStringWithFormat(
                    String(localized: "kit_editor.photo_number"),
                    Int64(position)
                )
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismissKeyboard()
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("nav.done") {
                        dismissKeyboard()
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button {
                        dismissKeyboard()
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                    }
                }
            }
            .fullScreenCover(isPresented: $showCrop) {
                if let base = KitImageEditing.rotatedBase(photo) {
                    let aspect = photo.aspect.resolvedAspectRatio()
                    KitCropRepresentable(
                        image: base,
                        aspectRatio: aspect,
                        initialCrop: photo.cropRect ?? PhotoFramingGeometry.centeredCropRect(
                            imageSize: base.size,
                            outputAspectRatio: aspect
                        ),
                        onCommit: { rect in
                            photo.cropRect = rect
                            showCrop = false
                        },
                        onCancel: { showCrop = false }
                    )
                    .ignoresSafeArea()
                }
            }
        }
    }

    private func dismissKeyboard() {
        focusedField = nil
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    @ViewBuilder
    private var locationSection: some View {
        HStack(spacing: 0) {
            Button {
                let willExpand = !isLocationExpanded
                isLocationExpanded = willExpand
                if willExpand {
                    DispatchQueue.main.async {
                        focusedField = .locationSearch
                    }
                    if !hasPreparedMap {
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 50_000_000)
                            guard isLocationExpanded else { return }
                            hasPreparedMap = true
                        }
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: photo.location == nil ? "mappin" : "mappin.circle.fill")
                    Text(
                        photo.location?.name
                            ?? String(localized: "kit_editor.add_location")
                    )
                    .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 48)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            if photo.location != nil {
                Button {
                    photo.location = nil
                    isLocationExpanded = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("a11y.kit.remove_photo")
            }
        }
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))

        if hasPreparedMap {
            ZStack {
                Map(position: $search.position)
                    .onMapCameraChange(frequency: .onEnd) { search.center = $0.region.center }
                Image(systemName: "mappin").font(.title).foregroundStyle(Brand.pink).allowsHitTesting(false)
            }
            .frame(height: isLocationExpanded ? 200 : 0)
            .opacity(isLocationExpanded ? 1 : 0)
            .allowsHitTesting(isLocationExpanded)
            .clipShape(RoundedRectangle(cornerRadius: 16))
        } else if isLocationExpanded {
            RoundedRectangle(cornerRadius: 16)
                .fill(.thinMaterial)
                .frame(height: 200)
                .overlay { ProgressView() }
        }

        if isLocationExpanded {
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("kit_editor.search_location", text: $search.query)
                    .textInputAutocapitalization(.words)
                    .focused($focusedField, equals: .locationSearch)
                Button {
                    Task {
                        photo.location = await search.locationAtCenter()
                        isLocationExpanded = false
                    }
                } label: {
                    Image(systemName: "mappin.circle").font(.title2)
                }
                .accessibilityLabel("a11y.kit.use_map_center")
            }
            .padding(10)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(search.results, id: \.self) { completion in
                        Button(completion.title) {
                            Task {
                                guard let location = await search.select(completion) else { return }
                                photo.location = location
                                isLocationExpanded = false
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }
}

enum KitImageEditing {
    static func normalizedUp(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }

    static func rotated(_ image: UIImage, quarterTurns: Int) -> UIImage {
        let turns = ((quarterTurns % 4) + 4) % 4
        guard turns != 0, let cg = image.cgImage else { return image }
        let orientation: UIImage.Orientation
        switch turns {
        case 1: orientation = .right
        case 2: orientation = .down
        default: orientation = .left
        }
        let rotatedImage = UIImage(cgImage: cg, scale: image.scale, orientation: orientation)
        return normalizedUp(rotatedImage)
    }

    static func cropped(_ image: UIImage, to option: PhotoAspectOption) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let pixelSize = CGSize(width: cg.width, height: cg.height)
        let normalized = PhotoFramingGeometry.centeredCropRect(
            imageSize: pixelSize,
            outputAspectRatio: option.resolvedAspectRatio()
        )
        let cropRect = CGRect(
            x: normalized.minX * pixelSize.width,
            y: normalized.minY * pixelSize.height,
            width: normalized.width * pixelSize.width,
            height: normalized.height * pixelSize.height
        ).integral
        guard let cropped = cg.cropping(to: cropRect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: .up)
    }

    static func rotatedBase(_ edit: KitPhotoEdit) -> UIImage? {
        guard let image = edit.image else { return nil }
        return rotated(normalizedUp(image), quarterTurns: edit.quarterTurns)
    }

    static func processedSource(_ edit: KitPhotoEdit) -> UIImage? {
        guard let base = rotatedBase(edit) else { return nil }
        if let cropRect = edit.cropRect {
            return ReferenceImageCropper.crop(base, normalizedRect: cropRect)
                ?? cropped(base, to: edit.aspect)
        }
        return cropped(base, to: edit.aspect)
    }

    static func processedPreview(_ edit: KitPhotoEdit) -> UIImage? {
        guard let image = edit.previewImage ?? edit.image else { return nil }
        let base = rotated(normalizedUp(image), quarterTurns: edit.quarterTurns)
        if let cropRect = edit.cropRect {
            return ReferenceImageCropper.crop(base, normalizedRect: cropRect)
                ?? cropped(base, to: edit.aspect)
        }
        return cropped(base, to: edit.aspect)
    }
}

struct KitDraftPhoto: Codable, Sendable {
    var imageJPEG: Data
    var previewJPEG: Data?
    var location: LocationSummary?
    var description: String
    var aspect: PhotoAspectOption
    var quarterTurns: Int
    var cropRect: CGRect?

    init?(edit: KitPhotoEdit) {
        guard let data = edit.imageJPEG else { return nil }
        imageJPEG = data
        previewJPEG = edit.previewJPEG
        location = edit.location
        description = edit.description
        aspect = edit.aspect
        quarterTurns = edit.quarterTurns
        cropRect = edit.cropRect
    }

    func toEdit() -> KitPhotoEdit? {
        guard let image = UIImage(data: imageJPEG) else { return nil }
        var edit = KitPhotoEdit()
        edit.image = image
        edit.imageJPEG = imageJPEG
        edit.previewJPEG = previewJPEG
        edit.previewImage = previewJPEG.flatMap(UIImage.init(data:))
        edit.location = location
        edit.description = description
        edit.aspect = aspect
        edit.quarterTurns = quarterTurns
        edit.cropRect = cropRect
        return edit
    }
}

struct KitDraft: Identifiable, Codable, Sendable {
    let id: UUID
    var title: String
    var description: String
    var price: Int
    var photos: [KitDraftPhoto]
    var updatedAt: Date
}

struct KitDraftDiskStore: Sendable {
    private let applicationSupportDirectory: URL?

    init(baseDirectoryURL: URL? = nil) {
        applicationSupportDirectory = baseDirectoryURL ?? (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ))
    }

    func load(for userID: UUID) -> [KitDraft] {
        guard let fileURL = fileURL(for: userID),
              let data = try? Data(contentsOf: fileURL),
              let drafts = try? JSONDecoder().decode([KitDraft].self, from: data)
        else {
            return []
        }
        return drafts
    }

    func save(_ drafts: [KitDraft], for userID: UUID) {
        guard let directoryURL = directoryURL(for: userID),
              let fileURL = fileURL(for: userID) else { return }
        if drafts.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(drafts) else { return }
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete]
            )
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            var protectedDirectoryURL = directoryURL
            try protectedDirectoryURL.setResourceValues(resourceValues)
            try data.write(
                to: fileURL,
                options: [.atomic, .completeFileProtection]
            )
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: fileURL.path
            )
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func delete(for userID: UUID) {
        guard let directoryURL = directoryURL(for: userID) else { return }
        try? FileManager.default.removeItem(at: directoryURL)
    }

    func fileURL(for userID: UUID) -> URL? {
        directoryURL(for: userID)?.appendingPathComponent("drafts.json")
    }

    private func directoryURL(for userID: UUID) -> URL? {
        applicationSupportDirectory?
            .appendingPathComponent("firstgram-kit-drafts", isDirectory: true)
            .appendingPathComponent(userID.uuidString.lowercased(), isDirectory: true)
    }
}

struct CreatorKitRightsAcceptanceStore {
    private static let keyPrefix = "app.firstgram.creator-kit-rights-acceptance"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func hasAccepted(agreementVersion: String, for userID: UUID) -> Bool {
        defaults.string(forKey: key(for: userID)) == agreementVersion
    }

    func accept(agreementVersion: String, for userID: UUID) {
        defaults.set(agreementVersion, forKey: key(for: userID))
    }

    private func key(for userID: UUID) -> String {
        "\(Self.keyPrefix).\(userID.uuidString.lowercased())"
    }
}
