import AuthenticationServices
import CryptoKit
import CoreLocation
import MapKit
import Photos
import PhotosUI
import SwiftUI
import UIKit

struct PostPublishProgressView: View {
    @ObservedObject var store: SocialStore

    var body: some View {
        VStack(spacing: 8) {
            ForEach(store.pendingDrafts.filter { store.publishProgress[$0.id] != nil }) { draft in
                PostPublishProgressRow(
                    draft: draft,
                    progress: store.publishProgress[draft.id, default: 0]
                )
            }
        }
        .frame(width: 240)
        .allowsHitTesting(false)
    }
}

private struct PostPublishProgressRow: View {
    let draft: PostDraft
    let progress: Double
    @State private var thumbnail: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9).fill(.white.opacity(0.08))
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .accessibilityHidden(true)

            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .tint(Brand.pink)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .task(id: draft.id) {
            thumbnail = UIImage(data: draft.thumbnailJPEG)
        }
    }
}

struct SocialFeedSection: View {
    @ObservedObject var store: SocialStore
    let isActive: Bool
    let showsCommerceDeletionWarning: Bool
    let requestSignIn: () -> Void
    let shoot: (SocialPost) -> Void
    @State private var selected: SocialPost?
    @State private var selectedProfile: ProfileDestination?
    @State private var profileAfterPostDismissal: ProfileDestination?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let columns = SocialFeedLayout.columns(for: store.feedPosts)

        HStack(alignment: .top, spacing: SocialFeedLayout.columnSpacing) {
            ForEach(Array(columns.enumerated()), id: \.offset) { _, posts in
                LazyVStack(spacing: SocialFeedLayout.columnSpacing) {
                    ForEach(posts) { post in
                        SocialFeedPostCard(post: post, store: store) {
                            if store.session == nil { requestSignIn() }
                            else if store.canUseSocialFeatures {
                                LoadingFeedback.started()
                                selected = post
                            }
                        }
                        .task(id: store.feedPaginationRevision) {
                            if store.shouldPrefetchExplore(after: post.id) {
                                await store.loadExplore()
                            }
                        }
                        .background {
                            GeometryReader { proxy in
                                FeedExposureObserver(
                                    store: store, postID: post.id,
                                    frame: proxy.frame(in: .global),
                                    enabled: isActive && scenePhase == .active && !store.isLoading
                                        && selected == nil && selectedProfile == nil
                                )
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .overlay {
            if store.isLoading && store.feedPosts.isEmpty {
                ProgressView().tint(Brand.pink).padding(32)
            }
        }
        .frame(minHeight: store.feedPosts.isEmpty ? 120 : 0)
        .task {
            guard isActive, store.isConfigured,
                  store.session == nil || store.canUseSocialFeatures,
                  store.explorePosts.isEmpty else { return }
            await store.loadExplore(reset: true)
            guard !Task.isCancelled, let first = store.feedPosts.first else { return }
            _ = await store.postImage(for: first, thumbnail: true)
        }
        .fullScreenCover(item: $selected, onDismiss: {
            if let profileAfterPostDismissal {
                selectedProfile = profileAfterPostDismissal
                self.profileAfterPostDismissal = nil
            }
        }) { post in
            SocialPostPreview(
                post: post,
                store: store,
                close: { selected = nil },
                openProfile: {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    profileAfterPostDismissal = .init(userID: post.authorID)
                    selected = nil
                },
                shoot: { BehaviorAnalytics.shared.prepare(entry: "feed"); shoot(post); selected = nil }
            )
        }
        .sheet(item: $selectedProfile) { destination in
            SocialProfileView(
                store: store,
                showsCommerceDeletionWarning: showsCommerceDeletionWarning,
                userID: destination.userID,
                shoot: shoot
            )
        }
    }

}

private struct FeedExposureObserver: View {
    @ObservedObject var store: SocialStore
    let postID: UUID
    let frame: CGRect
    let enabled: Bool

    private struct ExposureKey: Equatable {
        let visible: Bool
        let generation: Int
    }

    var body: some View {
        let key = ExposureKey(
            visible: enabled && FeedExposurePolicy.isVisible(frame: frame, viewport: UIScreen.main.bounds),
            generation: store.feedGeneration
        )
        Color.clear.task(id: key) {
            guard key.visible else { return }
            // Changing tabs, covering the feed, scrolling out, refreshing or
            // backgrounding cancels this continuous visibility interval.
            do { try await Task.sleep(for: FeedExposurePolicy.dwellTime) }
            catch { return }
            guard !Task.isCancelled else { return }
            store.recordFeedSeen(postID: postID, generation: key.generation)
        }
    }
}

struct FlowerActivityView: View {
    @ObservedObject var store: SocialStore
    let showsCommerceDeletionWarning: Bool
    let shoot: (SocialPost) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var scope: ActivityScope = .all
    @State private var selectedPost: SocialPost?
    @State private var selectedProfile: ProfileDestination?
    @State private var profileAfterPostDismissal: ProfileDestination?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var state: ActivityFeedState {
        store.activityState(for: scope)
    }

    var body: some View {
        ZStack {
            RadialGradient(
                colors: [Brand.pink.opacity(0.09), Brand.ink],
                center: .top,
                startRadius: 0,
                endRadius: 430
            )
            .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 14) {
                Text("Flower")
                    .font(.system(size: 34, weight: .black))
                    .foregroundStyle(Brand.pink)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                Picker("Flower", selection: $scope) {
                    Text("All").tag(ActivityScope.all)
                    Text("Following").tag(ActivityScope.following)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)

                ScrollView(showsIndicators: false) {
                    activityContent
                        .padding(.horizontal, 16)
                        .padding(.bottom, 20)
                }
                .refreshable {
                    LoadingFeedback.refreshStarted()
                    await store.loadActivity(scope: scope, reset: true)
                }
            }
        }
        .task(id: "\(scope)-\(scenePhase)-\(store.session?.userID.uuidString ?? "signed-out")-\(selectedPost?.id.uuidString ?? "none")-\(selectedProfile?.userID.uuidString ?? "none")") {
            guard scenePhase == .active, store.session != nil,
                  selectedPost == nil, selectedProfile == nil else { return }
            await store.loadActivity(scope: scope, reset: true)
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 5_000_000_000) }
                catch { return }
                guard !Task.isCancelled else { return }
                await store.loadActivity(scope: scope, reset: true)
            }
        }
        .fullScreenCover(item: $selectedPost, onDismiss: {
            if let profileAfterPostDismissal {
                selectedProfile = profileAfterPostDismissal
                self.profileAfterPostDismissal = nil
            }
        }) { post in
            SocialPostPreview(
                post: post,
                store: store,
                close: { selectedPost = nil },
                openProfile: {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    profileAfterPostDismissal = .init(userID: post.authorID)
                    selectedPost = nil
                },
                shoot: {
                    BehaviorAnalytics.shared.prepare(entry: "feed"); shoot(post)
                    selectedPost = nil
                }
            )
        }
        .sheet(item: $selectedProfile) { destination in
            SocialProfileView(
                store: store,
                showsCommerceDeletionWarning: showsCommerceDeletionWarning,
                userID: destination.userID,
                shoot: shoot
            )
        }
    }

    @ViewBuilder
    private var activityContent: some View {
        if state.events.isEmpty, state.isLoading {
            LazyVStack(spacing: 10) {
                ForEach(0..<4, id: \.self) { _ in
                    ActivityPlaceholderRow()
                }
            }
        } else if state.events.isEmpty, state.failed {
            ContentUnavailableView {
                Label("Couldn't load activity", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
            } actions: {
                Button("Try Again") {
                    Task { await store.loadActivity(scope: scope, reset: true) }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 80)
        } else if state.events.isEmpty {
            ContentUnavailableView("No activity yet", systemImage: "camera.macro")
                .frame(maxWidth: .infinity)
                .padding(.top, 80)
        } else if #available(iOS 26.0, *), !reduceTransparency {
            GlassEffectContainer(spacing: 4) {
                activityRows
            }
        } else {
            activityRows
        }
    }

    private var activityRows: some View {
        LazyVStack(spacing: 10) {
            ForEach(state.events) { event in
                ActivityRowContent(
                    event: event,
                    openActor: {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        selectedProfile = .init(userID: event.actor.id)
                    },
                    openPost: {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        selectedPost = event.post
                    }
                ) {
                    AsyncImage(url: event.actor.avatarPath.flatMap(store.avatarURL(path:))) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Image(systemName: "person.crop.circle.fill")
                            .resizable()
                            .foregroundStyle(Brand.muted.opacity(0.72))
                    }
                } thumbnail: {
                    AuthorizedPostImage(
                        post: event.post,
                        store: store,
                        thumbnail: true
                    )
                }
                .modifier(ActivityGlassSurface())
                .task {
                    if event.id == state.events.last?.id {
                        await store.loadActivity(scope: scope)
                    }
                }
            }
        }
    }

}

enum ActivityCopy {
    // The activity sentences are approved in English only, so the timestamp is
    // formatted in English too; the device region (e.g. zh_TW afternoon marker) must not
    // leak into an English sentence.
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM.dd.yyyy h:mm a"
        return formatter
    }()

    static func timestamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        timestampFormatter.timeZone = timeZone
        return timestampFormatter.string(from: date)
    }

    static func action(for event: ActivityEvent) -> String {
        let time = timestamp(event.occurredAt)
        switch event.kind {
        case .postPublished:
            return String.localizedStringWithFormat(
                NSLocalizedString("Posted at %@", comment: "Flower activity post time"),
                time
            )
        case .flowerSent:
            return String.localizedStringWithFormat(
                NSLocalizedString(
                    "Sent a flower to %@ at %@",
                    comment: "Flower activity recipient and time"
                ),
                event.recipientName ?? "@\(event.post.handle)",
                time
            )
        }
    }
}

private struct ActivityRowContent<Avatar: View, Thumbnail: View>: View {
    let event: ActivityEvent
    let openActor: () -> Void
    let openPost: () -> Void
    @ViewBuilder let avatar: Avatar
    @ViewBuilder let thumbnail: Thumbnail

    init(
        event: ActivityEvent,
        openActor: @escaping () -> Void,
        openPost: @escaping () -> Void,
        @ViewBuilder avatar: () -> Avatar,
        @ViewBuilder thumbnail: () -> Thumbnail
    ) {
        self.event = event
        self.openActor = openActor
        self.openPost = openPost
        self.avatar = avatar()
        self.thumbnail = thumbnail()
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: openActor) {
                avatar
                    .frame(width: 44, height: 44)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(event.actorName)

            Button(action: openPost) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(event.actorName)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Text(ActivityCopy.action(for: event))
                            .font(.subheadline)
                            .foregroundStyle(Brand.muted)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    thumbnail
                        .frame(width: 64, height: 80)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(.white.opacity(0.12), lineWidth: 0.75)
                        }
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(event.actorName), \(ActivityCopy.action(for: event))")
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .frame(minHeight: 100)
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

private struct ActivityGlassSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var reduceTransparencyOverride: Bool?

    init(reduceTransparencyOverride: Bool? = nil) {
        self.reduceTransparencyOverride = reduceTransparencyOverride
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        if reduceTransparencyOverride ?? reduceTransparency {
            content
                .background(Color(red: 0.09, green: 0.08, blue: 0.09), in: shape)
                .overlay { shape.stroke(.white.opacity(0.12), lineWidth: 0.75) }
        } else if #available(iOS 26.0, *) {
            content
                .overlay { shape.stroke(.white.opacity(0.13), lineWidth: 0.75) }
                .glassEffect(
                    .regular.tint(Brand.pink.opacity(0.035)).interactive(),
                    in: .rect(cornerRadius: 22)
                )
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay { shape.stroke(.white.opacity(0.13), lineWidth: 0.75) }
                .shadow(color: .black.opacity(0.25), radius: 14, y: 7)
        }
    }
}

private struct ActivityPlaceholderRow: View {
    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(.white.opacity(0.10)).frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 8) {
                Capsule().fill(.white.opacity(0.12)).frame(width: 118, height: 14)
                Capsule().fill(.white.opacity(0.08)).frame(maxWidth: .infinity).frame(height: 12)
            }
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.white.opacity(0.08))
                .frame(width: 64, height: 80)
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .frame(minHeight: 100)
        .modifier(ActivityGlassSurface())
        .redacted(reason: .placeholder)
        .accessibilityHidden(true)
    }
}

#if DEBUG
private enum ActivityPreviewFixtures {
    static let post = SocialPost(
        id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
        authorID: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
        handle: "flower.receiver",
        displayName: "Flower Receiver",
        avatarPath: nil,
        locationID: nil,
        locationName: nil,
        latitude: nil,
        longitude: nil,
        caption: nil,
        fullPath: "preview/full.jpg",
        thumbnailPath: "preview/thumbnail.jpg",
        pixelWidth: 800,
        pixelHeight: 1200,
        flowerCount: 7,
        publishedAt: Date(timeIntervalSince1970: 1_777_777_777),
        score: 0.5,
        viewerFlowered: false,
        viewerBookmarked: false,
        isPublic: true,
        templateRevision: 1,
        templateRevokedAt: nil
    )

    static let events = [
        event(
            id: "post:one",
            kind: .postPublished,
            handle: "alice",
            displayName: "Alice"
        ),
        event(
            id: "flower:two",
            kind: .flowerSent,
            handle: "bob",
            displayName: nil
        ),
        event(
            id: "flower:three",
            kind: .flowerSent,
            handle: "long.name",
            displayName: "A Very Long Display Name That Must Truncate Gracefully"
        ),
    ]

    private static func event(
        id: String,
        kind: ActivityKind,
        handle: String,
        displayName: String?
    ) -> ActivityEvent {
        ActivityEvent(
            id: id,
            kind: kind,
            occurredAt: Date(timeIntervalSince1970: 1_777_777_777),
            actor: .init(
                id: UUID(),
                handle: handle,
                displayName: displayName,
                bio: nil,
                avatarPath: nil
            ),
            recipientID: kind == .flowerSent ? post.authorID : nil,
            recipientHandle: kind == .flowerSent ? post.handle : nil,
            recipientDisplayName: kind == .flowerSent ? post.displayName : nil,
            post: post
        )
    }
}

