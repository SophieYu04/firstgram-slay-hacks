import Foundation

struct OfficialTemplateImage: Codable, Equatable, Sendable {
    let id: String
    let revision: String
    let sha256: String
    let bytes: Int
    let width: Int
    let height: Int
    let url: URL
    var referenceID: String { "official-\(id)-\(sha256)" }
}

struct OfficialTemplateRelease: Codable, Equatable, Sendable {
    let id: String
    let category: String
    let sequence: Int64
    let schemaVersion: Int
    let minBuild: Int
    let coverID: String
    let images: [OfficialTemplateImage]

    func validated(baseURL: URL, build: Int) -> Bool {
        guard UUID(uuidString: id) != nil, ["pose", "table"].contains(category),
              sequence >= 0, schemaVersion == 1, minBuild > 0, minBuild <= build,
              images.count == 6, Set(images.map(\.id)).count == 6,
              images.contains(where: { $0.id == coverID }) else { return false }
        var total = 0
        for image in images {
            guard UUID(uuidString: image.id) != nil, Self.isDigest(image.sha256),
                  image.revision == image.sha256, image.bytes > 0, image.bytes <= 10_000_000,
                  (1...4096).contains(image.width), (1...4096).contains(image.height),
                  image.url.scheme == "https", image.url.host == baseURL.host,
                  image.url.port == baseURL.port, image.url.user == nil,
                  image.url.password == nil, image.url.query == nil, image.url.fragment == nil,
                  image.url.path == "/storage/v1/object/public/official-template-media/\(category)/\(image.sha256).jpg" else { return false }
            total += image.bytes
        }
        return total <= 10_000_000
    }

    static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { "0123456789abcdef".contains($0) }
    }
}

struct OfficialTemplateCatalog: Codable, Sendable {
    let schemaVersion: Int
    let revision: Int64
    let paused: Bool
    let revoked: [String]
    let releases: [OfficialTemplateRelease]
}
