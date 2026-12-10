import UIKit
import PhotosUI

@MainActor
final class ReferencePickerViewController: CameraOverlayViewController, PHPickerViewControllerDelegate {
    private enum Tab: Int, CaseIterable {
        case library, hit, saved

        var symbolName: String {
            switch self {
            case .library: return "photo.on.rectangle.angled"
            case .hit: return "flame.fill"
            case .saved: return "bookmark.fill"
            }
        }

        var accessibilityName: String {
            switch self {
            case .library: return String(localized: "reference.library")
            case .hit: return String(localized: "reference.popular")
            case .saved: return String(localized: "reference.saved")
            }
        }
    }

    private let store: ReferenceStore
    private let canShare: Bool
    private let onSharePhoto: ((CapturedPostPhoto) -> Void)?
    private let glassCard = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let iconStack = UIStackView()
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private var tabButtons: [UIButton] = []
    private var selectionTask: Task<Void, Never>?
    private var importTask: Task<Void, Never>?
    private var needsThumbnailReload = false
    private var thumbnailTasks: [Task<Void, Never>] = []
    private let selectionSpinner = UIActivityIndicatorView(style: .large)
    private var selectedTab: Tab = .hit

    init(
        store: ReferenceStore,
        opensLibrary: Bool = false,
        canShare: Bool = false,
        onSharePhoto: ((CapturedPostPhoto) -> Void)? = nil
    ) {
        self.store = store
        self.canShare = canShare
        self.onSharePhoto = onSharePhoto
        selectedTab = opensLibrary ? .library : .hit
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.16)
        selectionSpinner.color = CameraRenderView.brandPink
        selectionSpinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(selectionSpinner)
        NSLayoutConstraint.activate([
            selectionSpinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            selectionSpinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(referenceStoreChanged),
            name: .firstgramReferenceChanged,
            object: store
        )

        let dismissArea = UIButton(type: .custom)
        dismissArea.translatesAutoresizingMaskIntoConstraints = false
        dismissArea.accessibilityLabel = String(localized: "reference.close_picker")
        dismissArea.addTarget(self, action: #selector(close), for: .touchUpInside)
        view.addSubview(dismissArea)

        glassCard.translatesAutoresizingMaskIntoConstraints = false
        glassCard.clipsToBounds = true
        glassCard.layer.cornerRadius = 30
        glassCard.layer.cornerCurve = .continuous
        glassCard.layer.borderWidth = 1
        glassCard.layer.borderColor = UIColor.white.withAlphaComponent(0.24).cgColor
        glassCard.layer.shadowColor = UIColor.black.cgColor
        glassCard.layer.shadowOpacity = 0.48
        glassCard.layer.shadowRadius = 30
        glassCard.layer.shadowOffset = CGSize(width: 0, height: 18)
        view.addSubview(glassCard)

        let glassTint = UIView()
        glassTint.translatesAutoresizingMaskIntoConstraints = false
        glassTint.backgroundColor = UIColor.white.withAlphaComponent(0.055)
        glassTint.isUserInteractionEnabled = false
        glassCard.contentView.addSubview(glassTint)

        iconStack.translatesAutoresizingMaskIntoConstraints = false
        iconStack.axis = .horizontal
        iconStack.distribution = .fillEqually
        iconStack.spacing = 10
        glassCard.contentView.addSubview(iconStack)
        configureTabButtons()

        let divider = UIView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        glassCard.contentView.addSubview(divider)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: 18, right: 0)
        glassCard.contentView.addSubview(scrollView)

        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.axis = .vertical
        contentStack.spacing = 14
        scrollView.addSubview(contentStack)

        NSLayoutConstraint.activate([
            dismissArea.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dismissArea.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dismissArea.topAnchor.constraint(equalTo: view.topAnchor),
            dismissArea.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            glassCard.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            glassCard.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            glassCard.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -100),
            glassCard.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: 0.68),
            glassCard.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor, constant: 18),