private struct ActivityRowsPreview: View {
    let reduceTransparency: Bool

    var body: some View {
        ZStack {
            Brand.ink.ignoresSafeArea()
            VStack(spacing: 10) {
                ForEach(Array(ActivityPreviewFixtures.events.enumerated()), id: \.element.id) { index, event in
                    ActivityRowContent(event: event, openActor: {}, openPost: {}) {
                        Image(systemName: index == 1 ? "person.crop.circle.fill" : "person.crop.circle")
                            .resizable()
                            .foregroundStyle(Brand.pink.opacity(0.8))
                    } thumbnail: {
                        LinearGradient(
                            colors: [Brand.pink.opacity(0.9), .purple.opacity(0.5)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                    .modifier(
                        ActivityGlassSurface(
                            reduceTransparencyOverride: reduceTransparency
                        )
                    )
                }
            }
            .padding(16)
        }
    }
}

#Preview("Flower rows") {
    ActivityRowsPreview(reduceTransparency: false)
}

#Preview("Flower rows · Dynamic Type") {
    ActivityRowsPreview(reduceTransparency: false)
        .environment(\.dynamicTypeSize, .accessibility3)
}

#Preview("Flower rows · Reduced Transparency") {
    ActivityRowsPreview(reduceTransparency: true)
}

#Preview("Flower loading, empty, and error") {
    ZStack {
        Brand.ink.ignoresSafeArea()
        ScrollView {
            VStack(spacing: 20) {
                ForEach(0..<4, id: \.self) { _ in ActivityPlaceholderRow() }
                ContentUnavailableView("No activity yet", systemImage: "camera.macro")
                ContentUnavailableView {
                    Label("Couldn't load activity", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                } actions: {
                    Button("Try Again") {}
                }
            }
            .padding(16)
        }
    }
}
#endif

enum SocialFeedLayout {
    static let columnSpacing: CGFloat = 10
    static let maximumHeightToWidthRatio: CGFloat = 16 / 9

    static func displayAspectRatio(pixelWidth: Int, pixelHeight: Int) -> CGFloat {
        guard pixelWidth > 0, pixelHeight > 0 else { return 1 }

        let sourceAspectRatio = CGFloat(pixelWidth) / CGFloat(pixelHeight)
        let minimumWidthToHeightRatio = 1 / maximumHeightToWidthRatio
        return max(sourceAspectRatio, minimumWidthToHeightRatio)
    }

    static func columns(for posts: [SocialPost]) -> [[SocialPost]] {
        var columns = [[SocialPost](), [SocialPost]()]
        var normalizedHeights = [CGFloat.zero, .zero]

        for post in posts {
            let aspectRatio = displayAspectRatio(
                pixelWidth: post.pixelWidth,
                pixelHeight: post.pixelHeight
            )
            let normalizedHeight = 1 / aspectRatio
            let column = normalizedHeights[0] <= normalizedHeights[1] ? 0 : 1
            columns[column].append(post)
            normalizedHeights[column] += normalizedHeight
        }

        return columns
    }
}

enum SocialMediaGridLayout {
    static let tileAspectRatio: CGFloat = 4 / 5
}

private struct SocialFeedPostCard: View {
    let post: SocialPost
    @ObservedObject var store: SocialStore
    let open: () -> Void

    var body: some View {
        let current = store.currentPost(post)
        Button(action: open) {
            Color.clear
                .aspectRatio(
                    SocialFeedLayout.displayAspectRatio(pixelWidth: post.pixelWidth, pixelHeight: post.pixelHeight),
                    contentMode: .fit
                )
                .overlay {
                    AuthorizedPostImage(post: post, store: store, thumbnail: true, contentMode: .fill)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(alignment: .bottom) {
                    SocialPostMetadataOverlay(post: current, compact: false)
                }
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottomTrailing) {
            if store.session?.userID != current.authorID && current.localImageData == nil {
                Button {
                    Task { await store.toggleFlower(current) }
                } label: {
                    Image(systemName: current.viewerFlowered ? "camera.macro.circle.fill" : "camera.macro.circle")
                        .foregroundStyle(Brand.pink)
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.48), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(current.viewerFlowered ? "a11y.post.remove_flower" : "a11y.post.flower")
                .padding(9)
            }
        }
    }
}

private struct ProfileDestination: Identifiable {
    let userID: UUID
    var id: UUID { userID }
}

private struct SocialPostPreview: View {
    let post: SocialPost
    @ObservedObject var store: SocialStore
    let close: () -> Void
    let openProfile: () -> Void
    let shoot: () -> Void
    var treatsAsOwnPost = false
    @State private var confirmingPhotoDeletion = false
    @State private var confirmingBlock = false
    @State private var choosingReportReason = false
    @State private var reportSubmitted = false
    @State private var reportFailed = false
    @State private var templateAvailable = false
    @State private var showingSharingPermissions = false
    @State private var scale: CGFloat = 1
    @State private var dragOffset: CGSize = .zero
    @State private var isMagnifying = false
    @State private var isDeletingPhoto = false
    @State private var isBlocking = false
    @State private var blockFailed = false

    var current: SocialPost {
        store.currentPost(post)
    }

    private var isOwnPost: Bool {
        treatsAsOwnPost || store.session?.userID == current.authorID
    }

    private var isPendingLocalPost: Bool {
        current.localImageData != nil
    }

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()
                .onTapGesture {
                    guard !isDeletingPhoto, !isBlocking else { return }
                    close()
                }

            ProgressiveAuthorizedPostImage(post: post, store: store)
                .scaleEffect(scale)
                .offset(dragOffset)
                .contentShape(Rectangle())
                .onTapGesture { }
                .gesture(magnificationGesture)
                .simultaneousGesture(dismissGesture)

            VStack {
                HStack {
                    Button {
                        guard !isDeletingPhoto, !isBlocking else { return }
                        close()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.headline.bold())
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isDeletingPhoto)
                    .accessibilityLabel("a11y.post.close")
                    VStack(alignment: .leading, spacing: 5) {
                        Button(action: openProfile) {
                            Text("@\(current.handle)")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .frame(height: 44)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .disabled(isDeletingPhoto)

                        if let locationName = current.locationName,
                           !locationName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Label(locationName, systemImage: "mappin.and.ellipse")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                                .accessibilityLabel("Location: \(locationName)")
                        }
                    }
                    Spacer()
                    if isDeletingPhoto {
                        ProgressView()
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                            .accessibilityLabel("post.delete")
                    } else {
                        Menu {
                            if isOwnPost {
                                Button { showingSharingPermissions = true } label: {
                                    Image(systemName: "person.2.badge.gearshape")
                                }
                                .accessibilityLabel("a11y.post.manage_template")
                                Button(role: .destructive) { confirmingPhotoDeletion = true } label: {
                                    Image(systemName: "trash")
                                }
                            } else {
                                Button(role: .destructive) { choosingReportReason = true } label: {
                                    Label("post.report", systemImage: "exclamationmark.bubble")
                                }
                                Button(role: .destructive) { confirmingBlock = true } label: {
                                    Image(systemName: "person.crop.circle.badge.xmark")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis").frame(width: 44, height: 44).background(.ultraThinMaterial, in: Circle())
                        }
                    }
                }
                Spacer()
                VStack(spacing: 14) {
                    HStack(spacing: 20) {
                        if !isPendingLocalPost {
                            previewButton(
                                systemName: current.viewerBookmarked ? "bookmark.fill" : "bookmark",
                                accessibilityKey: current.viewerBookmarked
                                    ? "a11y.post.remove_bookmark"
                                    : "a11y.post.bookmark"
                            ) { Task { await store.toggleBookmark(current) } }
                        }
                        if !isOwnPost && !isPendingLocalPost {
                            previewButton(
                                systemName: current.viewerFlowered ? "camera.macro.circle.fill" : "camera.macro.circle",
                                accessibilityKey: current.viewerFlowered
                                    ? "a11y.post.remove_flower"
                                    : "a11y.post.flower"
                            ) {
                                Task { await store.toggleFlower(current) }
                            }
                            .foregroundStyle(Brand.pink)
                        }
                        if templateAvailable && !isPendingLocalPost {
                            previewButton(
                                systemName: "camera.fill",
                                accessibilityKey: "a11y.post.shoot",
                                action: shoot
                            )
                        }
                    }

                    if let caption = current.caption,
                       !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(caption)
                            .font(.body)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(
                                .ultraThinMaterial,
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                            )
                    }
                }
                .padding(.bottom, 24)
                .disabled(isDeletingPhoto)
            }
            .padding()
        }
        .confirmationDialog(
            "post.delete.title",
            isPresented: $confirmingPhotoDeletion,
            titleVisibility: .visible
        ) {
            Button("post.delete", role: .destructive) {
                Task {
                    guard !isDeletingPhoto, !isBlocking else { return }
                    isDeletingPhoto = true
                    let deleted = await store.deletePost(current)
                    isDeletingPhoto = false
                    if deleted {
                        close()
                    }
                }
            }
            Button("nav.cancel", role: .cancel) { }
        }
        .sheet(isPresented: $showingSharingPermissions) {
            PostSharingPermissionsView(
                post: current,
                store: store,
                close: { showingSharingPermissions = false },
                onUpdated: { templateAvailable = $0 }
            )
        }
        .task(id: current.id) {
            templateAvailable = await store.templateStatuses(
                postIDs: [current.id]
            )?.first?.available == true
        }
        .confirmationDialog(
            "post.report.choose_reason",
            isPresented: $choosingReportReason,
            titleVisibility: .visible
        ) {
            ForEach(ReportReason.allCases, id: \.self) { reason in
                Button(LocalizedStringKey(reason.title), role: .destructive) {
                    Task {
                        if await store.report(post, reason: reason) {
                            reportSubmitted = true
                        } else {
                            reportFailed = true
                        }
                    }
                }
            }
        }
        .alert(
            "post.report.success",
            isPresented: $reportSubmitted,
            actions: { }
        )
        .alert(
            "post.report.failure",
            isPresented: $reportFailed,
            actions: { }
        )
        .confirmationDialog(
            "post.block.title",
            isPresented: $confirmingBlock,
            titleVisibility: .visible
        ) {
            Button("post.block", role: .destructive) {
                Task {
                    guard !isBlocking else { return }
                    isBlocking = true
                    let blocked = await store.block(current)
                    isBlocking = false
                    if blocked {
                        close()
                    } else {
                        blockFailed = true
                    }
                }
            }
            Button("nav.cancel", role: .cancel) { }
        }
        .disabled(isBlocking)
        .overlay {
            if isBlocking { ProgressView() }
        }
        .alert("post.block.title", isPresented: $blockFailed) {
            Button("common.ok", role: .cancel) { }
        } message: {
            Text("Try Again")
        }
    }

    private var magnificationGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                isMagnifying = true
                scale = min(max(value.magnification, 1), 4)
                dragOffset = .zero
            }
            .onEnded { _ in
                withAnimation(.easeOut(duration: 0.2)) { scale = 1 }
                isMagnifying = false
            }
    }

    private var dismissGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                guard !isDeletingPhoto, !isBlocking, !isMagnifying, scale == 1 else { return }
                dragOffset = value.translation
            }
            .onEnded { value in
                guard !isDeletingPhoto, !isBlocking, !isMagnifying, scale == 1 else { return }
                let actual = hypot(value.translation.width, value.translation.height)
                let predicted = hypot(
                    value.predictedEndTranslation.width,
                    value.predictedEndTranslation.height
                )
                if actual > 70 || predicted > 120 {
                    close()
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                        dragOffset = .zero
                    }
                }
            }
    }

    private func previewButton(
        systemName: String,
        accessibilityKey: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName).font(.title2.bold()).frame(width: 58, height: 58).background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityKey)
    }
}

enum ComposerMediaSource {
    case captured(CapturedPostPhoto)
    case photoPicker(PhotosPickerItem)
}

struct ComposerPayload: Identifiable {
    let id = UUID()
    let source: ComposerMediaSource

    init(capturedPhoto: CapturedPostPhoto) {
        source = .captured(capturedPhoto)
    }

    init(pickerItem: PhotosPickerItem) {
        source = .photoPicker(pickerItem)
    }
}

protocol PhotoAssetLocationReading {
    @MainActor
    func locationEvidence(for localIdentifier: String?) async -> PhotoLocationEvidence?
}

struct SystemPhotoAssetLocationReader: PhotoAssetLocationReading {
    @MainActor
    func locationEvidence(for localIdentifier: String?) async -> PhotoLocationEvidence? {
        guard let localIdentifier, !localIdentifier.isEmpty else { return nil }
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else { return nil }
        let assets = PHAsset.fetchAssets(
            withLocalIdentifiers: [localIdentifier],
            options: nil
        )
        guard let location = assets.firstObject?.location else { return nil }
        return PhotoLocationEvidence(assetLocation: location)
    }
}

protocol PostPlaceResolving: Sendable {
    func locationSummary(for coordinate: GeoCoordinate) async -> LocationSummary?
}

private struct TourismAttractionDataset: Decodable {
    let sourceURL: String
    let providerID: String
    let license: String
    let updateTime: String
    let attractions: [TourismAttraction]

    enum CodingKeys: String, CodingKey {
        case sourceURL = "SourceURL"
        case providerID = "ProviderID"
        case license = "License"
        case updateTime = "UpdateTime"
        case attractions = "Attractions"
    }
}

struct TourismAttraction: Decodable, Equatable, Sendable {
    let id: String
    let name: String
    let latitude: Double
    let longitude: Double

    enum CodingKeys: String, CodingKey {
        case id = "AttractionID"
        case name = "AttractionName"
        case latitude = "PositionLat"
        case longitude = "PositionLon"
    }

    var isValid: Bool {
        !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            GeoCoordinate(latitude: latitude, longitude: longitude).isValid
    }
}

struct TourismAttractionCatalog: Sendable {
    static let bundled = loadBundled()

