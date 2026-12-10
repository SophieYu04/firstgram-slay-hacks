import XCTest
import UIKit
import CryptoKit
@testable import Firstgram

@MainActor
final class OfficialTemplateTests: XCTestCase {
    private let base = URL(string: "https://templates-test.supabase.co")!
    private func release(_ edit: (inout [OfficialTemplateImage]) -> Void = { _ in }, minBuild: Int = 1, category: String = "pose", cover: String? = nil) -> OfficialTemplateRelease {
        var images = (0..<6).map { n in
            let hash = String(repeating: String(n), count: 64)
            return OfficialTemplateImage(id: UUID().uuidString, revision: hash, sha256: hash,
                                         bytes: 100, width: 100, height: 200,
                                         url: URL(string: "https://templates-test.supabase.co/storage/v1/object/public/official-template-media/pose/\(hash).jpg")!)
        }
        edit(&images)
        return OfficialTemplateRelease(id: UUID().uuidString, category: category, sequence: 2,
                                       schemaVersion: 1, minBuild: minBuild, coverID: cover ?? images[0].id, images: images)
    }
    func testValidSixImageOfflinePackage() { XCTAssertTrue(release().validated(baseURL: base, build: 17)) }
    func testPartialPackageIsRejected() { XCTAssertFalse(release { $0.removeLast() }.validated(baseURL: base, build: 17)) }
    func testDuplicateReferencesAreRejected() { XCTAssertFalse(release { $0[1] = $0[0] }.validated(baseURL: base, build: 17)) }
    func testUnsupportedAppBuildIsRejected() { XCTAssertFalse(release(minBuild: 18).validated(baseURL: base, build: 17)) }
    func testUnknownCategoryAndCoverAreRejected() {
        XCTAssertFalse(release(category: "script").validated(baseURL: base, build: 17))
        XCTAssertFalse(release(cover: "missing").validated(baseURL: base, build: 17))
    }
    func testOversizedAndCrossHostImagesAreRejected() {
        let images = release().images
        let original = images[0]
        XCTAssertFalse(release { $0[0] = .init(id: original.id, revision: original.revision, sha256: original.sha256,
                                             bytes: 10_000_001, width: 100, height: 200, url: original.url) }.validated(baseURL: base, build: 17))
        XCTAssertFalse(release { $0[0] = .init(id: original.id, revision: original.revision, sha256: original.sha256,
                                             bytes: 100, width: 100, height: 200, url: URL(string: "https://evil.example/image.jpg")!) }.validated(baseURL: base, build: 17))
    }
    func testDigestCannotBecomeAFilePath() {
        XCTAssertFalse(OfficialTemplateRelease.isDigest("../state.json"))
        XCTAssertFalse(OfficialTemplateRelease.isDigest(String(repeating: "A", count: 64)))
        XCTAssertTrue(OfficialTemplateRelease.isDigest(String(repeating: "a", count: 64)))
    }
    func testImageReferenceIsBoundToItsContentRevision() {
        let image = release().images[0]
        XCTAssertTrue(image.referenceID.contains(image.sha256))
        XCTAssertTrue(image.referenceID.contains(image.id))
    }
    func testCatalogRoundTripsWithRevocationsAndPausedState() throws {
        let catalog = OfficialTemplateCatalog(schemaVersion: 1, revision: 9, paused: true,
                                              revoked: [String(repeating: "a", count: 64)], releases: [release()])
        let decoded = try JSONDecoder().decode(OfficialTemplateCatalog.self, from: JSONEncoder().encode(catalog))
        XCTAssertTrue(decoded.paused)
        XCTAssertEqual(decoded.revision, 9)
        XCTAssertEqual(decoded.revoked, catalog.revoked)
    }

