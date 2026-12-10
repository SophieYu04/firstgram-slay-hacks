import CryptoKit
import DeviceCheck
import Foundation
import Security
import UIKit

actor OfficialTemplateInstallation {
    static let shared = OfficialTemplateInstallation()
    private struct Credentials: Codable {
        let installID: String
        let keyID: String
        let secret: String
        var registered = false
        var pendingRemoval = false
    }
    private let service = "app.firstgram.official-template-installation.v1"
    private var busy = false
    private var generation = 0
    private var lastRefresh = Date.distantPast
    private var lastToken: String?
    private func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "installation"]
    }
    private func load() -> Credentials? {
        var q = query(); q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: data)
    }
    private func save(_ credentials: Credentials) throws {
        let bytes = try JSONEncoder().encode(credentials)
        let status = SecItemUpdate(query() as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(); q[kSecValueData as String] = bytes
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw URLError(.cannotWriteToFile) }
        } else if status != errSecSuccess { throw URLError(.cannotWriteToFile) }
    }
    func refresh(token: Data) async {
        guard !busy, DCAppAttestService.shared.isSupported else { return }
        if load()?.pendingRemoval == true {
            try? await remove()
            return
        }
        let tokenString = token.map { String(format: "%02x", $0) }.joined()
        guard lastToken != tokenString || Date().timeIntervalSince(lastRefresh) >= 86400 else { return }
        busy = true; defer { busy = false }
        let initialGeneration = generation
        do {
            if !UserDefaults.standard.bool(forKey: service) {
                SecItemDelete(query() as CFDictionary)
                UserDefaults.standard.set(true, forKey: service)
            }
            var credentials: Credentials
            if let existing = load() { credentials = existing }
            else {
                let key = try await DCAppAttestService.shared.generateKey()
                var random = [UInt8](repeating: 0, count: 32)
                guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { return }
                credentials = Credentials(installID: UUID().uuidString.lowercased(), keyID: key,
                                          secret: random.map { String(format: "%02x", $0) }.joined())
                try save(credentials)
            }
            if !credentials.registered {
                try await prove(action: "register", credentials: credentials, token: "")
                if initialGeneration != generation {
                    _ = try? await send(["action": "delete", "installID": credentials.installID, "credential": credentials.secret])
                    return
                }
                credentials.registered = true; try save(credentials)
            }
            try await prove(action: "update", credentials: credentials, token: tokenString)
            if initialGeneration != generation {
                _ = try? await send(["action": "delete", "installID": credentials.installID, "credential": credentials.secret])
                return
            }
            lastToken = tokenString; lastRefresh = Date()
        } catch {
            // A pruned registration or invalidated device key is recovered at the next launch.
            // Do not downgrade to an unverified push registration.
            if (error as? URLError)?.code == .userAuthenticationRequired {
                SecItemDelete(query() as CFDictionary)
            }
        }
    }
    private func prove(action: String, credentials: Credentials, token: String) async throws {
        let secretHash = SHA256.hash(data: Data(credentials.secret.utf8)).map { String(format: "%02x", $0) }.joined()
        let canonical = "firstgram-templates-v1\n\(action)\n\(credentials.installID)\n\(credentials.keyID)\n\(token)\n\(secretHash)"
        let hash = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        let challenge = try await send(["action": "challenge", "installID": credentials.installID, "keyID": credentials.keyID, "requestHash": hash])
        guard let id = challenge["challengeID"] as? String, let raw = challenge["challenge"] as? String,
              let bytes = Data(base64Encoded: raw), bytes.count == 32 else { throw URLError(.cannotDecodeRawData) }
        let clientHash = Data(SHA256.hash(data: bytes))
        let proof: Data
        if action == "register" { proof = try await DCAppAttestService.shared.attestKey(credentials.keyID, clientDataHash: clientHash) }
        else { proof = try await DCAppAttestService.shared.generateAssertion(credentials.keyID, clientDataHash: clientHash) }
        _ = try await send(["action": action, "installID": credentials.installID, "keyID": credentials.keyID,
                           "credential": credentials.secret, "token": token, "challengeID": id, "proof": proof.base64EncodedString()])
    }
    private func send(_ body: [String: String]) async throws -> [String: Any] {
        guard let config = SocialConfiguration.bundled else { throw URLError(.badURL) }
        var request = URLRequest(url: config.baseURL.appendingPathComponent("functions/v1/template-installations"))
        request.httpMethod = "POST"; request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(config.publishableKey, forHTTPHeaderField: "apikey")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else { throw URLError(http.statusCode == 403 ? .userAuthenticationRequired : .badServerResponse) }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
    func report(releaseID: String, result: String, code: String) async {
        guard let credentials = load(), credentials.registered, !credentials.pendingRemoval else { return }
        _ = try? await send(["action": "diagnostic", "installID": credentials.installID, "credential": credentials.secret,
                            "releaseID": releaseID, "result": result, "code": code])
    }
    func remove() async throws {
        generation += 1
        guard var credentials = load() else { return }
        credentials.pendingRemoval = true
        try save(credentials)
        if credentials.registered {
            do { _ = try await send(["action": "delete", "installID": credentials.installID, "credential": credentials.secret]) }
            catch { if (error as? URLError)?.code != .userAuthenticationRequired { throw error } }
        }
        SecItemDelete(query() as CFDictionary)
        lastToken = nil; lastRefresh = .distantPast
    }
}

@MainActor
final class OfficialTemplateAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        OfficialTemplateStore.shared.start()
        application.registerForRemoteNotifications()
        return true
    }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { await OfficialTemplateInstallation.shared.refresh(token: deviceToken) }
    }
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard userInfo["templateRevision"] != nil else { completionHandler(.noData); return }
        Task { await OfficialTemplateStore.shared.check(force: true); completionHandler(.newData) }
    }
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == OfficialTemplateStore.sessionID else { completionHandler(); return }
        OfficialTemplateStore.shared.backgroundCompletion = completionHandler
        OfficialTemplateStore.shared.start()
    }
}