    private let attractions: [TourismAttraction]
    var count: Int { attractions.count }

    init(attractions: [TourismAttraction]) {
        self.attractions = attractions.filter(\.isValid)
    }

    private init(dataset: TourismAttractionDataset) {
        attractions = dataset.attractions.filter(\.isValid)
    }

    func nearest(to coordinate: GeoCoordinate, within radius: CLLocationDistance) -> LocationSummary? {
        guard coordinate.isValid, radius.isFinite, radius >= 0 else { return nil }
        let origin = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let candidate = attractions.compactMap { attraction -> (TourismAttraction, CLLocationDistance)? in
            let distance = origin.distance(from: CLLocation(
                latitude: attraction.latitude,
                longitude: attraction.longitude
            ))
            guard distance.isFinite, distance <= radius else { return nil }
            return (attraction, distance)
        }.min { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            return lhs.0.id < rhs.0.id
        }
        guard let attraction = candidate?.0 else { return nil }
        return .custom(
            name: attraction.name.trimmingCharacters(in: .whitespacesAndNewlines),
            latitude: attraction.latitude,
            longitude: attraction.longitude
        )
    }

    private static func loadBundled() -> TourismAttractionCatalog {
        guard let url = Bundle.main.url(forResource: "TourismAttractions", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let dataset = try? JSONDecoder().decode(TourismAttractionDataset.self, from: data) else {
            return TourismAttractionCatalog(attractions: [])
        }
        return TourismAttractionCatalog(dataset: dataset)
    }
}

struct TourismFirstPostPlaceResolver: PostPlaceResolving {
    static let searchRadius: CLLocationDistance = 100

    let catalog: TourismAttractionCatalog
    let fallbackResolver: any PostPlaceResolving

    init(
        catalog: TourismAttractionCatalog = .bundled,
        fallbackResolver: any PostPlaceResolving = MapKitPostPlaceResolver()
    ) {
        self.catalog = catalog
        self.fallbackResolver = fallbackResolver
    }

    func locationSummary(for coordinate: GeoCoordinate) async -> LocationSummary? {
        if let tourismPlace = catalog.nearest(to: coordinate, within: Self.searchRadius) {
            return tourismPlace
        }
        return await fallbackResolver.locationSummary(for: coordinate)
    }
}

struct MapKitPostPlaceResolver: PostPlaceResolving, Sendable {
    static let searchRadius: CLLocationDistance = 250
    static let timeoutNanoseconds: UInt64 = 4_000_000_000

    func locationSummary(for coordinate: GeoCoordinate) async -> LocationSummary? {
        guard coordinate.isValid else { return nil }
        return await withTaskGroup(of: LocationSummary?.self) { group in
            group.addTask { await search(for: coordinate) }
            group.addTask {
                try? await Task.sleep(nanoseconds: Self.timeoutNanoseconds)
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    private func search(for coordinate: GeoCoordinate) async -> LocationSummary? {
        let request = MKLocalPointsOfInterestRequest(
            center: coordinate.coreLocationCoordinate,
            radius: Self.searchRadius
        )
        guard let response = try? await MKLocalSearch(request: request).start(),
              !Task.isCancelled else { return nil }
        let origin = CLLocation(
            latitude: coordinate.latitude,
            longitude: coordinate.longitude
        )
        let candidate = response.mapItems
            .compactMap { item -> (item: MKMapItem, name: String, distance: CLLocationDistance)? in
                let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !name.isEmpty, item.pointOfInterestCategory != nil else { return nil }
                let itemCoordinate = item.placemark.coordinate
                let distance = origin.distance(from: CLLocation(
                    latitude: itemCoordinate.latitude,
                    longitude: itemCoordinate.longitude
                ))
                guard distance <= Self.searchRadius else { return nil }
                return (item, name, distance)
            }
            .sorted {
                if abs($0.distance - $1.distance) > 0.1 {
                    return $0.distance < $1.distance
                }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            .first
        guard let candidate else { return nil }
        let resolvedCoordinate = candidate.item.placemark.coordinate
        return LocationSummary(
            id: nil,
            stableKey: nil,
            kind: "mapkit",
            name: candidate.name,
            latitude: resolvedCoordinate.latitude,
            longitude: resolvedCoordinate.longitude,
            mapKitIdentifier: mapKitIdentifier(for: candidate.item),
            publishedPostCount: 0
        )
    }

    private func mapKitIdentifier(for item: MKMapItem) -> String? {
        if #available(iOS 18.0, *) { return item.identifier?.rawValue }
        return nil
    }
}

private struct TemplatePermissionInfoButton: View {
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("post.template_permission.description")
        .alert("post.template_permission", isPresented: $isPresented) {
            Button("common.ok", role: .cancel) {}
        } message: {
            Text("post.template_permission.default_info")
                + Text("\n\n")
                + Text("post.template_permission.description")
        }
    }
}

struct PostComposerView: View {
    let payload: ComposerPayload
    @ObservedObject var store: SocialStore
    let close: () -> Void
    let requestCompliance: () -> Void
    private let photoAssetLocationReader: any PhotoAssetLocationReading
    private let placeResolver: any PostPlaceResolving
    @StateObject private var search = LocationSearchModel()
    @State private var caption = ""
    @State private var selectedLocation: LocationSummary?
    @State private var previewImage: UIImage?
    @State private var preparedDraft: PostDraft?
    @State private var photoLoadFailed = false
    @State private var photoLoadAttempt = 0
    @State private var photoLoadIsSlow = false
    @State private var allowsTemplateUse = true
    @State private var isLocationExpanded = false
    @State private var isLocationSuggestionSettled = false
    @State private var hasUserEditedLocation = false
    @FocusState private var isCaptionFocused: Bool
    @FocusState private var isLocationSearchFocused: Bool

    init(
        payload: ComposerPayload,
        store: SocialStore,
        close: @escaping () -> Void,
        requestCompliance: @escaping () -> Void,
        photoAssetLocationReader: any PhotoAssetLocationReading = SystemPhotoAssetLocationReader(),
        placeResolver: any PostPlaceResolving = TourismFirstPostPlaceResolver()
    ) {
        self.payload = payload
        self.store = store
        self.close = close
        self.requestCompliance = requestCompliance
        self.photoAssetLocationReader = photoAssetLocationReader
        self.placeResolver = placeResolver
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 12) {
                    HStack(spacing: 0) {
                        Button {
                            beginManualLocationEditing()
                            let willExpand = !isLocationExpanded
                            withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
                                isLocationExpanded = willExpand
                            }
                            if willExpand {
                                DispatchQueue.main.async {
                                    isLocationSearchFocused = true
                                }
                            } else {
                                isLocationSearchFocused = false
                            }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: selectedLocation == nil
                                      ? "mappin"
                                      : "mappin.circle.fill")
                                if let selectedLocation {
                                    Text(selectedLocation.name).lineLimit(1)
                                } else {
                                    Text("Add Location")
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .frame(height: 48)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())

                        if selectedLocation != nil {
                            Button {
                                beginManualLocationEditing()
                                selectedLocation = nil
                                isLocationSearchFocused = false
                                withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
                                    isLocationExpanded = false
                                }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("a11y.post.remove_location")
                        }
                    }
                    .background(
                        .thinMaterial,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )

                    if isLocationExpanded {
                        ZStack {
                            Map(position: $search.position)
                                .mapStyle(.standard(pointsOfInterest: .all, showsTraffic: false))
                                .onMapCameraChange(frequency: .onEnd) {
                                    search.center = $0.region.center
                                }
                            Image(systemName: "mappin")
                                .font(.title)
                                .foregroundStyle(Brand.pink)
                                .allowsHitTesting(false)
                        }
                        .frame(height: 210)
                        .clipShape(RoundedRectangle(cornerRadius: 18))

                        HStack {
                            Image(systemName: "magnifyingglass")
                            TextField("post.location_search", text: $search.query)
                                .textInputAutocapitalization(.words)
                                .focused($isLocationSearchFocused)
                            Button {
                                Task {
                                    selectedLocation = await search.locationAtCenter()
                                    isLocationSearchFocused = false
                                    withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
                                        isLocationExpanded = false
                                    }
                                }
                            } label: {
                                Image(systemName: "mappin.circle").font(.title2)
                            }
                            .accessibilityLabel("a11y.post.use_map_center")
                        }
                        .padding(10)
                        .background(
                            .thinMaterial,
                            in: RoundedRectangle(cornerRadius: 14)
                        )

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                ForEach(search.results, id: \.self) { completion in
                                    Button(completion.title) {
                                        Task {
                                            guard let location = await search.select(completion)
                                            else { return }
                                            selectedLocation = location
                                            isLocationSearchFocused = false
                                            withAnimation(.snappy(duration: 0.24, extraBounce: 0)) {
                                                isLocationExpanded = false
                                            }
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                    }

                    Group {
                        if let previewImage {
                            Image(uiImage: previewImage)
                                .resizable()
                                .scaledToFit()
                        } else {
                            RoundedRectangle(cornerRadius: 18)
                                .fill(.white.opacity(0.06))
                                .frame(minHeight: 240)
                                .overlay {
                                    if photoLoadFailed {
                                        VStack(spacing: 12) {
                                            Text("post.photo_load_failed")
                                                .font(.footnote)
                                                .foregroundStyle(.secondary)
                                                .multilineTextAlignment(.center)
                                            Button {
                                                photoLoadFailed = false
                                                photoLoadAttempt += 1
                                            } label: {
                                                Image(systemName: "arrow.clockwise")
                                                    .font(.title3.bold())
                                                    .frame(width: 44, height: 44)
                                                    .background(.ultraThinMaterial, in: Circle())
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("a11y.profile.retry_photo")
                                        }
                                        .padding()
                                    } else {
                                        VStack(spacing: 12) {
                                            ProgressView()
                                            if photoLoadIsSlow, isPickerSource {
                                                Text("post.photo_loading_icloud")
                                                    .font(.footnote)
                                                    .foregroundStyle(.secondary)
                                                    .multilineTextAlignment(.center)
                                            }
                                        }
                                        .padding()
                                        // Local photos load almost instantly; a slow picker
                                        // transfer is the system downloading the iCloud original.
                                        .task(id: photoLoadAttempt) {
                                            photoLoadIsSlow = false
                                            try? await Task.sleep(for: .seconds(1.5))
                                            if !Task.isCancelled { photoLoadIsSlow = true }
                                        }
                                    }
                                }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18))

                    ZStack(alignment: .bottomTrailing) {
                        TextEditor(text: $caption)
                            .frame(minHeight: 88, maxHeight: 140)
                            .padding(6)
                            .background(
                                .thinMaterial,
                                in: RoundedRectangle(cornerRadius: 16)
                            )
                            .focused($isCaptionFocused)
                            .onChange(of: caption) { _, value in
                                let limited = PostCaptionPolicy.limited(value)
                                if limited != value { caption = limited }
                            }

                        let count = PostCaptionPolicy.count(caption)
                        if count >= PostCaptionPolicy.counterThreshold {
                            Text("\(count)/\(PostCaptionPolicy.limit)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(12)
                        }
                    }

                    HStack(spacing: 12) {
                        Toggle("post.template_permission", isOn: $allowsTemplateUse)
                            .accessibilityHint("post.template_permission.description")
                        TemplatePermissionInfoButton()
                    }
                    .padding(14)
                    .background(
                        .thinMaterial,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 88)
            }
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: close) { Image(systemName: "xmark") }
                        .accessibilityLabel("nav.close")
                }
                if isCaptionFocused || isLocationSearchFocused {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            dismissKeyboard()
                        } label: {
                            Image(systemName: "keyboard.chevron.compact.down")
                        }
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
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Spacer()
                    Button(action: publish) {
                        Group {
                            if preparedDraft == nil || !isLocationSuggestionSettled {
                                ProgressView()
                            } else {
                                Image(systemName: "paperplane.fill")
                                    .font(.title2.bold())
                            }
                        }
                        .frame(width: 58, height: 58)
                        .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("a11y.post.publish")
                    .disabled(
                        preparedDraft == nil ||
                            !isLocationSuggestionSettled ||
                            !store.canUseSocialFeatures ||
                            !store.isModerationEligible
                    )
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
            }
            .task(id: "\(payload.id)-\(photoLoadAttempt)") {
                guard preparedDraft == nil else { return }
                do {
                    let prepared: PreparedPostImage
                    let sourceLocationEvidence: PhotoLocationEvidence?
                    switch payload.source {
                    case .photoPicker(let pickerItem):
                        async let assetLocationEvidence = photoAssetLocationReader.locationEvidence(
                            for: pickerItem.itemIdentifier
                        )
                        let data = try await Self.loadPickerData(pickerItem)
                        PhotoImportPipeline.mark("asset_loaded")
                        prepared = try await PhotoImportPipeline.prepare(data)
                        sourceLocationEvidence = await assetLocationEvidence
                            ?? prepared.sourceCoordinate.map {
                                PhotoLocationEvidence(coordinate: $0)
                            }
                    case .captured(let photo):
                        guard let data = photo.image.jpegData(compressionQuality: 1) else {
                            throw PhotoImportPipeline.ImportError.invalidImage
                        }
                        prepared = try await PhotoImportPipeline.prepare(data)
                        if let capturedLocationEvidence = photo.sourceLocationEvidence {
                            sourceLocationEvidence = capturedLocationEvidence
                        } else {
                            sourceLocationEvidence = await photoAssetLocationReader.locationEvidence(
                                for: photo.photoAssetLocalIdentifier
                            ) ?? prepared.sourceCoordinate.map {
                                PhotoLocationEvidence(coordinate: $0)
                            }
                        }
                    }
                    guard !Task.isCancelled else { return }
                    previewImage = UIImage(data: prepared.fullJPEG, scale: 1)
                    preparedDraft = prepared.draft()
                    guard !hasUserEditedLocation,
                          let sourceLocationEvidence,
                          let automaticLandmarkCoordinate =
                            sourceLocationEvidence.automaticLandmarkCoordinate else {
                        isLocationSuggestionSettled = true
                        return
                    }
                    let suggestedLocation = await placeResolver.locationSummary(
                        for: automaticLandmarkCoordinate
                    )
                    guard !Task.isCancelled else { return }
                    if !hasUserEditedLocation {
                        selectedLocation = suggestedLocation
                    }
                    isLocationSuggestionSettled = true
                } catch {
                    guard !Task.isCancelled else { return }
                    photoLoadFailed = true
                    isLocationSuggestionSettled = true
                }
            }
        }
    }

    private var isPickerSource: Bool {
        if case .photoPicker = payload.source { return true }
        return false
    }

    /// iCloud-only originals download inside the picker transfer and can fail
    /// transiently, so retry briefly before reporting the photo as unloadable.
    private static func loadPickerData(_ item: PhotosPickerItem) async throws -> Data {
        var attempt = 0
        while true {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw PhotoImportPipeline.ImportError.missingData
                }
                return data
            } catch {
                attempt += 1
                guard attempt < 3, !Task.isCancelled else { throw error }
                try await Task.sleep(for: .seconds(attempt))
            }
        }
    }

