import Observation
import SwiftUI
import UIKit

// Stable local identifiers; never coupled to an account or a server setting.
enum AppTheme: String, CaseIterable, Identifiable {
    case greenPink, blueOrange, purpleYellow
    var id: String { rawValue }
    var titleKey: LocalizedStringKey {
        switch self {
        case .greenPink: return "theme.greenPink"
        case .blueOrange: return "theme.blueOrange"
        case .purpleYellow: return "theme.purpleYellow"
        }
    }
    var targetRGB: UInt32 {
        switch self {
        case .greenPink: return 0xCFE9D4
        case .blueOrange: return 0xCEE4FB
        case .purpleYellow: return 0xE2DCF9
        }
    }
    var currentRGB: UInt32 {
        switch self {
        case .greenPink: return 0xF7CAC9
        case .blueOrange: return 0xF1D0B6
        case .purpleYellow: return 0xE4D6B1
        }
    }
    var targetUIColor: UIColor { Self.color(targetRGB) }
    var currentUIColor: UIColor { Self.color(currentRGB) }
    var target: Color { Color(uiColor: targetUIColor) }
    var current: Color { Color(uiColor: currentUIColor) }
    private static func color(_ rgb: UInt32) -> UIColor {
        UIColor(red: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
    func adjacent(_ offset: Int) -> AppTheme? {
        guard let index = Self.allCases.firstIndex(of: self),
              Self.allCases.indices.contains(index + offset) else { return nil }
        return Self.allCases[index + offset]
    }
}

@Observable
final class AppThemeStore {
    static let shared = AppThemeStore()
    static let selectionKey = "app.firstgram.theme.v1"
    static let didChange = Notification.Name("firstgramThemeDidChange")
    private(set) var selection: AppTheme?
    var current: AppTheme { selection ?? .greenPink }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selection = defaults.string(forKey: Self.selectionKey).flatMap(AppTheme.init(rawValue:))
    }

    func select(_ theme: AppTheme) {
        defaults.set(theme.rawValue, forKey: Self.selectionKey)
        selection = theme
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}

enum CameraOnboardingPolicy {
    enum Destination: String, Identifiable { case theme, tutorial; var id: String { rawValue } }
    static func next(isCamera: Bool, hasTheme: Bool, tutorialPending: Bool,
                     isBlocked: Bool) -> Destination? {
        guard isCamera, !isBlocked else { return nil }
        if !hasTheme { return .theme }
        return tutorialPending ? .tutorial : nil
    }
}

struct ThemePickerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var preview: AppTheme

    init(initialTheme: AppTheme? = nil) {
        _preview = State(initialValue: initialTheme ?? AppThemeStore.shared.current)
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("theme.title").font(.title2.weight(.semibold)).padding(.top, 24)
            TabView(selection: $preview) {
                ForEach(AppTheme.allCases) { theme in
                    ScrollView {
                        VStack(spacing: 24) {
                            Text(theme.titleKey).font(.title3).accessibilityAddTraits(.isHeader)
                            ThemeAlignmentPreview(theme: theme)
                                .aspectRatio(1.1, contentMode: .fit)
                                .accessibilityHidden(true)
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 24) { legends(theme) }
                                VStack(alignment: .leading, spacing: 16) { legends(theme) }
                            }
                        }
                        .padding(24)
                        .frame(maxWidth: 520)
                        .frame(maxWidth: .infinity)
                    }
                    .tag(theme)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .onChange(of: preview) { _, _ in
                UISelectionFeedbackGenerator().selectionChanged()
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) {
                    arrow(-1, symbol: "chevron.left", label: "theme.previous")
                    selectButton
                    arrow(1, symbol: "chevron.right", label: "theme.next")
                }
                VStack(spacing: 12) {
                    HStack(spacing: 48) {
                        arrow(-1, symbol: "chevron.left", label: "theme.previous")
                        arrow(1, symbol: "chevron.right", label: "theme.next")
                    }
                    selectButton
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 24)
        }
        .background(Brand.ink.ignoresSafeArea())
        .foregroundStyle(.white)
        .interactiveDismissDisabled()
        .preferredColorScheme(.dark)
    }

    private var selectButton: some View {
        Button("theme.select") {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            AppThemeStore.shared.select(preview)
            dismiss()
        }
        .font(.headline)
        .foregroundStyle(Color.black)
        .padding(.horizontal, 28).padding(.vertical, 14)
        .background(preview.current, in: Capsule())
        .accessibilityIdentifier("theme.select")
    }

    @ViewBuilder private func legends(_ theme: AppTheme) -> some View {
        legend("theme.target", color: theme.target, dashed: true)
        legend("theme.current", color: theme.current, dashed: false)
    }
    private func legend(_ label: LocalizedStringKey, color: Color, dashed: Bool) -> some View {
        HStack(spacing: 10) {
            Rectangle().fill(color).frame(width: 32, height: 4)
                .mask {
                    HStack(spacing: dashed ? 4 : 0) {
                        ForEach(0..<3) { _ in Rectangle() }
                    }
                }
                .accessibilityHidden(true)
            Text(label).font(.body).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func arrow(_ offset: Int, symbol: String, label: LocalizedStringKey) -> some View {
        Button {
            guard let next = preview.adjacent(offset) else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { preview = next }
        } label: {
            Image(systemName: symbol).font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44)
        }
        .disabled(preview.adjacent(offset) == nil)
        .opacity(preview.adjacent(offset) == nil ? 0.25 : 1)
        .accessibilityLabel(label)
        .accessibilityIdentifier(offset < 0 ? "theme.previous" : "theme.next")
    }
}

struct ThemeAlignmentPreview: View {
    let theme: AppTheme
    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                RoundedRectangle(cornerRadius: size.width * 0.065)
                    .stroke(theme.target, style: StrokeStyle(lineWidth: 5, dash: [11, 7]))
                    .frame(width: size.width * 0.54, height: size.height * 0.78)
                    .position(x: size.width * 0.43, y: size.height * 0.44)
                RoundedRectangle(cornerRadius: size.width * 0.065)
                    .stroke(theme.current, lineWidth: 5)
                    .frame(width: size.width * 0.54, height: size.height * 0.78)
                    .position(x: size.width * 0.60, y: size.height * 0.54)
            }
        }
    }
}
