import SwiftUI

struct StoreView: View {
    @ObservedObject var model: FirstgramModel
    let presentation: StorePresentation
    @Environment(\.dismiss) private var dismiss
    @State private var openingKitID: UUID?
    @State private var kitPendingPurchase: KitListing?
    @State private var showCreateKit = false
    @State private var isCreator = false
    @State private var pendingKitID: UUID?
    @State private var didReturnToPendingKit = false
    @State private var presentedCover: KitCoverDestination?

    init(
        model: FirstgramModel,
        presentation: StorePresentation = .standard
    ) {
        self.model = model
        self.presentation = presentation
        _pendingKitID = State(initialValue: presentation.pendingKitID)
    }

    private var store: FCoinStore { model.fcoin }

    private enum ScrollTarget: Hashable {
        case balance
        case fcoin
        case kit(UUID)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        balanceHeader
                            .id(ScrollTarget.balance)
                        if store.fcoinPurchasePresentationEnabled {
                            packSection
                                .id(ScrollTarget.fcoin)
                        }
                        kitSection(proxy: proxy)
                    }
                    .padding(20)
                }
                .background(Brand.ink.ignoresSafeArea())
                .onAppear { scheduleInitialScroll(proxy) }
                .onChange(of: store.balance) { _, _ in
                    returnToPendingKitIfAffordable(proxy)
                }
                .onChange(of: store.purchaseState) { _, _ in
                    returnToPendingKitIfAffordable(proxy)
                }
                .refreshable {
                    await store.refresh()
                    returnToPendingKitIfAffordable(proxy)
                }
                .task {
                    LoadingFeedback.started()
                    await store.refresh()
                    guard !Task.isCancelled else { return }
                    LoadingFeedback.finished(success: store.isAvailable)
                    if let status = try? await model.social.membershipStatus() {
                        isCreator = status.isCreator
                    }
                    scheduleInitialScroll(proxy)
                    returnToPendingKitIfAffordable(proxy)
                }
                .onDisappear {
                    if model.isOpeningReference { model.cancelReferenceLoading() }
                }
                .fullScreenCover(item: $presentedCover) { cover in
                    KitCoverPreview(kit: cover.kit) {
                        presentedCover = nil
                        Task { @MainActor in
                            await Task.yield()
                            handleKitTap(cover.kit, proxy: proxy)
                        }
                    }
                }
            }
            .navigationTitle("store.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("nav.done") { dismiss() }
                }
            }
            .sheet(isPresented: $showCreateKit) {
                KitComposerView(social: model.social)
            }
            .alert(
                "store.confirm_purchase_title",
                isPresented: Binding(
                    get: { kitPendingPurchase != nil },
                    set: { isPresented in
                        if !isPresented { kitPendingPurchase = nil }
                    }
                ),
                presenting: kitPendingPurchase
            ) { kit in
                Button("store.buy_kit") {
                    Task { _ = await store.purchaseKit(kit) }
                }
                .disabled(!canPurchase(kit))
                Button("nav.cancel", role: .cancel) { }
            } message: { _ in
                Text("store.confirm_purchase_message")
            }
        }
    }

    private var balanceHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "f.circle.fill")
                .font(.system(size: 30))
                .foregroundStyle(Brand.pink)
            if store.isAvailable {
                Text("\(store.balance)")
                    .font(.system(size: 30, weight: .black))
                    .foregroundStyle(.white)
            } else {
                Text("store.unavailable")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Brand.muted)
            }
            Text("store.fcoin")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Brand.muted)
            Spacer()
            if store.isLoading {
                ProgressView().tint(Brand.pink)
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private var packSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("store.buy_fcoin")
                .font(.title3.bold())
                .foregroundStyle(.white)
            if store.packs.isEmpty {
                Text(
                    store.isAvailable
                        ? String(localized: "store.no_packs")
                        : String(localized: "store.unavailable")
                )
                    .font(.subheadline)
                    .foregroundStyle(Brand.muted)
            } else {
                ForEach(store.packs) { pack in
                    Button {
                        Task { await store.purchase(pack: pack) }
                    } label: {
                        HStack {
                            Image(systemName: "f.circle.fill")
                                .foregroundStyle(Brand.pink)
                            Text(
                                String.localizedStringWithFormat(
                                    String(localized: "store.pack_amount"),
                                    Int64(pack.coinAmount)
                                )
                            )
                                .font(.headline)
                                .foregroundStyle(.white)
                            Spacer()
                            Text(pack.localizedPrice)
                                .font(.headline)
                                .foregroundStyle(Brand.pink)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .contentShape(Rectangle())
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .disabled(!store.isAvailable || store.purchaseState == .purchasing)
                }
            }
            if let purchaseMessageKey {
                Text(purchaseMessageKey)
                    .font(.footnote)
                    .foregroundStyle(Brand.muted)
            }
        }
    }

    private func kitSection(proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("store.kits")
                .font(.title3.bold())
                .foregroundStyle(.white)

            if isCreator {
                Button {
                    showCreateKit = true
                } label: {
                    HStack {
                        Image(systemName: "plus.circle.fill")
                            .foregroundStyle(Brand.pink)
                        Text("store.create_kit")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(Brand.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .contentShape(Rectangle())
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }

            Text("store.buy_kits")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Brand.muted)
                .padding(.top, 4)
            if store.kits.isEmpty {
                Text(store.isAvailable ? "store.no_kits" : "store.unavailable")
                    .font(.subheadline)
                    .foregroundStyle(Brand.muted)
            } else {
                ForEach(store.kits) { kit in
                    kitRow(kit, proxy: proxy)
                }
            }
        }
    }

    private func kitRow(_ kit: KitListing, proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let imageURL = kit.displayImageURL {
                KitRemoteImage(url: imageURL, contentMode: .fill)
                .frame(height: 160)
                .frame(maxWidth: .infinity)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 14))
            } else {
                RoundedRectangle(cornerRadius: 14)
                    .fill(.white.opacity(0.06))
                    .frame(height: 160)
            }
            Text(kit.title)
                .font(.headline)
                .foregroundStyle(.white)
            if !kit.locationNames.isEmpty {
                Label {
                    Text(kit.locationNames.joined(separator: " · "))
                        .lineLimit(2)
                } icon: {
                    Image(systemName: "mappin.and.ellipse")
                }
                .font(.caption)
                .foregroundStyle(Brand.muted)
            }
            if let description = kit.description, !description.isEmpty {
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(Brand.muted)
            }
            ratingRow(kit)
            HStack {
                Label("\(kit.priceCoins)", systemImage: "f.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Brand.pink)
                Spacer()
                kitActionLabel(kit)
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .kitCardGestures(
            onTap: { handleKitTap(kit, proxy: proxy) },
            onLongPress: { presentedCover = KitCoverDestination(kit: kit) }
        )
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(kit.owned ? "store.use_kit" : "store.buy_kit")
        .id(ScrollTarget.kit(kit.id))
    }

    private func ratingRow(_ kit: KitListing) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "star.fill")
                .foregroundStyle(Brand.pink)
            Text(String(format: "%.1f", kit.averageRating ?? 0))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
            Text("(\(kit.ratingCount))")
                .font(.caption)
                .foregroundStyle(Brand.muted)
            Spacer(minLength: 8)
            if kit.owned {
                HStack(spacing: 6) {
                    ForEach(1...5, id: \.self) { value in
                        Button {
                            Task { _ = await store.rateKit(kit, rating: value) }
                        } label: {
                            Image(
                                systemName: value <= (kit.viewerRating ?? 0)
                                    ? "star.fill"
                                    : "star"
                            )
                            .font(.title3)
                            .foregroundStyle(Brand.pink)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("\(value)"))
                    }
                }
                .disabled(store.ratingKitIDs.contains(kit.id))
            }
        }
    }

    private func openKit(_ kit: KitListing) {
        guard openingKitID == nil else { return }
        openingKitID = kit.id
        Task {
            let opened = await model.useKit(kit)
            openingKitID = nil
            if opened { dismiss() }
        }
    }

    @ViewBuilder
    private func kitActionLabel(_ kit: KitListing) -> some View {
        if kit.owned {
            Group {
                if openingKitID == kit.id {
                    ProgressView().tint(Brand.ink)
                } else {
                    Text("store.use_kit")
                        .font(.headline)
                        .foregroundStyle(Brand.ink)
                }
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 40)
            .background(Brand.pink, in: RoundedRectangle(cornerRadius: 10))
        } else {
            let action = purchaseAction(for: kit)
            Text("store.buy_kit")
                .font(.headline)
                .foregroundStyle(Brand.ink)
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .background(Brand.pink, in: RoundedRectangle(cornerRadius: 11))
                .opacity(action == .unavailable ? 0.45 : 1)
        }
    }

    private func canPurchase(_ kit: KitListing) -> Bool {
        purchaseAction(for: kit) == .confirm
    }

    private func purchaseAction(for kit: KitListing) -> KitPurchaseAction {
        KitPurchasePolicy.action(
            for: kit,
            balance: store.balance,
            isCommerceAvailable: store.isAvailable,
            fcoinPurchasePresentationEnabled: store.fcoinPurchasePresentationEnabled,
            kitSpendingEnabled: store.kitSpendingEnabled,
            openRefundDebt: store.openRefundDebt,
            activeKitCommand: store.activeKitCommand,
            isBusy: store.purchaseState == .purchasing || openingKitID != nil
        )
    }

    private func handleKitTap(_ kit: KitListing, proxy: ScrollViewProxy) {
        guard !kit.owned else {
            openKit(kit)
            return
        }
        switch purchaseAction(for: kit) {
        case .confirm:
            kitPendingPurchase = kit
        case .openFcoinStore:
            focusFcoin(for: kit, proxy: proxy)
        case .unavailable:
            break
        }
    }

    private func focusFcoin(for kit: KitListing, proxy: ScrollViewProxy) {
        pendingKitID = kit.id
        didReturnToPendingKit = false
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(ScrollTarget.fcoin, anchor: .top)
        }
    }

    private func scheduleInitialScroll(_ proxy: ScrollViewProxy) {
        guard presentation.focus == .fcoin else { return }
        Task { @MainActor in
            await Task.yield()
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(ScrollTarget.fcoin, anchor: .top)
            }
        }
    }

    private func returnToPendingKitIfAffordable(_ proxy: ScrollViewProxy) {
        guard !didReturnToPendingKit,
              store.purchaseState == .purchased,
              let pendingKitID,
              let kit = store.kits.first(where: { $0.id == pendingKitID }),
              store.balance >= kit.priceCoins else { return }
        didReturnToPendingKit = true
        Task { @MainActor in
            await Task.yield()
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(ScrollTarget.kit(pendingKitID), anchor: .center)
            }
        }
    }

    private var purchaseMessageKey: LocalizedStringKey? {
        switch store.purchaseState {
        case .cancelled:
            return "store.purchase_cancelled"
        case .pending:
            return "store.purchase_pending"
        case .failed:
            return "store.purchase_failed"
        default:
            if store.openRefundDebt > 0 {
                return "store.refund_debt"
            }
            if store.activeKitCommand != nil {
                return "store.kit_purchase_pending"
            }
            return nil
        }
    }
}