    private func publish() {
        guard var draft = preparedDraft, isLocationSuggestionSettled else { return }
        draft.location = selectedLocation
        draft.caption = caption.isEmpty ? nil : caption
        draft.preciseCoordinate = selectedLocation.map {
            GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude)
        }
        draft.isPublic = allowsTemplateUse
        draft.allowsTemplateUse = allowsTemplateUse
        switch store.enqueuePublish(draft) {
        case .queued, .alreadyQueued:
            close()
        case .requiresCompliance:
            requestCompliance()
        case .complianceUnavailable:
            Task { await store.refreshCompliancePreferences() }
        case .requiresProfileID, .unavailable:
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    private func beginManualLocationEditing() {
        hasUserEditedLocation = true
        isLocationSuggestionSettled = true
    }

    private func dismissKeyboard() {
        isCaptionFocused = false
        isLocationSearchFocused = false
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}

private struct PostSharingPermissionsView: View {
    let post: SocialPost
    @ObservedObject var store: SocialStore
    let close: () -> Void
    let onUpdated: (Bool) -> Void
    @State private var allowsTemplateUse = false
    @State private var isUpdating = false
    @State private var hasLoadedPermission = false

    init(
        post: SocialPost,
        store: SocialStore,
        close: @escaping () -> Void,
        onUpdated: @escaping (Bool) -> Void
    ) {
        self.post = post
        self.store = store
        self.close = close
        self.onUpdated = onUpdated
        _allowsTemplateUse = State(initialValue: post.isPublic)
    }

    var body: some View {
        NavigationStack {
            Form {
                HStack(spacing: 12) {
                    Toggle(
                        "post.template_permission",
                        isOn: Binding(
                            get: { allowsTemplateUse },
                            set: updateTemplatePermission
                        )
                    )
                    .accessibilityHint("post.template_permission.description")
                    .disabled(isUpdating || !hasLoadedPermission)
                    TemplatePermissionInfoButton()
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: close) { Image(systemName: "xmark") }
                        .accessibilityLabel("nav.close")
                }
            }
            .task {
                let available = await store.templateStatuses(
                    postIDs: [post.id]
                )?.first?.available == true
                guard !Task.isCancelled else { return }
                allowsTemplateUse = available
                onUpdated(available)
                hasLoadedPermission = true
            }
        }
    }

    private func updateTemplatePermission(_ value: Bool) {
        guard !isUpdating else { return }
        isUpdating = true
        Task {
            if await store.setPostTemplatePermission(
                postID: post.id,
                allowsTemplateUse: value
            ) {
                allowsTemplateUse = value
                onUpdated(value)
            }
            isUpdating = false
        }
    }
}

@MainActor
final class LocationSearchModel: NSObject, ObservableObject, @preconcurrency MKLocalSearchCompleterDelegate {
    @Published var query = "" { didSet { completer.queryFragment = query } }
    @Published var results: [MKLocalSearchCompletion] = []
    @Published var position: MapCameraPosition = .region(.init(center: .init(latitude: 25.038, longitude: 121.565), span: .init(latitudeDelta: 0.08, longitudeDelta: 0.08)))
    var center = CLLocationCoordinate2D(latitude: 25.038, longitude: 121.565)
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.resultTypes = .pointOfInterest
        completer.delegate = self
    }
    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) { results = Array(completer.results.prefix(8)) }
    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) { results = [] }

    func select(_ completion: MKLocalSearchCompletion) async -> LocationSummary? {
        let request = MKLocalSearch.Request(completion: completion)
        guard let item = try? await MKLocalSearch(request: request).start().mapItems.first else { return nil }
        let coordinate = item.placemark.coordinate
        position = .region(.init(center: coordinate, span: .init(latitudeDelta: 0.012, longitudeDelta: 0.012)))
        return .init(id: nil, stableKey: nil, kind: "mapkit", name: item.name ?? completion.title, latitude: coordinate.latitude, longitude: coordinate.longitude, mapKitIdentifier: mapKitIdentifier(for: item), publishedPostCount: 0)
    }

    func locationAtCenter() async -> LocationSummary {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = "photo"
        request.region = .init(center: center, span: .init(latitudeDelta: 0.003, longitudeDelta: 0.003))
        if let item = try? await MKLocalSearch(request: request).start().mapItems.first {
            return .init(id: nil, stableKey: nil, kind: "mapkit", name: item.name ?? coordinateName, latitude: center.latitude, longitude: center.longitude, mapKitIdentifier: mapKitIdentifier(for: item), publishedPostCount: 0)
        }
        return .custom(name: coordinateName, latitude: center.latitude, longitude: center.longitude)
    }

    private var coordinateName: String { String(format: "%.5f, %.5f", center.latitude, center.longitude) }
    private func mapKitIdentifier(for item: MKMapItem) -> String? {
        if #available(iOS 18.0, *) { return item.identifier?.rawValue }
        return nil
    }
}

struct SocialSignInView: View {
    @ObservedObject var store: SocialStore
    @State private var appleNonce: String?
    @State private var email = ""
    @State private var password = ""
    @State private var isSigningIn = false
    @State private var signInFailed = false
    @State private var appleSignInFailed = false
    @State private var isSendingMagicLink = false
    @State private var magicLinkSent = false
    @State private var magicLinkFailed = false

    private var normalizedEmail: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Group {
            if store.isConfigured {
                VStack(spacing: 14) {
                    TextField("auth.email", text: $email)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 14)
                        .frame(height: 50)
                        .background(
                            Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 12)
                        )
                        .onChange(of: email) { _, _ in
                            signInFailed = false
                            magicLinkSent = false
                            magicLinkFailed = false
                        }

                    SecureField("auth.password", text: $password)
                        .textContentType(.password)
                        .padding(.horizontal, 14)
                        .frame(height: 50)
                        .background(
                            Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 12)
                        )
                        .onChange(of: password) { _, _ in
                            signInFailed = false
                        }

