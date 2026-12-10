import SwiftUI

struct KitReferenceSwitcherView: View {
    let store: ReferenceStore
    let items: [KitReferenceSwitcherItem]
    let selectedID: String
    let isLoading: Bool
    let canRetry: Bool
    let onRetry: () -> Void
    let onSelect: (KitReferenceSwitcherItem) -> Void
    let onClose: () -> Void
    @State private var peekedItem: KitReferenceSwitcherItem?
    @State private var recentlyPeekedID: String?
    @State private var peekTask: Task<Void, Never>?

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(peekedItem == nil ? 0.35 : 0.94)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            if let peekedItem {
                peekView(peekedItem)
            } else {
                VStack(spacing: 14) {
                Capsule()
                    .fill(.white.opacity(0.35))
                    .frame(width: 40, height: 5)
                    .padding(.top, 10)

                if isLoading { ProgressView().tint(Brand.pink) }
                if canRetry && !isLoading {
                    Button(action: onRetry) { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("a11y.profile.retry_photo")
                        .tint(Brand.pink)
                }
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(items, id: \.id) { item in
                        tile(item)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 18)
                }
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.bottom, 24)
            }
        }
    }

    @ViewBuilder
    private func tile(_ item: KitReferenceSwitcherItem) -> some View {
        let isSelected = item.id == selectedID
        Color.clear
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .overlay {
                    ReferenceSwitcherImage(store: store, item: item.item, fills: true)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(isSelected ? Brand.pink : Color.clear, lineWidth: 3)
                }
                .overlay(alignment: .bottomLeading) {
                    if let locationName = item.locationName,
                       !locationName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Label {
                            Text(locationName)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        } icon: {
                            Image(systemName: "mappin.circle.fill")
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            LinearGradient(
                                colors: [.clear, .black.opacity(0.78)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture {
                    guard recentlyPeekedID != item.id else { return }
                    onSelect(item)
                }
                .onLongPressGesture(
                    minimumDuration: 0.4,
                    maximumDistance: 18,
                    perform: {},
                    onPressingChanged: { pressing in
                        if pressing {
                            peekTask?.cancel()
                            peekTask = Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 400_000_000)
                                guard !Task.isCancelled else { return }
                                peekedItem = item
                            }
                        } else {
                            peekTask?.cancel()
                            if peekedItem?.id == item.id {
                                recentlyPeekedID = item.id
                                peekedItem = nil
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 80_000_000)
                                    if recentlyPeekedID == item.id {
                                        recentlyPeekedID = nil
                                    }
                                }
                            }
                        }
                    }
                )
    }

    @ViewBuilder
    private func peekView(_ item: KitReferenceSwitcherItem) -> some View {
        VStack(spacing: 16) {
            ReferenceSwitcherImage(store: store, item: item.item, fills: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let locationName = item.locationName,
               !locationName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Label {
                    Text(locationName)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                } icon: {
                    Image(systemName: "mappin.circle.fill")
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { peekedItem = nil }
    }
}

private struct ReferenceSwitcherImage: View {
    let store: ReferenceStore
    let item: ReferenceItem
    let fills: Bool
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image {
                if fills { Image(uiImage: image).resizable().scaledToFill() }
                else { Image(uiImage: image).resizable().scaledToFit() }
            } else { Color.white.opacity(0.08) }
        }
        .task(id: item.id) {
            if fills {
                let loaded = await store.loadThumbnail(for: item)
                if !Task.isCancelled { image = loaded }
            } else if case .image(let loaded, _) = await store.loadImage(for: item), !Task.isCancelled { image = loaded }
        }
    }
}