            glassTint.leadingAnchor.constraint(equalTo: glassCard.contentView.leadingAnchor),
            glassTint.trailingAnchor.constraint(equalTo: glassCard.contentView.trailingAnchor),
            glassTint.topAnchor.constraint(equalTo: glassCard.contentView.topAnchor),
            glassTint.bottomAnchor.constraint(equalTo: glassCard.contentView.bottomAnchor),

            iconStack.leadingAnchor.constraint(equalTo: glassCard.contentView.leadingAnchor, constant: 20),
            iconStack.trailingAnchor.constraint(equalTo: glassCard.contentView.trailingAnchor, constant: -20),
            iconStack.topAnchor.constraint(equalTo: glassCard.contentView.topAnchor, constant: 14),
            iconStack.heightAnchor.constraint(equalToConstant: 48),

            divider.leadingAnchor.constraint(equalTo: glassCard.contentView.leadingAnchor, constant: 20),
            divider.trailingAnchor.constraint(equalTo: glassCard.contentView.trailingAnchor, constant: -20),
            divider.topAnchor.constraint(equalTo: iconStack.bottomAnchor, constant: 12),
            divider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.leadingAnchor.constraint(equalTo: glassCard.contentView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: glassCard.contentView.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 12),
            scrollView.bottomAnchor.constraint(equalTo: glassCard.contentView.bottomAnchor),

            contentStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 18),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -18),
            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            contentStack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -36)
        ])

        renderSelectedTab()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if needsThumbnailReload {
            needsThumbnailReload = false
            renderSelectedTab()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        glassCard.transform = CGAffineTransform(translationX: -18, y: 28).scaledBy(x: 0.96, y: 0.96)
        glassCard.alpha = 0
        UIView.animate(withDuration: 0.32, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0.4) {
            self.glassCard.transform = .identity
            self.glassCard.alpha = 1
        }
    }

    private func configureTabButtons() {
        tabButtons = Tab.allCases.map { tab in
            let button = UIButton(type: .system)
            button.tag = tab.rawValue
            button.tintColor = .white.withAlphaComponent(0.62)
            button.setImage(UIImage(systemName: tab.symbolName), for: .normal)
            button.accessibilityLabel = tab.accessibilityName
            if tab == .hit { button.accessibilityIdentifier = CameraSpotlightTarget.popularTab }
            button.layer.cornerRadius = 16
            button.layer.cornerCurve = .continuous
            button.addTarget(self, action: #selector(tabTapped(_:)), for: .touchUpInside)
            iconStack.addArrangedSubview(button)
            return button
        }
    }

    private func renderSelectedTab() {
        thumbnailTasks.forEach { $0.cancel() }
        thumbnailTasks.removeAll()
        contentStack.arrangedSubviews.forEach {
            contentStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        tabButtons.forEach { button in
            let isSelected = button.tag == selectedTab.rawValue
            button.tintColor = isSelected ? UIColor.black : UIColor.white.withAlphaComponent(0.62)
            button.backgroundColor = isSelected ? CameraRenderView.brandPink : UIColor.white.withAlphaComponent(0.045)
            button.accessibilityValue = isSelected
                ? String(localized: "reference.selected")
                : nil
        }

        switch selectedTab {
        case .library: renderLibrary()
        case .hit: renderHit()
        case .saved: renderSaved()
        }
        addClearReferenceButton()
        scrollView.setContentOffset(.zero, animated: false)
    }

    private func renderLibrary() {
        addSectionHeader(title: String(localized: "reference.library"))

        var configuration = UIButton.Configuration.filled()
        configuration.title = String(localized: "reference.choose_photos")
        configuration.image = UIImage(systemName: "plus")
        configuration.imagePadding = 8
        configuration.baseForegroundColor = .black
        configuration.baseBackgroundColor = CameraRenderView.brandGreen
        configuration.cornerStyle = .capsule
        let importButton = UIButton(configuration: configuration)
        importButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
        importButton.addTarget(self, action: #selector(presentPhotosPicker), for: .touchUpInside)
        importButton.accessibilityIdentifier = CameraSpotlightTarget.choosePhotos
        contentStack.addArrangedSubview(importButton)

        if !store.libraryItems.isEmpty {
            contentStack.addArrangedSubview(grid(for: store.libraryItems, style: .regular))
        }
    }

    private func renderHit() {
        addSectionHeader(title: String(localized: "reference.popular"))
        contentStack.addArrangedSubview(
            sectionLabel(String(localized: "reference.templates"))
        )
        contentStack.addArrangedSubview(templateCarousel(items: store.hitTemplateItems))
        contentStack.addArrangedSubview(
            sectionLabel(String(localized: "reference.next_shot"))
        )
        contentStack.addArrangedSubview(grid(for: store.hitFeedItems, style: .feed))
    }

    private func renderSaved() {
        addSectionHeader(title: String(localized: "reference.saved"))
        if store.savedItems.isEmpty {
            contentStack.addArrangedSubview(
                emptyView(
                    symbol: "bookmark",
                    text: String(localized: "reference.saved_empty")
                )
            )
        } else {
            contentStack.addArrangedSubview(grid(for: store.savedItems, style: .regular))
        }
    }

    private func addSectionHeader(title: String) {
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 27, weight: .black)
        contentStack.addArrangedSubview(titleLabel)
    }

    private func sectionLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text.uppercased()
        label.textColor = CameraRenderView.brandPink
        label.font = .systemFont(ofSize: 11, weight: .heavy)
        return label
    }

    private func templateCarousel(items: [ReferenceItem]) -> UIView {
        let horizontal = UIScrollView()
        horizontal.showsHorizontalScrollIndicator = false
        horizontal.heightAnchor.constraint(equalToConstant: 184).isActive = true
        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 10
        horizontal.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: horizontal.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: horizontal.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: horizontal.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: horizontal.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: horizontal.frameLayoutGuide.heightAnchor)
        ])
        items.enumerated().forEach { index, item in
            let card = referenceCard(for: item, height: 184, showsTitle: false)
            card.widthAnchor.constraint(equalToConstant: 132).isActive = true
            if index == 0 { card.accessibilityIdentifier = CameraSpotlightTarget.firstTemplate }
            stack.addArrangedSubview(card)
        }
        return horizontal
    }

    private enum GridStyle { case regular, feed }

    private func grid(for items: [ReferenceItem], style: GridStyle) -> UIView {
        if style == .feed {
            return masonryGrid(for: items)
        }
        let rowStack = UIStackView()
        rowStack.axis = .vertical
        rowStack.spacing = 10
        for start in stride(from: 0, to: items.count, by: 2) {
            let row = UIStackView()
            row.axis = .horizontal
            row.distribution = .fillEqually
            row.spacing = 10
            let rowItems = Array(items[start..<min(start + 2, items.count)])
            for item in rowItems {
                row.addArrangedSubview(referenceCard(for: item, height: 178, showsTitle: false))
            }
            if rowItems.count == 1 {
                let spacer = UIView()
                spacer.isUserInteractionEnabled = false
                row.addArrangedSubview(spacer)
            }
            rowStack.addArrangedSubview(row)
        }
        return rowStack
    }

    private func masonryGrid(for items: [ReferenceItem]) -> UIView {
        let columns = [UIStackView(), UIStackView()]
        columns.forEach {
            $0.axis = .vertical
            $0.spacing = 10
        }
        var columnHeights: [CGFloat] = [0, 0]
        for (index, item) in items.enumerated() {
            let height: CGFloat = index.isMultiple(of: 3) ? 218 : 178
            let column = columnHeights[0] <= columnHeights[1] ? 0 : 1
            columns[column].addArrangedSubview(
                referenceCard(for: item, height: height, showsTitle: false)
            )
            columnHeights[column] += height + (columnHeights[column] == 0 ? 0 : 10)
        }

        let grid = UIStackView(arrangedSubviews: columns)
        grid.axis = .horizontal
        grid.alignment = .top
        grid.distribution = .fillEqually
        grid.spacing = 10
        grid.heightAnchor.constraint(equalToConstant: columnHeights.max() ?? 0).isActive = true
        return grid
    }

    private func referenceCard(for item: ReferenceItem, height: CGFloat, showsTitle: Bool) -> UIView {
        let container = UIView()
        container.heightAnchor.constraint(equalToConstant: height).isActive = true
        container.backgroundColor = UIColor.white.withAlphaComponent(0.06)
        container.layer.cornerRadius = 18
        container.layer.cornerCurve = .continuous
        container.clipsToBounds = true
        container.layer.borderWidth = store.selected?.id == item.id ? 2 : 0
        container.layer.borderColor = CameraRenderView.brandGreen.cgColor

        let choose = UIButton(type: .custom)
        choose.translatesAutoresizingMaskIntoConstraints = false
        choose.accessibilityLabel = String(localized: "reference.use")
        choose.addAction(UIAction { [weak self] _ in self?.open(item) }, for: .touchUpInside)
        container.addSubview(choose)

        let imageView = UIImageView(image: store.image(for: item))
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        choose.addSubview(imageView)

        let shade = UIView()
        shade.translatesAutoresizingMaskIntoConstraints = false
        shade.isUserInteractionEnabled = false
        shade.backgroundColor = UIColor.black.withAlphaComponent(showsTitle ? 0.16 : 0)
        choose.addSubview(shade)

        NSLayoutConstraint.activate([
            choose.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            choose.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            choose.topAnchor.constraint(equalTo: container.topAnchor),
            choose.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: choose.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: choose.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: choose.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: choose.bottomAnchor),
            shade.leadingAnchor.constraint(equalTo: choose.leadingAnchor),
            shade.trailingAnchor.constraint(equalTo: choose.trailingAnchor),
            shade.bottomAnchor.constraint(equalTo: choose.bottomAnchor),
            shade.heightAnchor.constraint(equalToConstant: showsTitle ? 55 : 0)
        ])

        if showsTitle {
            let title = UILabel()
            title.translatesAutoresizingMaskIntoConstraints = false
            title.text = item.displayName
            title.textColor = .white
            title.font = .systemFont(ofSize: 12, weight: .bold)
            title.numberOfLines = 2
            container.addSubview(title)
            NSLayoutConstraint.activate([
                title.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
                title.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -38),
                title.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -9)
            ])
        }

        if imageView.image == nil {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.color = .white
            spinner.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            ])
            spinner.startAnimating()
            thumbnailTasks.append(Task { @MainActor [weak self, weak imageView, weak spinner] in
                guard let self else { return }
                let image = await self.store.loadThumbnail(for: item)
                guard !Task.isCancelled else { return }
                spinner?.stopAnimating()
                imageView?.image = image
            })
        }

        let save = UIButton(type: .system)
        save.translatesAutoresizingMaskIntoConstraints = false
        save.tintColor = item.isSaved || store.savedItems.contains(where: { $0.id == "saved-\(item.id)" }) ? CameraRenderView.brandPink : .white
        save.backgroundColor = UIColor.black.withAlphaComponent(0.48)
        save.layer.cornerRadius = 15
        save.setImage(UIImage(systemName: "bookmark.fill"), for: .normal)
        save.accessibilityLabel = String(localized: "reference.save")
        save.addAction(UIAction { [weak self] _ in
            self?.store.toggleSaved(item)
        }, for: .touchUpInside)
        container.addSubview(save)
        NSLayoutConstraint.activate([
            save.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            save.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
            save.widthAnchor.constraint(equalToConstant: 30),
            save.heightAnchor.constraint(equalTo: save.widthAnchor)
        ])
        return container
    }

    private func emptyView(symbol: String, text: String) -> UIView {
        let image = UIImageView(image: UIImage(systemName: symbol))
        image.tintColor = CameraRenderView.brandGreen
        image.contentMode = .scaleAspectFit
        image.heightAnchor.constraint(equalToConstant: 38).isActive = true
        let label = UILabel()
        label.text = text
        label.textColor = .white.withAlphaComponent(0.58)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textAlignment = .center
        label.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [image, label])
        stack.axis = .vertical
        stack.spacing = 12
        stack.layoutMargins = UIEdgeInsets(top: 28, left: 16, bottom: 28, right: 16)
        stack.isLayoutMarginsRelativeArrangement = true
        return stack
    }

    private func addClearReferenceButton() {
        guard store.selected != nil else { return }
        let button = UIButton(type: .system)
        button.setTitle("Remove current reference", for: .normal)
        button.setTitleColor(.white.withAlphaComponent(0.55), for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        button.heightAnchor.constraint(equalToConstant: 42).isActive = true
        button.addTarget(self, action: #selector(clearReference), for: .touchUpInside)
        contentStack.addArrangedSubview(button)
    }

    private func choose(_ item: ReferenceItem) {
        guard selectionTask == nil else { return }
        LoadingFeedback.started()
        view.bringSubviewToFront(selectionSpinner)
        selectionSpinner.startAnimating()
        selectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { selectionSpinner.stopAnimating(); selectionTask = nil }
            let result = await store.loadImage(for: item, cacheForSelection: true)
            guard !Task.isCancelled else { return }
            switch result {
            case .image:
                BehaviorAnalytics.shared.prepare(entry: item.source == .saved ? "saved" : (item.source == .local ? "photo_library" : "home_template"))
                let canSelect = await store.selectIfAvailable(item)
                guard !Task.isCancelled else { return }
                if canSelect {
                    LoadingFeedback.finished(success: true)
                    dismiss(animated: true)
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    renderSelectedTab()
                }
            case .unavailable:
                store.delete(item)
                renderSelectedTab()
            case .failed:
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    private func open(_ item: ReferenceItem) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard case .image = await store.loadImage(for: item, cacheForSelection: true), !Task.isCancelled else { return }
            openLoaded(item)
        }
    }

    private func openLoaded(_ item: ReferenceItem) {
        if let brand = item.brandTemplate, let image = store.image(for: item) {
            let preview = BrandReferenceActionsViewController(image: image, template: brand,
                reference: { [weak self] in
                    guard let self else { return }
                    self.dismiss(animated: false) { self.choose(item) }
                }, save: { [weak self] in self?.store.toggleSaved(item) })
            present(preview, animated: true)
            return
        }
        guard selectedTab == .library,
              let image = store.image(for: item) else {
            choose(item)
            return
        }
        let controller = LibraryPhotoActionViewController(
            image: image,
            canShare: canShare,
            onShare: { [weak self] in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    guard let self, let original = await self.store.originalImage(for: item), !Task.isCancelled else { return }
                    self.dismiss(animated: true) { [onSharePhoto] in
                        onSharePhoto?(CapturedPostPhoto(image: original, photoAssetLocalIdentifier: item.photoAssetLocalIdentifier))
                    }
                }
            },
            onReference: { [weak self] in
                guard let self else { return }
                BehaviorAnalytics.shared.prepare(entry: "photo_library")
                self.store.select(item)
                self.dismiss(animated: true)
            },
            onDelete: { [weak self] in
                guard let self else { return }
                self.store.delete(item)
                self.renderSelectedTab()
            }
        )
        present(controller, animated: true)
    }

    @objc private func tabTapped(_ sender: UIButton) {
        guard let tab = Tab(rawValue: sender.tag), tab != selectedTab else { return }
        selectedTab = tab
        renderSelectedTab()
    }

    @objc private func presentPhotosPicker() {
        importTask?.cancel()
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    nonisolated func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        Task { @MainActor in picker.dismiss(animated: true) }
        guard let result = results.first else { return }
        let assetIdentifier = result.assetIdentifier
        let provider = result.itemProvider
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.importTask?.cancel()
            self.importTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let generation = self.store.loadingGeneration
                let image: UIImage? = await withCheckedContinuation { continuation in
                    provider.loadFileRepresentation(forTypeIdentifier: "public.image") { url, _ in
                        // The provider owns this temporary file until this callback returns.
                        if let preview = url.flatMap({ ReferencePreview.file($0) }) {
                            continuation.resume(returning: preview)
                        } else if provider.canLoadObject(ofClass: UIImage.self) {
                            provider.loadObject(ofClass: UIImage.self) { object, _ in
                                continuation.resume(returning: (object as? UIImage).map { ReferencePreview.raster($0) })
                            }
                        } else { continuation.resume(returning: nil) }
                    }
                }
                guard let image, generation == self.store.loadingGeneration, !Task.isCancelled,
                      let item = try? await self.store.makeInMemoryReference(image, photoAssetLocalIdentifier: assetIdentifier, originalSource: {
                          await withCheckedContinuation { continuation in
                              provider.loadFileRepresentation(forTypeIdentifier: "public.image") { url, _ in
                                  if let original = url.flatMap({ try? Data(contentsOf: $0) }).flatMap({ UIImage(data: $0) }) {
                                      continuation.resume(returning: original)
                                  } else if provider.canLoadObject(ofClass: UIImage.self) {
                                      provider.loadObject(ofClass: UIImage.self) { object, _ in continuation.resume(returning: object as? UIImage) }
                                  } else { continuation.resume(returning: nil) }
                              }
                          }
                      }),
                      generation == self.store.loadingGeneration else { return }
                self.store.select(item)
                self.dismiss(animated: true)
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        selectionTask?.cancel()
        if isBeingDismissed { importTask?.cancel() }
        needsThumbnailReload = true
        thumbnailTasks.forEach { $0.cancel() }
        thumbnailTasks.removeAll()
        selectionSpinner.stopAnimating()
    }

    @objc private func close() { importTask?.cancel(); dismiss(animated: true) }
    @objc private func clearReference() { store.select(nil); dismiss(animated: true) }
    @objc private func referenceStoreChanged() { renderSelectedTab() }
}