    private func diskFixture(_ root: URL, offset: Int = 0) throws -> OfficialTemplateRelease {
        var images: [OfficialTemplateImage] = []
        for n in 0..<6 {
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2), format: format).image { context in
                UIColor(red: CGFloat(n + offset) / 20, green: 0.5, blue: 0.8, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            }
            let data = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            try data.write(to: root.appendingPathComponent("\(hash).jpg"))
            images.append(OfficialTemplateImage(id: UUID().uuidString, revision: hash, sha256: hash,
                bytes: data.count, width: 2, height: 2,
                url: base.appendingPathComponent("storage/v1/object/public/official-template-media/pose/\(hash).jpg")))
        }
        return .init(id: UUID().uuidString, category: "pose", sequence: Int64(offset + 1), schemaVersion: 1,
                     minBuild: 1, coverID: images[0].id, images: images)
    }
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    func testVersionSwitchWaitsForAllImagesAndSurvivesRestart() async throws {
        let root = try directory()
        let next = try diskFixture(root)
        let last = root.appendingPathComponent("\(next.images[5].sha256).jpg")
        let bytes = try Data(contentsOf: last)
        try FileManager.default.removeItem(at: last)
        var state = OfficialTemplateStore.State(); state.pending["pose"] = next
        try JSONEncoder().encode(state).write(to: root.appendingPathComponent("state.json"))
        let store = OfficialTemplateStore(directory: root)
        await store.activateReady()
        XCTAssertNil(store.items(category: "pose"))
        try bytes.write(to: last)
        await store.activateReady()
        XCTAssertEqual(store.items(category: "pose")?.count, 6)
        let restarted = OfficialTemplateStore(directory: root)
        await restarted.activateReady()
        XCTAssertEqual(restarted.items(category: "pose")?.map(\.id), next.images.map(\.referenceID))
    }
    func testCorruptNewVersionKeepsCompleteOldVersion() async throws {
        let root = try directory()
        let old = try diskFixture(root)
        let next = try diskFixture(root, offset: 8)
        try Data("corrupt".utf8).write(to: root.appendingPathComponent("\(next.images[5].sha256).jpg"))
        var state = OfficialTemplateStore.State(); state.current["pose"] = old; state.pending["pose"] = next
        try JSONEncoder().encode(state).write(to: root.appendingPathComponent("state.json"))
        let store = OfficialTemplateStore(directory: root)
        await store.activateReady()
        XCTAssertEqual(store.items(category: "pose")?.map(\.id), old.images.map(\.referenceID))
    }
    func testCleanupPreservesSavedImagePinsAndDeletesOnlyOrphans() async throws {
        let root = try directory()
        let current = try diskFixture(root)
        let pin = root.appendingPathComponent(String(repeating: "e", count: 64) + ".jpg")
        let orphan = root.appendingPathComponent(String(repeating: "f", count: 64) + ".jpg")
        try Data([1]).write(to: pin); try Data([1]).write(to: orphan)
        var state = OfficialTemplateStore.State(); state.current["pose"] = current
        try JSONEncoder().encode(state).write(to: root.appendingPathComponent("state.json"))
        let store = OfficialTemplateStore(directory: root)
        store.protectedPaths = { [pin.path] }; store.cleanup()
        await store.activateReady()
        XCTAssertTrue(FileManager.default.fileExists(atPath: pin.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(store.items(category: "pose")?.count, 6)
    }
    func testPersistedRevocationSuppressesOldVersionOnOfflineRestart() async throws {
        let root = try directory()
        let current = try diskFixture(root)
        var state = OfficialTemplateStore.State(); state.current["pose"] = current
        state.revoked.insert(current.images[0].sha256)
        try JSONEncoder().encode(state).write(to: root.appendingPathComponent("state.json"))
        XCTAssertNil(OfficialTemplateStore(directory: root).items(category: "pose"))
    }
    func testFileMutationInvalidatesSuccessCacheAndRestartRequiresValidation() async throws {
        let root = try directory()
        let release = try diskFixture(root)
        var state = OfficialTemplateStore.State(); state.current["pose"] = release
        try JSONEncoder().encode(state).write(to: root.appendingPathComponent("state.json"))
        let store = OfficialTemplateStore(directory: root)
        XCTAssertNil(store.items(category: "pose"))
        await store.activateReady()
        XCTAssertEqual(store.items(category: "pose")?.count, 6)
        let file = root.appendingPathComponent("\(release.images[0].sha256).jpg")
        var data = try Data(contentsOf: file); data[0] ^= 0xff
        try data.write(to: file, options: .atomic)
        XCTAssertNil(store.items(category: "pose"))
        await store.activateReady()
        XCTAssertNil(store.cover(category: "pose"))
        let restarted = OfficialTemplateStore(directory: root)
        await restarted.activateReady()
        XCTAssertNil(restarted.items(category: "pose"))
    }
    func testDuplicateActivationAndRevocationDuringVerificationCannotRestorePackage() async throws {
        let root = try directory()
        let release = try diskFixture(root)
        var state = OfficialTemplateStore.State(); state.pending["pose"] = release
        try JSONEncoder().encode(state).write(to: root.appendingPathComponent("state.json"))
        let store = OfficialTemplateStore(directory: root)
        async let first: Void = store.activateReady()
        async let duplicate: Void = store.activateReady()
        await Task.yield()
        store.applyRevocations([release.images[0].sha256], revision: 10)
        _ = await (first, duplicate)
        XCTAssertNil(store.items(category: "pose"))
        XCTAssertNil(store.cover(category: "pose"))
        await store.activateReady()
        XCTAssertNil(store.items(category: "pose"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("\(release.images[0].sha256).jpg").path))
    }

}
