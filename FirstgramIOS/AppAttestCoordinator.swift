import CryptoKit
import DeviceCheck
import Foundation
import Security
import Supabase

#if DEBUG
private func appAttestDebugLog(_ message: String) {
    print("[AppAttest] \(message)")
}
#else
private func appAttestDebugLog(_ message: String) {}
#endif

struct AppAttestProof: Encodable, Sendable {
    let keyID: String
    let challengeID: String
    let assertion: String
}

actor AppAttestCoordinator {
    enum Purpose: String, Sendable {
        case storeKits = "store-kits"
        case purchaseKit = "purchase-kit"
    }

    private struct PersistedKey: Codable {
        let keyID: String
        var registered: Bool
    }

    private struct ChallengeBody: Encodable {
        let keyID: String
        let purpose: String
        let requestHash: String
    }

    private struct ChallengeResponse: Decodable {
        let challengeID: String
        let challenge: String
    }

    private struct RegisterBody: Encodable {
        let keyID: String
        let challengeID: String
        let attestationObject: String
    }

    private struct RegisterResponse: Decodable {
        let registered: Bool
    }

    private let client: SupabaseClient
    private let service: DCAppAttestService
    private let recoveryGate = AppAttestRecoveryGate()
    private let keychainService = "app.firstgram.snap.commerce-app-attest"
    private let keychainAccount = "device-key-v1"

    init(client: SupabaseClient, service: DCAppAttestService = .shared) {
        self.client = client
        self.service = service
    }

    func proof(for purpose: Purpose, kitID: UUID? = nil) async throws -> AppAttestProof {
        let initialUserID = try await client.auth.session.user.id
        return try await recoveryGate.run { replaceKey in
            try await self.makeProof(
                for: purpose, kitID: kitID, replaceKey: replaceKey, initialUserID: initialUserID
            )
        }
    }

    private func makeProof(
        for purpose: Purpose, kitID: UUID?, replaceKey: Bool, initialUserID: UUID
    ) async throws -> AppAttestProof {
        try Task.checkCancellation()
        appAttestDebugLog("proof start purpose=\(purpose.rawValue) supported=\(service.isSupported)")
        guard service.isSupported else { throw URLError(.unsupportedURL) }
        guard try await client.auth.session.user.id == initialUserID else {
            throw URLError(.userAuthenticationRequired)
        }
        var key = try await loadOrCreateKey(replacingExisting: replaceKey)
        appAttestDebugLog("key loaded registered=\(key.registered)")
        if !key.registered {
            appAttestDebugLog("register start")
            try await register(keyID: key.keyID)
            key.registered = true
            try save(key)
            appAttestDebugLog("register completed")
        }

        let requestHash = requestHash(for: purpose, kitID: kitID)
        let challenge = try await issueChallenge(
            keyID: key.keyID,
            purpose: purpose.rawValue,
            requestHash: requestHash
        )
        appAttestDebugLog("challenge received purpose=\(purpose.rawValue)")
        guard let challengeData = Data(base64Encoded: challenge.challenge), challengeData.count == 32 else {
            throw URLError(.cannotDecodeRawData)
        }
        try Task.checkCancellation()
        let assertion: Data
        do {
            assertion = try await service.generateAssertion(
                key.keyID,
                clientDataHash: Data(SHA256.hash(data: challengeData))
            )
        } catch {
            // Only a local DeviceCheck key/input failure may rotate a key. Network,
            // challenge, server rejection and cancellation must never bypass proof.
            throw AppAttestKeyFailure.classify(error)
        }
        appAttestDebugLog("assertion generated")
        let finalUserID = try await client.auth.session.user.id
        guard finalUserID == initialUserID else { throw URLError(.userAuthenticationRequired) }
        return AppAttestProof(
            keyID: key.keyID,
            challengeID: challenge.challengeID,
            assertion: assertion.base64EncodedString()
        )
    }

    private func register(keyID: String) async throws {
        appAttestDebugLog("attestation challenge start")
        let requestHash = Data(SHA256.hash(data: Data(
            "firstgram-commerce-v1\nPOST\n/functions/v1/commerce-attest-register".utf8
        )))
        let challenge = try await issueChallenge(
            keyID: keyID,
            purpose: "register",
            requestHash: requestHash
        )
        appAttestDebugLog("attestation challenge received")
        guard let challengeData = Data(base64Encoded: challenge.challenge), challengeData.count == 32 else {
            throw URLError(.cannotDecodeRawData)
        }
        try Task.checkCancellation()
        let attestation: Data
        do {
            attestation = try await service.attestKey(
                keyID,
                clientDataHash: Data(SHA256.hash(data: challengeData))
            )
        } catch {
            throw AppAttestKeyFailure.classify(error)
        }
        appAttestDebugLog("attestation object generated")
        let result: RegisterResponse = try await client.functions.invoke(
            "commerce-attest-register",
            options: .init(body: RegisterBody(
                keyID: keyID,
                challengeID: challenge.challengeID,
                attestationObject: attestation.base64EncodedString()
            ))
        )
        appAttestDebugLog("attestation register response registered=\(result.registered)")
        guard result.registered else { throw URLError(.userAuthenticationRequired) }
    }

    private func issueChallenge(
        keyID: String,
        purpose: String,
        requestHash: Data
    ) async throws -> ChallengeResponse {
        appAttestDebugLog("challenge request purpose=\(purpose)")
        return try await client.functions.invoke(
            "commerce-attest-challenge",
            options: .init(body: ChallengeBody(
                keyID: keyID,
                purpose: purpose,
                requestHash: requestHash.base64EncodedString()
            ))
        )
    }

    private func requestHash(for purpose: Purpose, kitID: UUID?) -> Data {
        let canonical: String
        switch purpose {
        case .storeKits:
            canonical = "firstgram-commerce-v1\nPOST\n/functions/v1/store-kits"
        case .purchaseKit:
            canonical = "firstgram-commerce-v1\nPOST\n/functions/v1/purchase-kit\nkitID=\(kitID?.uuidString.lowercased() ?? "")"
        }
        return Data(SHA256.hash(data: Data(canonical.utf8)))
    }

    private func loadOrCreateKey(replacingExisting: Bool) async throws -> PersistedKey {
        if !replacingExisting, let existing = try load() { return existing }
        try Task.checkCancellation()
        let keyID = try await service.generateKey()
        let key = PersistedKey(keyID: keyID, registered: false)
        try save(key)
        return key
    }

    private func load() throws -> PersistedKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return try JSONDecoder().decode(PersistedKey.self, from: data)
    }

    private func save(_ key: PersistedKey) throws {
        let data = try JSONEncoder().encode(key)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status: OSStatus
        if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess {
            status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        } else {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}

/// A marker used only around DeviceCheck calls with a validated 32-byte hash.
struct AppAttestKeyFailure: Error {
    let underlying: Error

    static func classify(_ error: Error) -> Error {
        let deviceError = error as NSError
        guard deviceError.domain == DCError.errorDomain,
              deviceError.code == DCError.Code.invalidInput.rawValue ||
                deviceError.code == DCError.Code.invalidKey.rawValue else { return error }
        return AppAttestKeyFailure(underlying: error)
    }
}

/// Actors are reentrant at await points. Keep registration/assertion flows serial
/// so two Store refreshes cannot register or replace the same key concurrently.
actor AppAttestRecoveryGate {
    private var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var didAttemptRecovery = false

    func run<T: Sendable>(
        operation: @Sendable (Bool) async throws -> T
    ) async throws -> T {
        if isBusy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            isBusy = true
        }
        defer {
            if waiters.isEmpty { isBusy = false }
            else { waiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        do {
            return try await operation(false)
        } catch let failure as AppAttestKeyFailure {
            try Task.checkCancellation()
            // At most one rotation per coordinator lifetime, even if the device
            // remains broken. Never loop and exhaust Apple's attestation quota.
            guard !didAttemptRecovery else { throw failure.underlying }
            didAttemptRecovery = true
            appAttestDebugLog("recover unusable key; re-register once")
            return try await operation(true)
        }
    }
}