                    Button("auth.sign_in_email") {
                        appleSignInFailed = false
                        isSigningIn = true
                        signInFailed = false
                        Task {
                            let signedIn = await store.signIn(
                                email: normalizedEmail,
                                password: password
                            )
                            signInFailed = !signedIn
                            isSigningIn = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                    .disabled(
                        normalizedEmail.isEmpty || password.isEmpty ||
                        isSigningIn || isSendingMagicLink
                    )

                    if isSigningIn {
                        ProgressView()
                    }

                    if signInFailed {
                        Label(
                            "auth.sign_in_failed",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(.secondary)
                    }

                    Button("auth.send_magic_link") {
                        let destination = normalizedEmail
                        isSendingMagicLink = true
                        magicLinkSent = false
                        magicLinkFailed = false
                        Task {
                            let sent = await store.sendMagicLink(email: destination)
                            magicLinkSent = sent
                            magicLinkFailed = !sent
                            isSendingMagicLink = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                    .disabled(
                        normalizedEmail.isEmpty || isSendingMagicLink ||
                        isSigningIn || magicLinkSent
                    )

                    if magicLinkSent {
                        Text("auth.check_email")
                            .foregroundStyle(.secondary)
                    }

                    if magicLinkFailed {
                        Label(
                            "auth.magic_link_failed",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(.secondary)
                    }

#if !FIRSTGRAM_PERSONAL_TEAM
                    SignInWithAppleButton(.signIn) { request in
                        isSigningIn = true
                        appleSignInFailed = false
                        signInFailed = false
                        request.requestedScopes = [.email, .fullName]
                        let raw = UUID().uuidString
                        appleNonce = raw
                        request.nonce = SHA256.hash(data: Data(raw.utf8))
                            .map { String(format: "%02x", $0) }
                            .joined()
                    } onCompletion: { result in
                        if case let .failure(error) = result {
                            appleSignInFailed = (error as? ASAuthorizationError)?.code != .canceled
                            isSigningIn = false
                            appleNonce = nil
                            return
                        }
                        guard case let .success(authorization) = result,
                              let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                              let data = credential.identityToken,
                              let token = String(data: data, encoding: .utf8) else {
                            appleSignInFailed = true
                            isSigningIn = false
                            appleNonce = nil
                            return
                        }
                        let nonce = appleNonce
                        appleNonce = nil
                        let fullName = credential.fullName.flatMap {
                            PersonNameComponentsFormatter().string(from: $0)
                        }
                        Task {
                            let signedIn = await store.signInWithApple(
                                identityToken: token,
                                nonce: nonce,
                                fullName: fullName
                            )
                            appleSignInFailed = !signedIn
                            isSigningIn = false
                        }
                    }
                    .signInWithAppleButtonStyle(.white)
                    .frame(height: 50)
                    .disabled(isSigningIn || isSendingMagicLink)
                    if appleSignInFailed {
                        Label("Try Again", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.secondary)
                    }
#endif
                }
            } else {
                Image(systemName: "person.3")
                    .font(.system(size: 46, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(28)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28))
        .padding()
    }
}

struct ProfileIDCreationView: View {
    @ObservedObject var store: SocialStore
    let requestAgeConfirmation: () -> Void
    @State private var profileID = ""
    @State private var isSubmitting = false
    @State private var submissionFailed = false
    @State private var failureReason: ProfileIDClaimError?
    @State private var confirmingLogout = false
    @FocusState private var isFocused: Bool

    /// The reason to show under the field: a server rejection, or the local
    /// rules while the typed ID is still too short to submit.
    private var visibleReason: ProfileIDClaimError? {
        if let failureReason { return failureReason }
        if !profileID.isEmpty, !ProfileIDPolicy.isValid(profileID) { return .invalid }
        return nil
    }

    private var canSubmit: Bool {
        ProfileIDPolicy.isValid(profileID) && !isSubmitting
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch store.profileIDState {
            case .loading:
                ProgressView()
                    .tint(Brand.pink)
            case .unavailable:
                Button {
                    Task { await store.retryProfileIDStatus() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.title2.bold())
                        .frame(width: 50, height: 50)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("profile.retry_id_status")
            case .unclaimed:
                VStack(spacing: 18) {
                    Text("ID")
                        .font(.title.bold())

                    HStack(spacing: 8) {
                        Text("@")
                            .font(.title3.bold())
                        TextField("ID", text: $profileID)
                            .textInputAutocapitalization(.never)
                            .textContentType(.username)
                            .autocorrectionDisabled()
                            .focused($isFocused)
                            .submitLabel(.done)
                            .onSubmit { submit() }
                            .onChange(of: profileID) { _, value in
                                let normalized = ProfileIDPolicy.normalized(value)
                                if normalized != value { profileID = normalized }
                                submissionFailed = false
                                failureReason = nil
                            }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 52)
                    .background(
                        Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 14)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(
                                submissionFailed ? Color.red : Color.clear,
                                lineWidth: 1
                            )
                    }

                    if let visibleReason {
                        Text(LocalizedStringKey(visibleReason.messageKey))
                            .font(.footnote)
                            .foregroundStyle(failureReason == nil ? Color.secondary : Color.red)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button { submit() } label: {
                        if isSubmitting {
                            ProgressView()
                        } else {
                            Image(systemName: "checkmark")
                                .font(.title2.bold())
                        }
                    }
                    .frame(width: 52, height: 52)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit)
                    .accessibilityLabel("ID")
                }
                .padding(28)
                .background(
                    .ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 28)
                )
                .padding()
                .task { isFocused = true }
            case .signedOut, .claimed:
                EmptyView()
            }
        }
        .safeAreaInset(edge: .bottom) {
            if store.session != nil && !store.hasClaimedProfileID {
                Button("settings.log_out") {
                    confirmingLogout = true
                }
                .buttonStyle(.bordered)
                .padding(.bottom, 20)
            }
        }
        // This screen also appears when an existing account's ID status fails to
        // load offline, so logging out here can delete that account's drafts.
        .confirmationDialog(
            "settings.log_out",
            isPresented: $confirmingLogout,
            titleVisibility: .visible
        ) {
            Button("settings.log_out", role: .destructive) {
                Task { await store.signOut() }
            }
        } message: {
            Text("settings.logout_data_warning")
        }
    }

    private func submit() {
        guard canSubmit else { return }
        guard !store.needsAgeConfirmation else {
            failureReason = .ageRequired
            requestAgeConfirmation()
            return
        }
        isSubmitting = true
        submissionFailed = false
        failureReason = nil
        Task {
            let accepted = await store.claimProfileID(profileID)
            isSubmitting = false
            failureReason = accepted ? nil : (store.profileIDClaimError ?? .unknown)
            if !accepted, store.needsAgeConfirmation {
                requestAgeConfirmation()
            } else {
                submissionFailed = !accepted
            }
        }
    }
}

struct SocialProfileView: View {
    @ObservedObject var store: SocialStore
    let showsCommerceDeletionWarning: Bool
    let userID: UUID?
    let shoot: (SocialPost) -> Void
    @State private var showingSettings = false
    @State private var showingCompliance = false
    @State private var profileEditor: ProfileEditRequest?
    @State private var selectedPost: SocialPost?
    @State private var failedDraftPendingDeletion: UUID?
    @State private var pendingLink: URL?
    @State private var showingLinkActions = false
    @State private var showingLinkRemoveFailure = false
    private let grid = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]

    init(
        store: SocialStore,
        showsCommerceDeletionWarning: Bool,
        userID: UUID? = nil,
        shoot: @escaping (SocialPost) -> Void = { _ in }
    ) {
        self.store = store
        self.showsCommerceDeletionWarning = showsCommerceDeletionWarning
        self.userID = userID
        self.shoot = shoot
    }

    private var resolvedUserID: UUID? {
        userID ?? store.session?.userID
    }

    private var overview: SocialProfileOverview? {
        resolvedUserID.flatMap(store.profileOverview(userID:))
    }

    private var isOwner: Bool {
        resolvedUserID != nil && resolvedUserID == store.session?.userID
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if resolvedUserID == nil {
                SocialSignInView(store: store)
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 14) {
                        if isOwner {
                            HStack {
                                Spacer()
                                Button {
                                    showingSettings = true
                                } label: {
                                    Image(systemName: "gearshape.fill")
                                        .foregroundStyle(Brand.pink)
                                        .frame(width: 44, height: 44)
                                }
                                .accessibilityLabel("a11y.profile.settings")
                            }
                            .padding(.top, 46)
                        } else {
                            Spacer().frame(height: 46)
                        }

                        if let overview {
                            ZStack(alignment: .bottomTrailing) {
                                AsyncImage(url: overview.avatarPath.flatMap(store.avatarURL(path:))) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Image(systemName: "person.crop.circle.fill").resizable()
                                }
                                .frame(width: 96, height: 96)
                                .clipShape(Circle())

                                if isOwner {
                                    profileEditIcon("pencil", label: "a11y.profile.edit") {
                                        editProfile(.avatar)
                                    }
                                    .offset(x: 8, y: 8)
                                    profileEditIcon("link", label: "profile.link") {
                                        if overview.link == nil {
                                            editProfile(.link)
                                        } else {
                                            showingLinkActions = true
                                        }
                                    }
                                    .offset(x: 44, y: 8)
                                }
                            }

                            Text("@\(overview.handle)")
                                .font(.title2.bold())
                                .foregroundStyle(Brand.pink)

                            if let displayName = overview.displayName {
                                Text(displayName).font(.headline)
                            }

                            if isOwner, let link = overview.link {
                                profileLink(link, title: overview.linkTitle)
                            }

                            // Visitors open the owner's link from an icon beside Follow.
                            if !isOwner {
                                HStack(spacing: 12) {
                                    if store.session != nil, let resolvedUserID {
                                        Button { Task { await store.toggleFollow(userID: resolvedUserID) } } label: {
                                            Image(systemName: overview.viewerFollowing
                                                  ? "person.crop.circle.badge.checkmark"
                                                  : "person.crop.circle.badge.plus")
                                                .font(.title2)
                                                .frame(width: 50, height: 50)
                                                .background(.ultraThinMaterial, in: Circle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(
                                            overview.viewerFollowing
                                                ? "a11y.profile.unfollow"
                                                : "a11y.profile.follow"
                                        )
                                    }
                                    if let link = overview.link {
                                        Button { pendingLink = link } label: {
                                            Image(systemName: "link")
                                                .font(.title2)
                                                .frame(width: 50, height: 50)
                                                .background(.ultraThinMaterial, in: Circle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("profile.link")
                                    }
                                }
                            }

                            HStack(spacing: 0) {
                                profileStat(
                                    value: overview.postCount,
                                    label: String(localized: "profile.posts")
                                )
                                profileStat(
                                    value: overview.flowerCount,
                                    label: String(localized: "profile.flowers")
                                )
                                profileStat(
                                    value: overview.followerCount,
                                    label: String(localized: "profile.followers")
                                )
                            }
                            .padding(.vertical, 12)

                            LazyVGrid(columns: grid, spacing: 4) {
                                if isOwner {
                                    ForEach(store.profilePendingDrafts) { draft in
                                        ZStack(alignment: .topTrailing) {
                                            ZStack {
                                                if let image = UIImage(data: draft.thumbnailJPEG) {
                                                    Image(uiImage: image)
                                                        .resizable()
                                                        .scaledToFill()
                                                }
                                                Color.black.opacity(0.18)
                                                if store.failedDraftIDs.contains(draft.id),
                                                   !store.uploadingDraftIDs.contains(draft.id) {
                                                    Button {
                                                        store.retryPendingDraft(draft.id)
                                                    } label: {
                                                        Image(systemName: "arrow.clockwise")
                                                            .font(.title3.bold())
                                                            .foregroundStyle(.white)
                                                            .frame(width: 44, height: 44)
                                                            .background(.ultraThinMaterial, in: Circle())
                                                    }
                                                    .buttonStyle(.plain)
                                                    .accessibilityLabel("a11y.profile.retry_photo")
                                                } else if let progress = store.publishProgress[draft.id] {
                                                    ProgressView(value: progress)
                                                        .progressViewStyle(.linear)
                                                        .tint(.white)
                                                        .padding(.horizontal, 12)
                                                } else {
                                                    ProgressView()
                                                        .tint(.white)
                                                }
                                            }
                                            .frame(maxWidth: .infinity)
                                            .aspectRatio(
                                                SocialMediaGridLayout.tileAspectRatio,
                                                contentMode: .fit
                                            )
                                            .clipped()

                                            if store.failedDraftIDs.contains(draft.id),
                                               !store.uploadingDraftIDs.contains(draft.id) {
                                                Button(role: .destructive) {
                                                    failedDraftPendingDeletion = draft.id
                                                } label: {
                                                    Image(systemName: "trash")
                                                        .foregroundStyle(.white)
                                                        .frame(width: 36, height: 36)
                                                        .background(.ultraThinMaterial, in: Circle())
                                                }
                                                .padding(6)
                                                .accessibilityLabel("post.delete")
                                            }
                                        }
                                    }
                                }
                                ForEach(profilePosts) { post in
                                    Button {
                                        LoadingFeedback.started()
                                        selectedPost = post
                                    } label: {
                                        SocialMediaGridPostTile(post: post, store: store)
                                    }
                                    .buttonStyle(.plain)
                                    .onAppear {
                                        guard post.id == profilePosts.last?.id,
                                              let resolvedUserID else { return }
                                        Task { await store.loadMoreProfilePosts(userID: resolvedUserID) }
                                    }
                                }
                            }
                        } else {
                            ProgressView().controlSize(.large)
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
        }
        .task(id: resolvedUserID) {
            if let resolvedUserID {
                await store.loadProfile(userID: resolvedUserID)
                guard !Task.isCancelled, store.profileOverview(userID: resolvedUserID) != nil else { return }
                BehaviorAnalytics.shared.record(.init("user_profile_viewed", type: "profile", target: resolvedUserID.uuidString, entry: "profile"))
            }
        }
        .fullScreenCover(item: $selectedPost) { post in
            SocialPostPreview(
                post: post,
                store: store,
                close: { selectedPost = nil },
                openProfile: {},
                shoot: {
                    BehaviorAnalytics.shared.prepare(entry: "profile"); shoot(post)
                    selectedPost = nil
                },
                treatsAsOwnPost: isOwner
            )
        }
        .fullScreenCover(isPresented: $showingSettings) {
            SocialSettingsView(
                store: store,
                showsCommerceDeletionWarning: showsCommerceDeletionWarning
            )
        }
        .sheet(isPresented: $showingCompliance) {
            ComplianceConsentView(
                store: store,
                close: { showingCompliance = false }
            )
        }
        .sheet(item: $profileEditor) { request in
            ProfileEditorView(store: store, profile: request.profile, mode: request.mode)
        }
        // An alert keeps the link actions centered instead of anchored near the icon.
        .alert(
            Text(verbatim: overview?.link.map { ProfileLinkPolicy.displayText(for: $0) } ?? ""),
            isPresented: $showingLinkActions
        ) {
            Button("profile.link_edit") { editProfile(.link) }
            Button("profile.link_visit_link") {
                if let url = overview?.link { UIApplication.shared.open(url) }
            }
            Button("profile.link_remove", role: .destructive) { removeOwnLink() }
            Button("nav.cancel", role: .cancel) { }
        }
        .alert("profile.save_failed", isPresented: $showingLinkRemoveFailure) {
            Button("common.ok") { }
        }
        .alert(
            "profile.link_confirm_title",
            isPresented: Binding(
                get: { pendingLink != nil },
                set: { if !$0 { pendingLink = nil } }
            ),
            presenting: pendingLink
        ) { url in
            Button("profile.link_visit") { UIApplication.shared.open(url) }
            Button("nav.cancel", role: .cancel) { }
        } message: { url in
            Text(verbatim: url.absoluteString)
        }
        .confirmationDialog(
            "post.delete.title",
            isPresented: Binding(
                get: { failedDraftPendingDeletion != nil },
                set: { if !$0 { failedDraftPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("post.delete", role: .destructive) {
                guard let id = failedDraftPendingDeletion else { return }
                store.discardFailedDraft(id)
                failedDraftPendingDeletion = nil
            }
            Button("nav.cancel", role: .cancel) {
                failedDraftPendingDeletion = nil
            }
        }
    }

    private var profilePosts: [SocialPost] {
        guard let resolvedUserID else { return [] }
        return store.profilePosts(userID: resolvedUserID)
    }

    private func editProfile(_ mode: ProfileEditorMode) {
        guard store.isModerationEligible else {
            showingCompliance = true
            return
        }
        profileEditor = overview.map { ProfileEditRequest(profile: $0, mode: mode) }
    }

    private func removeOwnLink() {
        guard store.isModerationEligible else {
            showingCompliance = true
            return
        }
        let bio = overview?.bio
        Task {
            let removed = await store.updateProfile(
                bio: bio,
                link: ProfileLinkUpdate(title: nil, url: nil),
                avatarJPEG: nil
            )
            if !removed { showingLinkRemoveFailure = true }
        }
    }

    private func profileEditIcon(
        _ systemImage: String,
        label: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.bold())
                .foregroundStyle(.black)
                .frame(width: 28, height: 28)
                .background(Brand.pink, in: Circle())
        }
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func profileLink(_ url: URL, title: String?) -> some View {
        let label = title.flatMap { $0.isEmpty ? nil : $0 }
            ?? ProfileLinkPolicy.displayText(for: url)
        return Button {
            pendingLink = url
        } label: {
            Label {
                Text(verbatim: label)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.leading)
            } icon: {
                Image(systemName: "link")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Brand.pink)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isLink)
    }

    private func profileStat(value: Int, label: String) -> some View {
        VStack(spacing: 4) {
            Text("\(value)").font(.headline)
            Text(label).font(.caption).foregroundStyle(Brand.green)
        }
        .frame(maxWidth: .infinity)
    }
}

private enum ProfileEditorMode {
    case avatar, link
}

private struct ProfileEditRequest: Identifiable {
    let id = UUID()
    let profile: SocialProfileOverview
    let mode: ProfileEditorMode
}

private struct ProfileEditorView: View {
    @ObservedObject var store: SocialStore
    let profile: SocialProfileOverview
    let mode: ProfileEditorMode
    @Environment(\.dismiss) private var dismiss
    @State private var bio: String
    @State private var linkTitle: String
    @State private var linkURL: String
    @State private var showingInvalidLink = false
    @State private var avatarPickerItem: PhotosPickerItem?
    @State private var avatarCropSelection: AvatarCropSelection?
    @State private var avatarImage: UIImage?
    @State private var avatarJPEG: Data?
    @State private var isLoadingAvatar = false
    @State private var isSaving = false
    @State private var showingSaveFailure = false

    init(store: SocialStore, profile: SocialProfileOverview, mode: ProfileEditorMode) {
        self.store = store
        self.profile = profile
        self.mode = mode
        _bio = State(initialValue: profile.bio ?? "")
        _linkTitle = State(initialValue: profile.linkTitle ?? "")
        _linkURL = State(initialValue: profile.linkURL ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                if mode == .avatar {
                    Section("profile.avatar") {
                        HStack {
                            Spacer()
                            PhotosPicker(selection: $avatarPickerItem, matching: .images) {
                                ZStack {
                                    avatar
                                    if isLoadingAvatar {
                                        Color.black.opacity(0.35)
                                        ProgressView().tint(.white)
                                    }
                                }
                                .frame(width: 112, height: 112)
                                .clipShape(Circle())
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: "photo.badge.plus")
                                        .font(.caption.bold())
                                        .foregroundStyle(.black)
                                        .frame(width: 30, height: 30)
                                        .background(Brand.pink, in: Circle())
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("profile.change_avatar")
                            Spacer()
                        }
                        .listRowBackground(Color.clear)
                    }
                }

                if mode == .link {
                    Section("profile.link") {
                        // The counter shares the title row so it can't read as the URL's limit.
                        HStack {
                            TextField("profile.link_title", text: $linkTitle)
                                .onChange(of: linkTitle) { _, value in
                                    let limited = ProfileLinkPolicy.limitedTitle(value)
                                    if limited != value { linkTitle = limited }
                                }
                            Text("\(ProfileLinkPolicy.titleCount(linkTitle))/\(ProfileLinkPolicy.titleLimit)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        TextField("profile.link_url", text: $linkURL)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: linkURL) { _, _ in showingInvalidLink = false }
                        if showingInvalidLink {
                            Text("profile.link_invalid_url")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .navigationTitle(mode == .avatar ? "profile.edit" : "profile.link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("nav.cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("profile.save") { save() }
                            .disabled(isLoadingAvatar)
                    }
                }
            }
        }
        .onChange(of: avatarPickerItem) { _, item in
            guard let item else { return }
            isLoadingAvatar = true
            Task {
                defer {
                    isLoadingAvatar = false
                    avatarPickerItem = nil
                }
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let image = try? await PhotoImportPipeline.prepareAvatarSource(data)
                else {
                    showingSaveFailure = true
                    return
                }
                avatarCropSelection = AvatarCropSelection(image: image)
            }
        }
        .fullScreenCover(item: $avatarCropSelection) { selection in
            AvatarCropView(image: selection.image) { cropRect in
                guard let jpeg = AvatarImageProcessor.jpeg(
                    from: selection.image,
                    normalizedCropRect: cropRect
                ), let image = UIImage(data: jpeg) else {
                    showingSaveFailure = true
                    avatarCropSelection = nil
                    return
                }
                avatarImage = image
                avatarJPEG = jpeg
                avatarCropSelection = nil
            } onCancel: {
                avatarCropSelection = nil
            }
            .ignoresSafeArea()
        }
        .alert("profile.save_failed", isPresented: $showingSaveFailure) {
            Button("common.ok") { }
        }
    }

    @ViewBuilder
    private var avatar: some View {
        if let avatarImage {
            Image(uiImage: avatarImage)
                .resizable()
                .scaledToFill()
        } else {
            AsyncImage(url: profile.avatarPath.flatMap(store.avatarURL(path:))) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
            }
        }
    }

    private func save() {
        guard !isSaving, !isLoadingAvatar else { return }
        let link: ProfileLinkUpdate?
        switch requestedLink() {
        case .invalid:
            showingInvalidLink = true
            return
        case .unchanged:
            link = nil
        case .update(let update):
            link = update
        }
        isSaving = true
        let normalizedBio = bio.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let saved = await store.updateProfile(
                bio: normalizedBio.isEmpty ? nil : normalizedBio,
                link: link,
                avatarJPEG: avatarJPEG
            )
            isSaving = false
            if saved {
                dismiss()
            } else {
                showingSaveFailure = true
            }
        }
    }
}

extension ProfileEditorView {
    fileprivate enum LinkRequest {
        case invalid
        case unchanged
        case update(ProfileLinkUpdate)
    }

    fileprivate func requestedLink() -> LinkRequest {
        let trimmedURL = linkURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            // Clearing the URL removes the whole link, including its title.
            return profile.linkURL == nil ? .unchanged : .update(.init(title: nil, url: nil))
        }
        guard let url = ProfileLinkPolicy.normalizedURL(trimmedURL) else { return .invalid }
        let trimmedTitle = linkTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let update = ProfileLinkUpdate(
            title: trimmedTitle.isEmpty ? nil : trimmedTitle,
            url: url.absoluteString
        )
        if update.url == profile.linkURL && update.title == profile.linkTitle {
            return .unchanged
        }
        return .update(update)
    }
}

private struct AvatarCropSelection: Identifiable {
    let id = UUID()
    let image: UIImage
}

private struct AvatarCropView: UIViewControllerRepresentable {
    let image: UIImage
    let onCommit: (CGRect) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> ReferenceCropViewController {
        let controller = ReferenceCropViewController(
            image: image,
            outputAspectRatio: 1,
            initialCropRect: PhotoFramingGeometry.centeredCropRect(
                imageSize: image.size,
                outputAspectRatio: 1
            )
        )
        controller.onCommit = onCommit
        controller.onCancel = onCancel
        return controller
    }

    func updateUIViewController(
        _ uiViewController: ReferenceCropViewController,
        context: Context
    ) {}
}

struct SocialSettingsView: View {
    @ObservedObject var store: SocialStore
    let showsCommerceDeletionWarning: Bool
    @Environment(\.dismiss) private var dismiss
    private enum SettingsPresentation: String, Identifiable {
        case tutorial, theme
        var id: String { rawValue }
    }
    @State private var presentation: SettingsPresentation?

    var body: some View {
        NavigationStack {
            List {
                Button {
                    presentation = .theme
                } label: {
                    HStack {
                        Label("theme.title", systemImage: "paintpalette")
                        Spacer()
                        Text(AppThemeStore.shared.current.titleKey).foregroundStyle(.secondary)
                    }
                }

                Button {
                    presentation = .tutorial
                } label: {
                    Label("settings.tutorial", systemImage: "camera.viewfinder")
                }

                Button {
                    openLanguageSettings()
                } label: {
                    HStack {
                        Label("settings.language", systemImage: "globe")
                        Spacer()
                        Text(currentLanguageLabel)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityHint("a11y.settings.language_hint")

                NavigationLink {
                    BlockedUsersView(store: store)
                } label: {
                    Label("settings.blocked_users", systemImage: "person.crop.circle.badge.xmark")
                }

                Link(destination: Self.legalURL(page: .privacy)) {
                    Label("settings.privacy_policy", systemImage: "hand.raised")
                }

                NavigationLink {
                    SocialSettingsHelpView(
                        store: store,
                        showsCommerceDeletionWarning: showsCommerceDeletionWarning,
                        onSessionEnded: { dismiss() }
                    )
                } label: {
                    Label("settings.help", systemImage: "questionmark.circle")
                }
            }
            .navigationTitle("settings.title")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                    }
                }
            }
        }
        .fullScreenCover(item: $presentation) { destination in
            switch destination {
            case .theme: ThemePickerView()
            case .tutorial: CameraTutorialView()
            }
        }
    }

    private var currentLanguageLabel: String {
        let localization = Bundle.main.preferredLocalizations.first ?? "en"
        if localization.lowercased().hasPrefix("zh") {
            return String(localized: "settings.language.zh_hant")
        }
        return String(localized: "settings.language.english")
    }

    private func openLanguageSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            return
        }
        UIApplication.shared.open(url)
    }

    static func legalURL(page: FirstgramLegalDocument) -> URL {
        FirstgramLegalDocument.url(
            page: page,
            preferredLocalization: Bundle.main.preferredLocalizations.first
        )
    }
}

struct SocialSettingsHelpView: View {
    @ObservedObject var store: SocialStore
    let showsCommerceDeletionWarning: Bool
    let onSessionEnded: () -> Void
    @State private var confirmingDelete = false
    @State private var isDeletingAccount = false
    @State private var showingDeleteFailure = false

    var body: some View {
        List {
            Section {
                NavigationLink {
                    ContentSafetySettingsView(store: store)
                } label: {
                    Label("privacy.settings", systemImage: "checkmark.shield")
                }

                Link(destination: SocialSettingsView.legalURL(page: .privacy)) {
                    Label("settings.privacy_policy", systemImage: "hand.raised")
                }

                Link(destination: SocialSettingsView.legalURL(page: .terms)) {
                    Label("settings.terms_of_service", systemImage: "doc.text")
                }

                Link(destination: SocialSettingsView.legalURL(page: .support)) {
                    Label("settings.support", systemImage: "questionmark.circle")
                }
            }

            Section {
                Button("settings.log_out") {
                    Task {
                        await store.signOut()
                        onSessionEnded()
                    }
                }

                Text("settings.logout_data_warning")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button("settings.delete_account") {
                    confirmingDelete = true
                }
                .disabled(isDeletingAccount)
            }
        }
        .navigationTitle("settings.help")
        .confirmationDialog(
            "settings.delete_account.title",
            isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button("settings.delete_account") {
                Task {
                    guard !isDeletingAccount else { return }
                    isDeletingAccount = true
                    defer { isDeletingAccount = false }
                    if await store.deleteAccount() {
                        onSessionEnded()
                    } else {
                        showingDeleteFailure = true
                    }
                }
            }
            Button("nav.cancel", role: .cancel) { }
        } message: {
            if showsCommerceDeletionWarning {
                Text("settings.delete_account.body")
            } else {
                Text("settings.delete_account.generic_body")
            }
        }
        .alert("settings.delete_account.failed", isPresented: $showingDeleteFailure) {
            Button("nav.cancel", role: .cancel) { }
        }
    }
}

enum FirstgramLegalDocument: CaseIterable {
    case privacy
    case terms
    case support

    private static let baseURL = URL(string: "https://sophieyu04.github.io/firstgram-public-docs/")!

    static func url(page: Self, preferredLocalization: String?) -> URL {
        let isTraditionalChinese = preferredLocalization?
            .lowercased()
            .hasPrefix("zh") == true
        let fileName: String
        switch (page, isTraditionalChinese) {
        case (.privacy, false): fileName = "PRIVACY_POLICY_EN.html"
        case (.privacy, true): fileName = "PRIVACY_POLICY_ZH_TW.html"
        case (.terms, false): fileName = "TERMS_OF_SERVICE_EN.html"
        case (.terms, true): fileName = "TERMS_OF_SERVICE_ZH_TW.html"
        case (.support, false): fileName = "SUPPORT_EN.html"
        case (.support, true): fileName = "SUPPORT_ZH_TW.html"
        }
        return baseURL.appendingPathComponent(fileName)
    }
}

struct ContentSafetySettingsView: View {
    @ObservedObject var store: SocialStore
    @State private var showingConsent = false

    var body: some View {
        Form {
            Button { showingConsent = true } label: {
                HStack {
                    Text("privacy.manage")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("privacy.settings")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingConsent) {
            ComplianceConsentView(store: store) { showingConsent = false }
        }
    }
}

struct ContentSafetyExplanationView: View {
    var body: some View {
        ScrollView {
            Text("safety.body")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("safety.title")
        .navigationBarTitleDisplayMode(.inline)
    }
}

enum ComplianceConsentMode {
    case contentSafety
    case creatorKit
}

struct ComplianceConsentView: View {
    @ObservedObject var store: SocialStore
    let mode: ComplianceConsentMode
    let onConsentSaved: (() -> Void)?
    let close: () -> Void
    @State private var age13OrOver = false
    @State private var hasAcceptedCreatorKitConsent = false
    @State private var showingAnalyticsDetails = false
    @State private var showingSafetyDetails = false
    @State private var showingModerationChoice = false
    @State private var showingModerationWithdrawal = false
    @State private var showingAnalyticsWithdrawal = false
    @State private var showingSaveFailure = false
    @State private var isSaving = false

    init(
        store: SocialStore,
        mode: ComplianceConsentMode = .contentSafety,
        onConsentSaved: (() -> Void)? = nil,
        close: @escaping () -> Void
    ) {
        self.store = store
        self.mode = mode
        self.onConsentSaved = onConsentSaved
        self.close = close
    }

    var body: some View {
        NavigationStack {
            Group {
                switch mode {
                case .contentSafety:
                    contentSafetyConsent
                case .creatorKit:
                    creatorKitConsent
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: close) { Image(systemName: "xmark") }
                }
                if mode == .contentSafety {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("nav.done", action: close)
                            .disabled(isSaving)
                    }
                }
            }
        }
        .onAppear {
            age13OrOver = store.compliancePreferences?.age13OrOver == true
            hasAcceptedCreatorKitConsent = false
        }
        .alert(
            showingSaveFailure ? LocalizedStringKey("Save failed") :
                (showingAnalyticsWithdrawal ? LocalizedStringKey("analytics.title") :
                 (showingModerationWithdrawal ? LocalizedStringKey("safety.withdraw_warning") : LocalizedStringKey("safety.title"))),
            isPresented: $showingModerationChoice
        ) {
            if showingSaveFailure {
                Button("nav.cancel", role: .cancel) { }
            } else if showingAnalyticsWithdrawal {
                Button("nav.cancel", role: .cancel) { }
                Button("safety.revoke", role: .destructive) { saveAnalytics(false) }
            } else if showingModerationWithdrawal {
                Button("nav.cancel", role: .cancel) { }
                Button("safety.revoke", role: .destructive) { save(moderationConsent: false) }
            } else {
                Button("safety.agree") { save(moderationConsent: true) }
                Button("safety.decline", role: .cancel) { save(moderationConsent: false) }
            }
        } message: {
            if !showingSaveFailure && !showingModerationWithdrawal && !showingAnalyticsWithdrawal { Text("safety.title") }
        }
    }

    private var contentSafetyConsent: some View {
        Form {
            // Age, content safety and analytics are all answered here; the
            // sheet stays open until Done so later toggles stay reachable.
            Toggle("safety.age_confirmation", isOn: Binding(
                get: { age13OrOver },
                set: { confirmed in
                    guard confirmed, !store.hasConfirmedAge, !isSaving else { return }
                    age13OrOver = true
                    saveAgeConfirmation()
                }
            ))
            .disabled(store.hasConfirmedAge || isSaving)

            Toggle(isOn: Binding(
                get: { store.compliancePreferences?.isModerationEligible == true },
                set: { allowed in
                    guard !isSaving else { return }
                    showingSaveFailure = false
                    showingAnalyticsWithdrawal = false
                    showingModerationWithdrawal = !allowed
                    showingModerationChoice = true
                }
            )) {
                HStack(spacing: 8) {
                    Text("safety.title")
                    Button { showingSafetyDetails.toggle() } label: {
                        Image(systemName: "info.circle")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("privacy.details"))
                }
            }
            .accessibilityIdentifier("compliance.moderationConsent")
            .disabled(!age13OrOver || isSaving)

            if showingSafetyDetails {
                Text("safety.body").font(.body)
            }

            Toggle(isOn: Binding(
                get: { store.compliancePreferences?.hasAnalyticsConsent == true },
                set: { allowed in
                    guard !isSaving else { return }
                    showingSaveFailure = false
                    if allowed {
                        saveAnalytics(true)
                    } else {
                        showingModerationWithdrawal = false
                        showingAnalyticsWithdrawal = true
                        showingModerationChoice = true
                    }
                }
            )) {
                HStack(spacing: 8) {
                    Text("analytics.title")
                    Button { showingAnalyticsDetails.toggle() } label: {
                        Image(systemName: "info.circle")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("privacy.details"))
                }
            }
            .accessibilityIdentifier("compliance.analyticsConsent")
            .disabled(!store.hasConfirmedAge || isSaving)
            if showingAnalyticsDetails {
                VStack(alignment: .leading, spacing: 16) {
                    Text("analytics.body")
                    Link("settings.privacy_policy", destination: FirstgramLegalDocument.url(page: .privacy, preferredLocalization: Bundle.main.preferredLocalizations.first))
                }
                .font(.body)
            }
            if showingSaveFailure { Text("privacy.save_failed").foregroundStyle(.red) }

            Section {
                Label {
                    Text("analytics.photos_private")
                } icon: {
                    Image(systemName: "lock.shield.fill")
                }
                .font(.body.weight(.semibold))
                .foregroundStyle(Brand.pink)
            }
        }
    }

    private func saveAgeConfirmation() {
        isSaving = true
        Task {
            let saved = await store.updateCompliancePreferences(
                age13OrOver: true,
                moderationConsent: store.compliancePreferences?.isModerationEligible == true
            )
            if !saved {
                age13OrOver = false
                showingSaveFailure = true
            }
            isSaving = false
        }
    }

    private func saveAnalytics(_ allowed: Bool) {
        isSaving = true
        Task {
            showingSaveFailure = !(await store.updateAnalyticsPreferences(allowed: allowed))
            isSaving = false
        }
    }

    private var creatorKitConsent: some View {
        VStack(alignment: .leading, spacing: 18) {
            Toggle("safety.age_confirmation", isOn: $age13OrOver)
                .disabled(store.hasConfirmedAge || isSaving)

            Toggle(
                "kit_editor.consent.accept_combined",
                isOn: $hasAcceptedCreatorKitConsent
            )
            .disabled(!age13OrOver || isSaving)

            creatorKitTerms

            Spacer(minLength: 0)

            Button(action: saveCreatorKitConsent) {
                Group {
                    if isSaving {
                        ProgressView()
                    } else {
                        Text("safety.agree")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(
                !age13OrOver ||
                    !hasAcceptedCreatorKitConsent ||
                    isSaving
            )
        }
        .padding(20)
        .navigationTitle("safety.title")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var creatorKitTerms: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("safety.title")
                    .font(.headline)
                Text("safety.body")
                    .foregroundStyle(.secondary)


                Divider()

                Text("kit_editor.rights.title")
                    .font(.headline)
                Text("kit_editor.rights.body")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 180)
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
        }
    }

    private func saveCreatorKitConsent() {
        guard age13OrOver,
              hasAcceptedCreatorKitConsent else { return }
        save(moderationConsent: true)
    }

    private func save(moderationConsent: Bool) {
        guard !isSaving else { return }
        isSaving = true
        Task {
            if await store.updateCompliancePreferences(
                age13OrOver: true,
                moderationConsent: moderationConsent
            ) {
                if moderationConsent {
                    onConsentSaved?()
                }
                if mode == .creatorKit { close() }
            } else {
                showingSaveFailure = true
                showingModerationChoice = true
            }
            isSaving = false
        }
    }
}

struct BlockedUsersView: View {
    @ObservedObject var store: SocialStore

    var body: some View {
        Group {
            if store.blockedUsers.isEmpty {
                ContentUnavailableView(
                    "post.block_list.empty",
                    systemImage: "person.crop.circle.badge.xmark"
                )
            } else {
                List(store.blockedUsers) { user in
                    HStack(spacing: 12) {
                        AsyncImage(url: user.avatarPath.flatMap(store.avatarURL(path:))) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            Image(systemName: "person.crop.circle.fill")
                                .resizable()
                                .scaledToFill()
                        }
                        .frame(width: 42, height: 42)
                        .clipShape(Circle())

                        VStack(alignment: .leading, spacing: 2) {
                            Text("@\(user.handle)")
                            if let displayName = user.displayName {
                                Text(displayName).font(.caption).foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        Button("post.unblock") {
                            Task { await store.unblock(user) }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .navigationTitle("post.block_list")
        .task { await store.loadBlockedUsers() }
    }
}

private struct SocialMapCameraMarker: View {
    var body: some View {
        Image(systemName: "camera.fill")
            .foregroundStyle(.black)
            .frame(width: 44, height: 44)
            .background(Brand.pink, in: Circle())
    }
}

private struct SocialMapViewport: Hashable {
    let minLatitude: Double
    let minLongitude: Double
    let maxLatitude: Double
    let maxLongitude: Double

    init(region: MKCoordinateRegion) {
        minLatitude = region.center.latitude - region.span.latitudeDelta / 2
        minLongitude = region.center.longitude - region.span.longitudeDelta / 2
        maxLatitude = region.center.latitude + region.span.latitudeDelta / 2
        maxLongitude = region.center.longitude + region.span.longitudeDelta / 2
    }
}

private struct SocialMapLoadID: Hashable {
    let isActive: Bool
    let viewport: SocialMapViewport?
}

private struct SocialMapSelectionLoadID: Hashable {
    let isActive: Bool
    let presentationID: UUID?
    let locationID: UUID?
}

struct MapLocationPresentation: Identifiable {
    let id = UUID()
    let location: LocationSummary
}

struct MapLocationSheetState {
    static let collapsedDetent: PresentationDetent = .fraction(0.45)

    var active: MapLocationPresentation?
    var detent = collapsedDetent
    private(set) var pendingLocation: LocationSummary?
    private var isReplacing = false

    mutating func select(_ location: LocationSummary) {
        if active != nil || isReplacing {
            pendingLocation = location
            isReplacing = true
            active = nil
        } else {
            open(location)
        }
    }

    @discardableResult
    mutating func didDismiss() -> Bool {
        guard isReplacing, let pendingLocation else {
            self.pendingLocation = nil
            isReplacing = false
            return false
        }
        self.pendingLocation = nil
        isReplacing = false
        open(pendingLocation)
        return true
    }

    mutating func dismiss() {
        pendingLocation = nil
        isReplacing = false
        active = nil
    }

    private mutating func open(_ location: LocationSummary) {
        detent = Self.collapsedDetent
        active = MapLocationPresentation(location: location)
    }
}

struct SocialMapView: View {
    @ObservedObject var store: SocialStore
    @ObservedObject var fcoin: FCoinStore
    let isActive: Bool
    let close: () -> Void
    let shoot: (SocialPost) -> Void
    let openStore: (StorePresentation) -> Void
    let useKit: (KitListing, Int?) -> Void
    @State private var position: MapCameraPosition = .automatic
    @State private var locationSheet = MapLocationSheetState()
    @State private var selectedMedia: [MapLocationMediaItem] = []
    @State private var actionAfterLocationSheetDismisses: (() -> Void)?
    @State private var presentedContent: MapContentDestination?
    @State private var selectedProfile: ProfileDestination?
    @State private var profileAfterPostDismissal: ProfileDestination?
    @StateObject private var locationProvider = DeviceLocationProvider()
    @State private var hasCenteredOnUserLocation = false
    @State private var viewport: SocialMapViewport?

    private enum MapContentDestination: Identifiable {
        case post(SocialPost)
        case kitPhoto(KitMapPhoto)

        var id: String {
            switch self {
            case .post(let post): return "post-\(post.id.uuidString)"
            case .kitPhoto(let photo): return "kit-photo-\(photo.id)"
            }
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Map(position: $position) {
                ForEach(store.locations) { location in
                    Annotation(location.name, coordinate: .init(latitude: location.latitude, longitude: location.longitude)) {
                        Button { select(location) } label: {
                            SocialMapCameraMarker()
                        }
                    }
                }
            }
            .mapStyle(.standard(pointsOfInterest: .all, showsTraffic: false))
            .mapControls {
                MapUserLocationButton()
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                viewport = SocialMapViewport(region: context.region)
            }
            .ignoresSafeArea()

            HStack {
                Button {
                    locationSheet.dismiss()
                    selectedMedia = []
                    actionAfterLocationSheetDismisses = nil
                    close()
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 46, height: 46)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("a11y.location.close")
                Spacer()
            }
            .padding()
        }
        .task(id: isActive) {
            if isActive {
                activateLocation()
            } else {
                locationSheet.dismiss()
                selectedMedia = []
                actionAfterLocationSheetDismisses = nil
                locationProvider.stop()
            }
        }
        .task(id: SocialMapLoadID(isActive: isActive, viewport: viewport)) {
            guard isActive, let viewport else { return }
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await store.loadLocations(
                minLatitude: viewport.minLatitude,
                minLongitude: viewport.minLongitude,
                maxLatitude: viewport.maxLatitude,
                maxLongitude: viewport.maxLongitude
            )
        }
        .task(id: SocialMapSelectionLoadID(
            isActive: isActive,
            presentationID: locationSheet.active?.id,
            locationID: locationSheet.active?.location.id
        )) {
            selectedMedia = []
            guard isActive, let presentation = locationSheet.active,
                  let locationID = presentation.location.id else { return }
            await store.loadLocationMedia(locationID: locationID)
            guard !Task.isCancelled,
                  locationSheet.active?.id == presentation.id else { return }
            selectedMedia = layout(
                posts: store.locationPosts,
                kits: store.locationKitPhotos
            )
        }
        .onReceive(locationProvider.$coordinate) { coordinate in
            guard isActive, let coordinate else { return }
            centerOnUserLocation(coordinate)
        }
        .onDisappear {
            locationProvider.stop()
        }
        .sheet(item: $locationSheet.active, onDismiss: {
            selectedMedia = []
            if locationSheet.didDismiss() { return }
            let action = actionAfterLocationSheetDismisses
            actionAfterLocationSheetDismisses = nil
            action?()
        }) { presentation in
            MapLocationMediaSheet(location: presentation.location, media: selectedMedia) { item in
                mediaTile(item)
            }
            .presentationDetents(
                [MapLocationSheetState.collapsedDetent, .large],
                selection: $locationSheet.detent
            )
            .presentationDragIndicator(.visible)
            .presentationContentInteraction(.scrolls)
            .presentationBackgroundInteraction(
                .enabled(upThrough: MapLocationSheetState.collapsedDetent)
            )
            .presentationCornerRadius(28)
            .presentationBackground(.ultraThinMaterial)
        }
        .fullScreenCover(item: $presentedContent, onDismiss: {
            if let profileAfterPostDismissal {
                selectedProfile = profileAfterPostDismissal
                self.profileAfterPostDismissal = nil
            }
        }) { destination in
            switch destination {
            case .post(let post):
                SocialPostPreview(
                    post: post,
                    store: store,
                    close: { presentedContent = nil },
                    openProfile: {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        profileAfterPostDismissal = .init(userID: post.authorID)
                        presentedContent = nil
                    },
                    shoot: {
                        BehaviorAnalytics.shared.prepare(entry: "map"); shoot(post)
                        presentedContent = nil
                    }
                )
            case .kitPhoto(let photo):
                KitPhotoPreview(
                    photo: photo,
                    close: { presentedContent = nil },
                    action: {
                        presentedContent = nil
                        if photo.owned {
                            useKit(listing(for: photo), photo.position)
                        } else {
                            Task { @MainActor in
                                await Task.yield()
                                openStore(.forKit(photo.kitID))
                            }
                        }
                    }
                )
            }
        }
        .sheet(item: $selectedProfile) { destination in
            SocialProfileView(
                store: store,
                showsCommerceDeletionWarning: fcoin.shouldShowCommerceDeletionWarning,
                userID: destination.userID,
                shoot: shoot
            )
        }
    }

    private func select(_ location: LocationSummary) {
        guard actionAfterLocationSheetDismisses == nil else { return }
        locationSheet.select(location)
        selectedMedia = []
    }

    private func activateLocation() {
        hasCenteredOnUserLocation = false
        position = .automatic
        locationProvider.requestAccess()
        if let coordinate = locationProvider.coordinate {
            centerOnUserLocation(coordinate)
        }
    }

    private func centerOnUserLocation(_ coordinate: CLLocationCoordinate2D) {
        guard !hasCenteredOnUserLocation else { return }
        hasCenteredOnUserLocation = true
        let region = MKCoordinateRegion(
            center: coordinate,
            span: .init(latitudeDelta: 0.085, longitudeDelta: 0.085)
        )
        viewport = SocialMapViewport(region: region)
        position = .region(region)
    }

    private func layout(posts: [SocialPost], kits: [KitMapPhoto]) -> [MapLocationMediaItem] {
        var postIndex = 0
        var kitIndex = 0
        var output: [MapLocationMediaItem] = []
        let fullMixedRows = min(kits.count, posts.count / 2)

        for row in 0..<fullMixedRows {
            if row.isMultiple(of: 2) {
                output.append(.kit(kits[kitIndex]))
                kitIndex += 1
                output.append(.post(posts[postIndex]))
                output.append(.post(posts[postIndex + 1]))
            } else {
                output.append(.post(posts[postIndex]))
                output.append(.post(posts[postIndex + 1]))
                output.append(.kit(kits[kitIndex]))
                kitIndex += 1
            }
            postIndex += 2
        }
        output.append(contentsOf: posts.dropFirst(postIndex).map(MapLocationMediaItem.post))
        output.append(contentsOf: kits.dropFirst(kitIndex).map(MapLocationMediaItem.kit))
        return output
    }

    @ViewBuilder
    private func mediaTile(_ media: MapLocationMediaItem) -> some View {
        switch media {
        case .post(let post):
            Button {
                afterLocationSheetDismisses {
                    presentedContent = .post(post)
                }
            } label: {
                SocialMediaGridPostTile(post: post, store: store)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("a11y.location.shoot")
        case .kit(let photo):
            KitMapTile(
                photo: photo,
                onTap: {
                    switch KitCardInteraction.tapAction(owned: photo.owned) {
                    case .buy:
                        afterLocationSheetDismisses {
                            openStore(.forKit(photo.kitID))
                        }
                    case .use:
                        afterLocationSheetDismisses {
                            useKit(listing(for: photo), photo.position)
                        }
                    case .preview:
                        afterLocationSheetDismisses {
                            presentedContent = .kitPhoto(photo)
                        }
                    }
                },
                onLongPress: {
                    afterLocationSheetDismisses {
                        presentedContent = .kitPhoto(photo)
                    }
                }
            )
        }
    }

    private func afterLocationSheetDismisses(
        _ action: @escaping @MainActor () -> Void
    ) {
        actionAfterLocationSheetDismisses = action
        locationSheet.dismiss()
        selectedMedia = []
    }

    private func listing(for photo: KitMapPhoto) -> KitListing {
        if let kit = fcoin.kits.first(where: { $0.id == photo.kitID }) {
            return kit
        }
        return KitListing(
            id: photo.kitID,
            title: photo.title,
            description: nil,
            priceCoins: photo.priceCoins,
            locationNames: photo.locationNames,
            previewURL: photo.previewURL,
            ownedThumbnailURL: photo.ownedThumbnailURL,
            owned: photo.owned
        )
    }
}

private struct MapLocationMediaSheet<MediaContent: View>: View {
    let location: LocationSummary
    let media: [MapLocationMediaItem]
    private let mediaContent: (MapLocationMediaItem) -> MediaContent
    @Environment(\.dismiss) private var dismiss

    init(
        location: LocationSummary,
        media: [MapLocationMediaItem],
        @ViewBuilder mediaContent: @escaping (MapLocationMediaItem) -> MediaContent
    ) {
        self.location = location
        self.media = media
        self.mediaContent = mediaContent
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(location.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline.bold())
                        .frame(width: 40, height: 40)
                        .background(.thinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("a11y.location.close")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()
                .overlay(.white.opacity(0.12))

            ScrollView(.vertical, showsIndicators: false) {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(media) { item in
                        mediaContent(item)
                    }
                }
                .padding(12)
            }
        }
    }

    private var columns: [GridItem] {
        [
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8)
        ]
    }
}

enum KitCardAction: Equatable {
    case buy
    case use
    case preview
}

enum KitCardGesture: Equatable {
    case tap
    case longPress
}

enum KitCardInteraction {
    static let longPressMinimumDuration: TimeInterval = 1.0
    static let maximumDistance: CGFloat = 18

    static func tapAction(owned: Bool) -> KitCardAction {
        owned ? .use : .buy
    }

    static func action(
        for gesture: KitCardGesture,
        owned: Bool
    ) -> KitCardAction {
        switch gesture {
        case .tap:
            return tapAction(owned: owned)
        case .longPress:
            return .preview
        }
    }
}

private struct KitCardGestureModifier: ViewModifier {
    let onTap: () -> Void
    let onLongPress: () -> Void

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .simultaneousGesture(
                LongPressGesture(
                    minimumDuration: KitCardInteraction.longPressMinimumDuration,
                    maximumDistance: KitCardInteraction.maximumDistance
                )
                .exclusively(before: SpatialTapGesture())
                .onEnded { value in
                    switch value {
                    case .first(true):
                        onLongPress()
                    case .second:
                        onTap()
                    default:
                        break
                    }
                }
            )
    }
}

extension View {
    func kitCardGestures(
        onTap: @escaping () -> Void,
        onLongPress: @escaping () -> Void
    ) -> some View {
        modifier(
            KitCardGestureModifier(
                onTap: onTap,
                onLongPress: onLongPress
            )
        )
    }
}

private struct KitMapTile: View {
    let photo: KitMapPhoto
    let onTap: () -> Void
    let onLongPress: () -> Void

    var body: some View {
        AsyncImage(url: photo.displayImageURL) { image in
            image.resizable()
                .scaledToFill()
                .blur(radius: KitPreviewProtection.blurRadius(owned: photo.owned))
        } placeholder: {
            Rectangle().fill(.white.opacity(0.06))
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(
            SocialMediaGridLayout.tileAspectRatio,
            contentMode: .fit
        )
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .kitCardGestures(onTap: onTap, onLongPress: onLongPress)
    }
}

@MainActor
private final class DeviceLocationProvider: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    @Published private(set) var coordinate: CLLocationCoordinate2D?

    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 100
    }

    func requestAccess() {
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            manager.startUpdatingLocation()
        case .denied, .restricted:
            break
        @unknown default:
            break
        }
    }

    func stop() {
        manager.stopUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        requestAccess()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last,
              location.horizontalAccuracy >= 0 else { return }
        coordinate = location.coordinate
        manager.stopUpdatingLocation()
    }
}

private struct KitPhotoPreview: View {
    let photo: KitMapPhoto
    let close: () -> Void
    let action: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
                .onTapGesture(perform: close)

            AsyncImage(url: photo.ownedFullURL ?? photo.displayImageURL) { image in
                image.resizable()
                    .scaledToFit()
                    .blur(radius: KitPreviewProtection.blurRadius(owned: photo.owned))
            } placeholder: {
                ProgressView().tint(.white)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)

            VStack {
                HStack {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.headline.bold())
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("a11y.post.close")
                    Spacer()
                }
                Spacer()
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(photo.title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        Label(photo.locationName, systemImage: "mappin.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button(action: action) {
                        Image(systemName: photo.owned ? "camera.fill" : "bag.fill")
                            .font(.title3.bold())
                            .foregroundStyle(.black)
                            .frame(width: 54, height: 54)
                            .background(Brand.pink, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        photo.owned ? "store.use_kit" : "store.buy_kit"
                    )
                }
                .padding(14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            .padding()
        }
    }
}

private struct KitMapPreviewCard: View {
    let preview: KitMapPreview
    let onPurchase: () -> Void
    let onUse: () -> Void

    var body: some View {
        Button(action: preview.owned ? onUse : onPurchase) {
            VStack(alignment: .leading, spacing: 8) {
                if let url = preview.displayImageURL {
                    AsyncImage(url: url) { image in
                        image.resizable()
                            .scaledToFill()
                            .blur(radius: KitPreviewProtection.blurRadius(owned: preview.owned))
                    } placeholder: {
                        Rectangle().fill(.white.opacity(0.06))
                    }
                    .frame(width: 156, height: 112)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.white.opacity(0.06))
                        .frame(width: 156, height: 112)
                }
                Text(preview.title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if !preview.locationNames.isEmpty {
                    Text(preview.locationNames.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(Brand.muted)
                        .lineLimit(2)
                }
                HStack(spacing: 8) {
                    Label("\(preview.priceCoins)", systemImage: "f.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Brand.pink)
                    Spacer(minLength: 4)
                    Text(preview.owned ? "store.use_kit" : "store.buy_kit")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Brand.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Brand.pink, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
            }
            .padding(10)
            .frame(width: 180, alignment: .leading)
            .modifier(KitGlassSurface())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(preview.owned ? "store.use_kit" : "store.buy_kit")
    }
}

private struct KitMapDetailView: View {
    @ObservedObject var fcoin: FCoinStore
    @Environment(\.dismiss) private var dismiss
    let kit: KitListing
    let onOpenStore: (KitListing) -> Void
    let onUse: (KitListing) -> Void
    @State private var isConfirmingPurchase = false
    @State private var isPurchasing = false

    private var currentKit: KitListing {
        fcoin.kits.first(where: { $0.id == kit.id }) ?? kit
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    if let url = currentKit.displayImageURL {
                        AsyncImage(url: url) { image in
                            image.resizable()
                                .scaledToFill()
                                .blur(radius: KitPreviewProtection.blurRadius(owned: currentKit.owned))
                        } placeholder: {
                            Rectangle().fill(.white.opacity(0.06))
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 330)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    } else {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .fill(.white.opacity(0.06))
                            .frame(maxWidth: .infinity)
                            .frame(height: 330)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text(currentKit.title)
                            .font(.title2.bold())
                            .foregroundStyle(.white)
                        if !currentKit.locationNames.isEmpty {
                            Label {
                                Text(currentKit.locationNames.joined(separator: " · "))
                                    .lineLimit(2)
                            } icon: {
                                Image(systemName: "mappin.and.ellipse")
                            }
                            .font(.subheadline)
                            .foregroundStyle(Brand.muted)
                        }
                        if let description = currentKit.description, !description.isEmpty {
                            Text(description)
                                .font(.subheadline)
                                .foregroundStyle(Brand.muted)
                        }
                        HStack {
                            Label("\(currentKit.priceCoins)", systemImage: "f.circle.fill")
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(Brand.pink)
                            Spacer()
                            actionButton
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .padding(16)
                .padding(.top, 50)
            }

            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.headline.bold())
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .accessibilityLabel("a11y.location.close")
        }
        .alert(
            "store.confirm_purchase_title",
            isPresented: $isConfirmingPurchase,
            presenting: currentKit
        ) { selectedKit in
            Button("store.buy_kit") {
                purchase(selectedKit)
            }
            .disabled(!canPurchase(selectedKit))
            Button("nav.cancel", role: .cancel) { }
        } message: { _ in
            Text("store.confirm_purchase_message")
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        if currentKit.owned {
            Button("store.use_kit") {
                dismiss()
                onUse(currentKit)
            }
            .buttonStyle(.borderedProminent)
            .tint(Brand.pink)
        } else {
            let action = KitPurchasePolicy.action(
                for: currentKit,
                balance: fcoin.balance,
                isCommerceAvailable: fcoin.isAvailable,
                fcoinPurchasePresentationEnabled: fcoin.fcoinPurchasePresentationEnabled,
                kitSpendingEnabled: fcoin.kitSpendingEnabled,
                openRefundDebt: fcoin.openRefundDebt,
                activeKitCommand: fcoin.activeKitCommand,
                isBusy: isPurchasing || fcoin.purchaseState == .purchasing
            )
            Button {
                switch action {
                case .confirm:
                    isConfirmingPurchase = true
                case .openFcoinStore:
                    onOpenStore(currentKit)
                case .unavailable:
                    break
                }
            } label: {
                if isPurchasing {
                    ProgressView().tint(Brand.ink)
                } else {
                    Text("store.buy_kit")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Brand.pink)
            .disabled(action == .unavailable)
            .accessibilityLabel("store.buy_kit")
        }
    }

    private func purchase(_ kit: KitListing) {
        guard !isPurchasing else { return }
        isPurchasing = true
        Task {
            _ = await fcoin.purchaseKit(kit)
            isPurchasing = false
        }
    }

    private func canPurchase(_ kit: KitListing) -> Bool {
        KitPurchasePolicy.action(
            for: kit,
            balance: fcoin.balance,
            isCommerceAvailable: fcoin.isAvailable,
            fcoinPurchasePresentationEnabled: fcoin.fcoinPurchasePresentationEnabled,
            kitSpendingEnabled: fcoin.kitSpendingEnabled,
            openRefundDebt: fcoin.openRefundDebt,
            activeKitCommand: fcoin.activeKitCommand,
            isBusy: isPurchasing || fcoin.purchaseState == .purchasing
        ) == .confirm
    }
}

private struct KitGlassSurface: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: 10) {
                content.glassEffect(.regular, in: .rect(cornerRadius: 18))
            }
        } else {
            content.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }
}

private struct AuthorizedPostImage: View {
    let post: SocialPost
    @ObservedObject var store: SocialStore
    let thumbnail: Bool
    var contentMode: ContentMode = .fill
    var placeholderOpacity: Double = 0.05
    @State private var image: UIImage?
    @State private var isLoading = true
    @State private var retry = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let image {
                let rendered = Image(uiImage: image).resizable()
                if contentMode == .fit { rendered.scaledToFit() }
                else { rendered.scaledToFill() }
            } else {
                ZStack {
                    Color.white.opacity(placeholderOpacity)
                    if isLoading { ProgressView().tint(.white) }
                    else {
                        Button {
                            LoadingFeedback.started()
                            retry += 1
                        } label: { Image(systemName: "arrow.clockwise").frame(width: 44, height: 44) }
                        .accessibilityLabel("a11y.profile.retry_photo")
                    }
                }
            }
        }
        .task(id: "\(post.id)-\(post.templateRevision)-\(thumbnail)-\(retry)") {
            isLoading = true
            let loaded = await store.postImage(for: post, thumbnail: thumbnail)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { image = loaded }
            isLoading = false
            if retry > 0 { LoadingFeedback.finished(success: loaded != nil) }
        }
    }
}

private struct SocialMediaGridPostTile: View {
    let post: SocialPost
    @ObservedObject var store: SocialStore

    var body: some View {
        Color.clear
            .aspectRatio(
                SocialMediaGridLayout.tileAspectRatio,
                contentMode: .fit
            )
            .overlay {
                AuthorizedPostImage(post: post, store: store, thumbnail: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .clipped()
            .overlay(alignment: .bottom) {
                SocialPostMetadataOverlay(post: post, compact: true)
            }
    }
}

private struct SocialPostMetadataOverlay: View {
    let post: SocialPost
    let compact: Bool

    private var location: String? {
        guard let value = post.locationName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    private var caption: String? {
        guard let value = post.caption?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    var body: some View {
        if location != nil || caption != nil {
            VStack(alignment: .leading, spacing: compact ? 2 : 4) {
                if let location {
                    Label(location, systemImage: "mappin.and.ellipse")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                }
                if let caption {
                    Text(caption)
                        .font(compact ? .caption2 : .caption)
                        .lineLimit(compact ? 1 : 2)
                        .multilineTextAlignment(.leading)
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, compact ? 8 : 12)
            .padding(.vertical, compact ? 7 : 10)
            .padding(.trailing, compact ? 34 : 48)
            .background(
                LinearGradient(
                    colors: [.clear, .black.opacity(0.72)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }
}

private struct ProgressiveAuthorizedPostImage: View {
    let post: SocialPost
    @ObservedObject var store: SocialStore
    var contentMode: ContentMode = .fit
    var allowsRetry = true
    @State private var fullImage: UIImage?
    @State private var isLoading = true
    @State private var retry = 0

    var body: some View {
        ZStack {
            AuthorizedPostImage(
                post: post,
                store: store,
                thumbnail: true,
                contentMode: contentMode
            )
            if let fullImage {
                let rendered = Image(uiImage: fullImage).resizable()
                if contentMode == .fit { rendered.scaledToFit() }
                else { rendered.scaledToFill() }
            } else if isLoading {
                ProgressView().tint(.white)
            } else if allowsRetry {
                Button {
                    LoadingFeedback.started()
                    retry += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("a11y.profile.retry_photo")
            }
        }
        .task(id: "\(post.id)-\(post.templateRevision)-\(retry)") {
            fullImage = nil
            isLoading = true
            let loaded = await store.postImage(for: post, thumbnail: false)
            guard !Task.isCancelled else { return }
            fullImage = loaded
            isLoading = false
            if retry > 0 { LoadingFeedback.finished(success: loaded != nil) }
        }
    }
}
