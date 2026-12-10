import CryptoKit
import Foundation
import UIKit
import ImageIO

/// Serial actor keeps hashing and complete image decoding off the UI executor.
private actor OfficialTemplateVerifier {
    struct Stamp: Equatable {
        let expected: OfficialTemplateImage
        let size: UInt64
        let modified: Date?
        let created: Date?
        let inode: UInt64
    }
    private var successes: [URL: Stamp] = [:]
    func valid(_ image: OfficialTemplateImage, at url: URL) -> Bool {
        assert(!Thread.isMainThread, "Template validation must run off the UI thread")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return false }
        let stamp = Stamp(expected: image, size: size.uint64Value,
                          modified: attributes[.modificationDate] as? Date,
                          created: attributes[.creationDate] as? Date,
                          inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
        if successes[url] == stamp { return true }
        successes[url] = nil
        guard stamp.size == image.bytes,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == image.sha256,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              props[kCGImagePropertyPixelWidth] as? Int == image.width,
              props[kCGImagePropertyPixelHeight] as? Int == image.height,
              CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil,
              let after = try? FileManager.default.attributesOfItem(atPath: url.path),
              (after[.modificationDate] as? Date) == stamp.modified,
              (after[.size] as? NSNumber)?.uint64Value == stamp.size,
              (after[.systemFileNumber] as? NSNumber)?.uint64Value == stamp.inode else { return false }
        successes[url] = stamp
        return true
    }
}

