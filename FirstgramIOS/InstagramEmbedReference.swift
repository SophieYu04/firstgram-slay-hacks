import SwiftUI
import UIKit
import Vision
import WebKit

struct InstagramPermalink: Hashable {
    let url: URL

    init?(_ rawValue: String) {
        guard let input = URL(string: rawValue),
              input.scheme?.lowercased() == "https",
              let host = input.host?.lowercased(),
              host == "instagram.com" || host == "www.instagram.com" else {
            return nil
        }

        let parts = input.path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2,
              ["p", "reel", "tv"].contains(String(parts[0])),
              parts[1].unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics
                      .union(CharacterSet(charactersIn: "_-"))
                      .contains($0)
              }),
              let canonicalURL = URL(
                  string: "https://www.instagram.com/\(parts[0])/\(parts[1])/"
              ) else {
            return nil
        }
        url = canonicalURL
    }

    var embedHTML: String {
        """
        <!doctype html>
        <html>
        <head>
          <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
          <style>
            html, body {
              background: transparent;
              margin: 0;
              padding: 0;
              width: 100%;
            }
            .instagram-media {
              margin: 0 !important;
              min-width: 0 !important;
              width: calc(100% - 2px) !important;
            }
          </style>
        </head>
        <body>
          <blockquote
            class="instagram-media"
            data-instgrm-captioned
            data-instgrm-permalink="\(url.absoluteString)"
            data-instgrm-version="14">
          </blockquote>
          <script async src="https://www.instagram.com/embed.js"></script>
        </body>
        </html>
        """
    }
}

enum InstagramHumanBoxMapper {
    static func topLeftRect(fromVisionRect rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX,
            y: 1 - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        .standardized
        .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    static func retainedRectangles(
        fromVisionRects rects: [CGRect],
        minimumArea: CGFloat = 0.015,
        overlapThreshold: CGFloat = 0.65
    ) -> [CGRect] {
        let mapped = rects.map { topLeftRect(fromVisionRect: $0) }
        let sized = mapped.filter { rect in
            !rect.isNull && rect.width * rect.height >= minimumArea
        }
        let candidates = sized.sorted { lhs, rhs in
            lhs.width * lhs.height > rhs.width * rhs.height
        }

        return candidates.reduce(into: []) { kept, candidate in
            guard !kept.contains(where: {
                intersectionOverUnion(candidate, $0) >= overlapThreshold
            }) else { return }
            kept.append(candidate)
        }
    }

    private static func intersectionOverUnion(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull else { return 0 }
        let intersectionArea = intersection.width * intersection.height
        let unionArea = lhs.width * lhs.height + rhs.width * rhs.height - intersectionArea
        return unionArea > 0 ? intersectionArea / unionArea : 0
    }
}

@MainActor
final class InstagramHumanBoxStore {
    private(set) var rectanglesByPermalink: [InstagramPermalink: [CGRect]] = [:]

    func replace(_ rectangles: [CGRect], for permalink: InstagramPermalink) {
        rectanglesByPermalink[permalink] = rectangles
    }

    func rectangles(for permalink: InstagramPermalink) -> [CGRect] {
        rectanglesByPermalink[permalink] ?? []
    }
}

struct InstagramEmbedReferenceView: UIViewRepresentable {
    let permalink: InstagramPermalink
    let onHumanRectangles: ([CGRect]) -> Void

    func makeUIView(context: Context) -> InstagramEmbedContainerView {
        let view = InstagramEmbedContainerView()
        view.onHumanRectangles = onHumanRectangles
        view.load(permalink)
        return view
    }

    func updateUIView(_ uiView: InstagramEmbedContainerView, context: Context) {
        uiView.onHumanRectangles = onHumanRectangles
        uiView.load(permalink)
    }

    static func dismantleUIView(
        _ uiView: InstagramEmbedContainerView,
        coordinator: Void
    ) {
        uiView.stop()
    }
}

final class InstagramEmbedContainerView: UIView, WKNavigationDelegate {
    var onHumanRectangles: (([CGRect]) -> Void)?

    private let webView: WKWebView
    private let boxOverlay = InstagramHumanBoxOverlayView()
    private var currentPermalink: InstagramPermalink?
    private var scanGeneration = 0
    private var isScanning = false

    override init(frame: CGRect) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(frame: frame)

        clipsToBounds = true
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.translatesAutoresizingMaskIntoConstraints = false
        boxOverlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        addSubview(boxOverlay)

        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
            boxOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            boxOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            boxOverlay.topAnchor.constraint(equalTo: topAnchor),
            boxOverlay.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    func load(_ permalink: InstagramPermalink) {
        guard currentPermalink != permalink else { return }
        currentPermalink = permalink
        scanGeneration += 1
        boxOverlay.normalizedRectangles = []
        webView.loadHTMLString(
            permalink.embedHTML,
            baseURL: URL(string: "https://www.instagram.com/")
        )
    }

    func stop() {
        scanGeneration += 1
        webView.stopLoading()
        webView.navigationDelegate = nil
        onHumanRectangles = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let generation = scanGeneration
        scheduleScan(after: 2, generation: generation)
        scheduleScan(after: 5, generation: generation)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.navigationType == .linkActivated,
           navigationAction.targetFrame?.isMainFrame != false,
           let url = navigationAction.request.url,
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    private func scheduleScan(after delay: TimeInterval, generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.scanGeneration == generation else { return }
            self.scanVisibleEmbed(generation: generation)
        }
    }

    private func scanVisibleEmbed(generation: Int) {
        guard !isScanning, window != nil, !webView.bounds.isEmpty else { return }
        isScanning = true
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            guard let self else { return }
            guard self.scanGeneration == generation,
                  let cgImage = image?.cgImage else {
                self.isScanning = false
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                let rectangles = Self.detectHumanRectangles(in: cgImage)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.isScanning = false
                    guard self.scanGeneration == generation else { return }
                    self.boxOverlay.normalizedRectangles = rectangles
                    self.onHumanRectangles?(rectangles)
                }
            }
        }
    }

    private static func detectHumanRectangles(in image: CGImage) -> [CGRect] {
        let upperBodyRequest = HumanDetector.makeUpperBodyRequest()

        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        do {
            try handler.perform([upperBodyRequest])
            let boxes = (upperBodyRequest.results ?? []).map(\.boundingBox)
            return InstagramHumanBoxMapper.retainedRectangles(fromVisionRects: boxes)
        } catch {
            return []
        }
    }
}

private final class InstagramHumanBoxOverlayView: UIView {
    var normalizedRectangles: [CGRect] = [] {
        didSet { setNeedsDisplay() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.setStrokeColor(CameraRenderView.brandGreen.cgColor)
        context.setLineWidth(3)
        context.setLineJoin(.round)

        for normalizedRect in normalizedRectangles {
            let mapped = CGRect(
                x: normalizedRect.minX * bounds.width,
                y: normalizedRect.minY * bounds.height,
                width: normalizedRect.width * bounds.width,
                height: normalizedRect.height * bounds.height
            ).insetBy(dx: 1.5, dy: 1.5)
            context.addPath(
                UIBezierPath(roundedRect: mapped, cornerRadius: 10).cgPath
            )
            context.strokePath()
        }
    }
}