private struct KitCoverDestination: Identifiable {
    let kit: KitListing

    var id: UUID { kit.id }
}

private struct KitCoverPreview: View {
    let kit: KitListing
    let action: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            if let url = kit.displayImageURL {
                KitRemoteImage(url: url, contentMode: .fit, givesFeedback: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(20)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 54))
                    .foregroundStyle(.white.opacity(0.35))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            VStack {
                HStack {
                    Button { dismiss() } label: {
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
                    Text(kit.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button(action: action) {
                        Image(systemName: kit.owned ? "camera.fill" : "bag.fill")
                            .font(.title3.bold())
                            .foregroundStyle(.black)
                            .frame(width: 54, height: 54)
                            .background(Brand.pink, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(kit.owned ? "store.use_kit" : "store.buy_kit")
                }
                .padding(14)
                .background(
                    .ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
            }
            .padding()
        }
    }
}

private struct KitRemoteImage: View {
    let url: URL
    let contentMode: ContentMode
    var givesFeedback = false
    @State private var image: UIImage?
    @State private var isLoading = true
    @State private var retry = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.white.opacity(0.06)
            if let image {
                if contentMode == .fit { Image(uiImage: image).resizable().scaledToFit() }
                else { Image(uiImage: image).resizable().scaledToFill() }
            } else if isLoading {
                ProgressView().tint(Brand.pink)
            } else {
                Button { retry += 1 } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                }
                .accessibilityLabel("a11y.profile.retry_photo")
                .tint(Brand.pink)
            }
        }
        .task(id: "\(url.absoluteString)-\(retry)") {
            if givesFeedback || retry > 0 { LoadingFeedback.started() }
            isLoading = true
            image = nil
            let loaded = try? await BoundedRemoteMediaLoader().loadImage(from: url)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { image = loaded }
            isLoading = false
            if givesFeedback || retry > 0 { LoadingFeedback.finished(success: loaded != nil) }
        }
    }
}