@MainActor
final class LibraryPhotoActionViewController: CameraOverlayViewController {
    private let image: UIImage
    private let canShare: Bool
    private let onShare: () -> Void
    private let onReference: () -> Void
    private let onDelete: (() -> Void)?

    init(
        image: UIImage,
        canShare: Bool,
        onShare: @escaping () -> Void,
        onReference: @escaping () -> Void,
        onDelete: (() -> Void)? = nil
    ) {
        self.image = image
        self.canShare = canShare
        self.onShare = onShare
        self.onReference = onReference
        self.onDelete = onDelete
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.94)

        let imageView = UIImageView(image: image)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        view.addSubview(imageView)

        let share = actionButton(
            image: UIImage(systemName: "square.and.arrow.up"),
            accessibilityLabel: "Share",
            color: CameraRenderView.brandGreen
        )
        share.isEnabled = canShare
        share.alpha = canShare ? 1 : 0.42
        share.addTarget(self, action: #selector(sharePhoto), for: .touchUpInside)

        let reference = actionButton(
            image: referenceActionIcon(),
            accessibilityLabel: "Use as Reference",
            color: CameraRenderView.brandPink
        )
        reference.addTarget(self, action: #selector(useAsReference), for: .touchUpInside)

        var actionButtons = [reference, share]
        if onDelete != nil {
            let delete = actionButton(
                image: UIImage(systemName: "trash"),
                accessibilityLabel: "Delete Photo",
                color: .systemRed
            )
            delete.addTarget(self, action: #selector(deletePhoto), for: .touchUpInside)
            actionButtons.append(delete)
        }

        let actions = UIStackView(arrangedSubviews: actionButtons)
        actions.translatesAutoresizingMaskIntoConstraints = false
        actions.axis = .horizontal
        actions.distribution = .fillEqually
        actions.spacing = 12

        let glassCard = UIVisualEffectView(
            effect: UIBlurEffect(style: .systemUltraThinMaterialDark)
        )
        glassCard.translatesAutoresizingMaskIntoConstraints = false
        glassCard.clipsToBounds = true
        glassCard.layer.cornerRadius = 30
        glassCard.layer.cornerCurve = .continuous
        glassCard.layer.borderWidth = 1
        glassCard.layer.borderColor = UIColor.white.withAlphaComponent(0.24).cgColor
        glassCard.layer.shadowColor = UIColor.black.cgColor
        glassCard.layer.shadowOpacity = 0.48
        glassCard.layer.shadowRadius = 30
        glassCard.layer.shadowOffset = CGSize(width: 0, height: 18)
        view.addSubview(glassCard)

        let glassTint = UIView()
        glassTint.translatesAutoresizingMaskIntoConstraints = false
        glassTint.backgroundColor = UIColor.white.withAlphaComponent(0.055)
        glassTint.isUserInteractionEnabled = false
        glassCard.contentView.addSubview(glassTint)
        glassCard.contentView.addSubview(actions)

        let cancel = UIButton(type: .system)
        cancel.translatesAutoresizingMaskIntoConstraints = false
        cancel.setTitle("Cancel", for: .normal)
        cancel.setTitleColor(.white, for: .normal)
        cancel.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        cancel.addTarget(self, action: #selector(cancelPreview), for: .touchUpInside)
        view.addSubview(cancel)

        NSLayoutConstraint.activate([
            cancel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 18),
            cancel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            cancel.heightAnchor.constraint(equalToConstant: 44),
            imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            imageView.topAnchor.constraint(equalTo: cancel.bottomAnchor, constant: 8),
            imageView.bottomAnchor.constraint(equalTo: glassCard.topAnchor, constant: -18),

            glassCard.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: 24
            ),
            glassCard.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -24
            ),
            glassCard.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor,
                constant: -18
            ),
            glassCard.heightAnchor.constraint(equalToConstant: 96),

            glassTint.leadingAnchor.constraint(equalTo: glassCard.contentView.leadingAnchor),
            glassTint.trailingAnchor.constraint(equalTo: glassCard.contentView.trailingAnchor),
            glassTint.topAnchor.constraint(equalTo: glassCard.contentView.topAnchor),
            glassTint.bottomAnchor.constraint(equalTo: glassCard.contentView.bottomAnchor),

            actions.leadingAnchor.constraint(equalTo: glassCard.contentView.leadingAnchor, constant: 14),
            actions.trailingAnchor.constraint(equalTo: glassCard.contentView.trailingAnchor, constant: -14),
            actions.topAnchor.constraint(equalTo: glassCard.contentView.topAnchor, constant: 14),
            actions.bottomAnchor.constraint(equalTo: glassCard.contentView.bottomAnchor, constant: -14)
        ])
    }

    private func actionButton(
        image: UIImage?,
        accessibilityLabel: String,
        color: UIColor
    ) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.image = image
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: 26,
            weight: .semibold
        )
        configuration.baseForegroundColor = color
        configuration.baseBackgroundColor = UIColor.white.withAlphaComponent(0.08)
        configuration.cornerStyle = .large
        let button = UIButton(configuration: configuration)
        button.accessibilityLabel = accessibilityLabel
        return button
    }

    private func referenceActionIcon() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = 3
        let image = UIGraphicsImageRenderer(
            size: CGSize(width: 32, height: 36),
            format: format
        ).image { _ in
            UIColor.white.setStroke()
            let phone = UIBezierPath(
                roundedRect: CGRect(x: 6, y: 2, width: 22, height: 32),
                cornerRadius: 5
            )
            phone.lineWidth = 2.4
            phone.stroke()

            UIColor.white.setFill()
            let reference = UIBezierPath(
                roundedRect: CGRect(x: 2, y: 7, width: 14, height: 10),
                cornerRadius: 2.5
            )
            reference.fill()
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    @objc private func sharePhoto() {
        guard canShare else { return }
        dismiss(animated: true, completion: onShare)
    }

    @objc private func useAsReference() {
        dismiss(animated: true, completion: onReference)
    }

    @objc private func deletePhoto() {
        guard let onDelete else { return }
        let alert = UIAlertController(
            title: String(localized: "reference.delete_photo.title"),
            message: nil,
            preferredStyle: .alert
        )
        alert.addAction(
            UIAlertAction(title: String(localized: "nav.cancel"), style: .cancel)
        )
        alert.addAction(UIAlertAction(
            title: String(localized: "reference.delete_photo"),
            style: .destructive
        ) { [weak self] _ in
            self?.dismiss(animated: true, completion: onDelete)
        })
        present(alert, animated: true)
    }

    @objc private func cancelPreview() { dismiss(animated: true) }
}