/// Disk files are content-addressed. Publishing never changes an existing image.
@MainActor
final class OfficialTemplateStore: NSObject, URLSessionDownloadDelegate {
    static let shared = OfficialTemplateStore()
    static let sessionID = "app.firstgram.official-templates.v1"
    nonisolated static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OfficialTemplates", isDirectory: true)
    }
    nonisolated static func file(_ digest: String) -> URL {
        directory.appendingPathComponent("\(digest).jpg")
    }
    nonisolated static func isManaged(_ path: String) -> Bool {
        URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL
    }
    struct State: Codable {
        var revision: Int64 = -1
        var revoked: Set<String> = []
        var current: [String: OfficialTemplateRelease] = [:]
        var pending: [String: OfficialTemplateRelease] = [:]
    }
    nonisolated let root: URL
    nonisolated func localFile(_ digest: String) -> URL { root.appendingPathComponent("\(digest).jpg") }
    private var state = State()
    private let verifier = OfficialTemplateVerifier()
    private nonisolated let downloadGroup = DispatchGroup()
    private var verifiedReleases: Set<String> = []
    private var verifiedFiles: [String: NSDictionary] = [:]
    private var lastCheck = Date.distantPast
    private var checking = false
    var protectedPaths: (() -> [String])?
    var contentChanged: (() -> Void)?
    var backgroundCompletion: (() -> Void)?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        config.allowsCellularAccess = true
        config.allowsConstrainedNetworkAccess = false
        config.sessionSendsLaunchEvents = true
        config.timeoutIntervalForResource = 86400
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()
    override convenience init() { self.init(directory: Self.directory) }
    init(directory: URL) {
        root = directory
        super.init()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var url = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        if let bytes = try? Data(contentsOf: root.appendingPathComponent("state.json")),
           let saved = try? JSONDecoder().decode(State.self, from: bytes) {
            state = saved

        }
    }
    func start() {
        _ = session
        Task { await activateReady(); await check() }
    }
    func items(category: String) -> [ReferenceItem]? {
        guard let release = state.current[category], complete(release) else { return nil }
        return release.images.map {
            ReferenceItem(id: $0.referenceID, source: .hit,
                          displayName: String(localized: category == "pose" ? "home.pose" : "home.table"),
                          imageLocation: localFile($0.sha256).path, isSaved: false, createdAt: .distantPast,
                          analysisMode: category == "pose" ? .humanBoxes : .noAnalysis)
        }
    }
    func cover(category: String) -> String? {
        guard let release = state.current[category], complete(release),
              let image = release.images.first(where: { $0.id == release.coverID }) else { return nil }
        return localFile(image.sha256).path
    }
    func isRevoked(path: String) -> Bool {
        URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL && state.revoked.contains(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
    }
    private static func fingerprint(_ attributes: [FileAttributeKey: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in [FileAttributeKey.size, .modificationDate, .creationDate, .systemFileNumber] { result[key.rawValue] = attributes[key] }
        return result
    }
    private func complete(_ release: OfficialTemplateRelease) -> Bool {
        guard verifiedReleases.contains(release.id), !release.images.contains(where: { state.revoked.contains($0.sha256) }) else { return false }
        for image in release.images {
            guard let current = try? FileManager.default.attributesOfItem(atPath: localFile(image.sha256).path),
                  let saved = verifiedFiles[image.sha256], saved.isEqual(to: Self.fingerprint(current)) else {
                verifiedReleases.remove(release.id)
                Task { await activateReady() }
                return false
            }
        }
        return true
    }
    /// Revocation is applied synchronously before any awaited validation can activate a release.
    func applyRevocations(_ digests: Set<String>, revision: Int64) {
        guard revision >= state.revision else { return }
        state.revision = revision
        state.revoked.formUnion(digests)
        state.current = state.current.filter { _, release in !release.images.contains { state.revoked.contains($0.sha256) } }
        state.pending = state.pending.filter { _, release in !release.images.contains { state.revoked.contains($0.sha256) } }
        for digest in state.revoked { try? FileManager.default.removeItem(at: localFile(digest)) }
        try? persist()
        contentChanged?()
    }
    private func persist() throws {
        try JSONEncoder().encode(state).write(to: root.appendingPathComponent("state.json"), options: .atomic)
    }
    func check(force: Bool = false) async {
        guard !checking, force || Date().timeIntervalSince(lastCheck) >= 900,
              let config = SocialConfiguration.bundled else { return }
        checking = true
        defer { checking = false }
        let policy = URLSessionConfiguration.ephemeral
        policy.allowsConstrainedNetworkAccess = false
        policy.timeoutIntervalForRequest = 15
        let client = URLSession(configuration: policy)
        defer { client.invalidateAndCancel() }
        do {
            var request = URLRequest(url: config.baseURL.appendingPathComponent("functions/v1/template-catalog"))
            request.setValue(config.publishableKey, forHTTPHeaderField: "apikey")
            let (data, response) = try await client.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 100_000 else { return }
            let catalog = try JSONDecoder().decode(OfficialTemplateCatalog.self, from: data)
            guard catalog.schemaVersion == 1, catalog.revision >= state.revision,
                  catalog.revoked.allSatisfy(OfficialTemplateRelease.isDigest),
                  catalog.releases.count <= 2,
                  Set(catalog.releases.map(\.category)).count == catalog.releases.count else { return }
            lastCheck = Date()
            // Revocations win even when downloads are paused or a manifest is unsupported.
            applyRevocations(Set(catalog.revoked), revision: catalog.revision)
            state.pending = state.pending.filter { _, release in
                catalog.releases.contains(where: { $0.id == release.id }) &&
                !release.images.contains(where: { state.revoked.contains($0.sha256) }) && !catalog.paused
            }
            let changed = state.current.filter { _, release in release.images.contains { state.revoked.contains($0.sha256) } }
            for key in changed.keys { state.current.removeValue(forKey: key) }
            contentChanged?()
            // Delete withdrawn files even if a full disk prevents persisting the catalog.
            // An offline restart must not resurrect withdrawn content from old state.json.
            for digest in state.revoked { try? FileManager.default.removeItem(at: localFile(digest)) }
            try persist()
            let tasks = await session.allTasks
            for task in tasks where !state.pending.values.contains(where: { $0.images.contains { $0.sha256 == task.taskDescription } }) { task.cancel() }
            guard !catalog.paused else { return }
            let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
            for release in catalog.releases {
                guard release.validated(baseURL: config.baseURL, build: build),
                      !release.images.contains(where: { state.revoked.contains($0.sha256) }),
                      (state.current[release.category]?.id != release.id || !complete(release)) else { continue }
                state.pending[release.category] = release
            }
            try persist() // Persist intent before scheduling OS-owned downloads.
            for release in state.pending.values {
                for image in release.images {
                    if await validFile(image) { continue }
                    guard state.pending[release.category]?.id == release.id, !state.revoked.contains(image.sha256) else { continue }
                    if tasks.contains(where: { $0.taskDescription == image.sha256 && $0.state != .canceling }) { continue }
                    let task = session.downloadTask(with: image.url)
                    task.taskDescription = image.sha256
                    task.resume()
                }
            }
            await activateReady()
        } catch { /* Existing complete content remains usable. */ }
    }
    private func validFile(_ image: OfficialTemplateImage) async -> Bool {
        let url = localFile(image.sha256)
        guard let before = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        let fingerprint = Self.fingerprint(before)
        guard await verifier.valid(image, at: url),
              let after = try? FileManager.default.attributesOfItem(atPath: url.path),
              NSDictionary(dictionary: fingerprint).isEqual(to: Self.fingerprint(after)) else { return false }
        verifiedFiles[image.sha256] = fingerprint as NSDictionary
        return true
    }
    func activateReady() async {
        let revision = state.revision
        let candidates = Array(state.current.values) + Array(state.pending.values)
        var valid: [OfficialTemplateRelease] = []
        for release in candidates {
            var complete = release.images.count == 6
            for image in release.images {
                if !(await validFile(image)) { complete = false; break }
            }
            guard state.revision == revision else { return }
            guard !release.images.contains(where: { state.revoked.contains($0.sha256) }) else { continue }
            if complete { valid.append(release) }
            else { verifiedReleases.remove(release.id) }
        }
        guard state.revision == revision else { return }
        let previous = state
        var completed: [OfficialTemplateRelease] = []
        for release in valid {
            guard !release.images.contains(where: { state.revoked.contains($0.sha256) }) else { continue }
            if state.pending[release.category]?.id == release.id {
                state.current[release.category] = release
                state.pending.removeValue(forKey: release.category)
                completed.append(release)
            }
            if state.current[release.category]?.id == release.id {
                verifiedReleases.insert(release.id)
            }
        }
        do { try persist() } catch { state = previous; return }
        contentChanged?()
        for release in completed {
            Task { await OfficialTemplateInstallation.shared.report(releaseID: release.id, result: "completed", code: "ok") }
        }
        cleanup()
    }
    func cleanup() {
        let protected = Set((protectedPaths?() ?? []).map { URL(fileURLWithPath: $0).lastPathComponent })
        let needed = Set((Array(state.current.values) + Array(state.pending.values)).flatMap { $0.images.map { "\($0.sha256).jpg" } }).union(protected)
        // Cleanup is only enabled once the real ReferenceStore supplies all account/guest pins.
        guard protectedPaths != nil, let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "jpg" && !needed.contains(file.lastPathComponent) { try? FileManager.default.removeItem(at: file) }
    }
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let digest = downloadTask.taskDescription, OfficialTemplateRelease.isDigest(digest),
              (downloadTask.response as? HTTPURLResponse)?.statusCode == 200,
              let size = try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 10_000_000 else { return }
        // URLSession removes the temporary file after this delegate returns.
        let temporary = root.appendingPathComponent(UUID().uuidString + ".download")
        do {
            try FileManager.default.moveItem(at: location, to: temporary)
            downloadGroup.enter()
            Task { @MainActor in
                defer { self.downloadGroup.leave(); try? FileManager.default.removeItem(at: temporary) }
                let revision = self.state.revision
                guard let expected = self.state.pending.values.flatMap(\.images).first(where: { $0.sha256 == digest }),
                      !self.state.revoked.contains(digest),
                      await self.verifier.valid(expected, at: temporary) else { return }
                let destination = localFile(digest)
                let existingIsValid = await self.validFile(expected)
                guard self.state.revision == revision, !self.state.revoked.contains(digest),
                      self.state.pending.values.contains(where: { $0.images.contains(expected) }) else { return }
                if !existingIsValid {
                    do {
                        if FileManager.default.fileExists(atPath: destination.path) {
                            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
                        } else { try FileManager.default.moveItem(at: temporary, to: destination) }
                    } catch { return }
                }
                await self.activateReady()
            }
        } catch { }
    }
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > 10_000_000 || totalBytesExpectedToWrite > 10_000_000 { downloadTask.cancel() }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard error != nil else { return }
        let digest = task.taskDescription
        Task { @MainActor in
            for release in self.state.pending.values where release.images.contains(where: { $0.sha256 == digest }) {
                await OfficialTemplateInstallation.shared.report(releaseID: release.id, result: "failed", code: "network")
            }
        }
    }
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.downloadGroup.notify(queue: .global(qos: .utility)) { continuation.resume() }
            }
            await self.activateReady()
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}
