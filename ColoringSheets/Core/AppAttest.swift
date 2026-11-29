import CryptoKit
import DeviceCheck
import Foundation
import Security

protocol AppleAttesting: Sendable {
    var isSupported: Bool { get }
    func generateKey() async throws -> String
    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data
    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data
}

struct AppleAttestService: AppleAttesting {
    var isSupported: Bool { DCAppAttestService.shared.isSupported }
    func generateKey() async throws -> String { try await DCAppAttestService.shared.generateKey() }
    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.attestKey(keyID, clientDataHash: clientDataHash)
    }
    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.generateAssertion(keyID, clientDataHash: clientDataHash)
    }
}

/// One device key per anonymous account. Key IDs and enrollment state survive app
/// restarts; the private key stays in the Secure Enclave under DeviceCheck.
actor AppAttestClient {
    private struct Saved: Codable {
        let accountID: UUID
        let keyID: String
        var attested: Bool
    }
    private struct Challenge: Decodable { let challenge: String }
    private struct Status: Decodable { let keyID: String? }
    private struct Attestation: Encodable {
        let challenge: String
        let keyID: String
        let attestation: String
    }
    private struct ClientData: Encodable {
        let challenge: String
        let method: String
        let path: String
        let idempotencyKey: String
        let bodySHA256: String
    }
    private struct UnusableKey: Error { let keyID: String }
    private let service: any AppleAttesting
    private let keychainService: String
    private let diagnosticLog: DiagnosticLog?
    @MainActor private var diagnostics: DiagnosticLog { diagnosticLog ?? .shared }
    private var enrollment: Task<Saved, Error>?
    private var enrollmentRevision = 0
    private var clearedEnrollmentRevision = 0
    private static let assertionQueue = AppleAssertionQueue()

    init(service: any AppleAttesting = AppleAttestService(),
         keychainService: String = "com.jordan.family.ColoringSheets.app-attest", diagnostics: DiagnosticLog? = nil) {
        self.service = service
        self.keychainService = keychainService
        self.diagnosticLog = diagnostics
    }

    func clearLocalEnrollment() throws {
        let status = SecItemDelete(query() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PrivacyActionError.localDeletionFailed }
        invalidateEnrollment()
        clearedEnrollmentRevision = enrollmentRevision
    }

    func proof(accountID: UUID, token: String, serviceURL: URL, session: URLSession,
               idempotencyKey: String, body: Data) async throws -> [String: String]? {
        guard service.isSupported else {
            await diagnostics.record("Device verification", "unsupported on this device")
            return nil
        }
        let revision = enrollmentRevision
        do {
            return try await makeProof(accountID: accountID, token: token, serviceURL: serviceURL,
                                       session: session, idempotencyKey: idempotencyKey, body: body)
        } catch let error as UnusableKey {
            try Task.checkCancellation()
            guard revision >= clearedEnrollmentRevision else { throw CancellationError() }
            // App Attest keys do not survive reinstall/restore, while Keychain
            // references can. Replace only the key rejected by this operation.
            // Another request in this batch may already have replaced it.
            if try load()?.keyID == error.keyID {
                let status = SecItemDelete(query() as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else { throw GenerationError.configuration }
                invalidateEnrollment()
            }
            await diagnostics.record("Device verification", "key rejected; enrolling replacement before generation")
            try Task.checkCancellation()
            guard revision >= clearedEnrollmentRevision else { throw CancellationError() }
            // One retry of verification only. No generation POST has been sent,
            // and the anonymous identity, quota, and recovery IDs stay intact.
            return try await makeProof(accountID: accountID, token: token, serviceURL: serviceURL,
                                       session: session, idempotencyKey: idempotencyKey, body: body)
        }
    }

    private func makeProof(accountID: UUID, token: String, serviceURL: URL, session: URLSession,
                           idempotencyKey: String, body: Data) async throws -> [String: String] {
        try Task.checkCancellation()
        let saved = try await enrolled(accountID: accountID, token: token, serviceURL: serviceURL, session: session)
        let generationID = UUID(uuidString: idempotencyKey)
        let challenge = try await issueChallenge(purpose: "assertion", token: token, serviceURL: serviceURL, session: session, generationID: generationID)
        let clientData = try JSONEncoder().encode(ClientData(
            challenge: challenge, method: "POST", path: "/v1/generations", idempotencyKey: idempotencyKey,
            bodySHA256: Self.base64url(Data(SHA256.hash(data: body)))))
        let diagnostics = await self.diagnostics
        let assertion = try await Self.assertionQueue.run { [service] in
            let started = ContinuousClock.now
            await diagnostics.record("Apple assertion", "started; inFlight=1", generationID: generationID)
            do {
                let assertion = try await service.generateAssertion(saved.keyID, clientDataHash: Data(SHA256.hash(data: clientData)))
                await diagnostics.record("Apple assertion", "ready; inFlightAtStart=1; elapsedMs=\(Self.elapsedMilliseconds(since: started))", generationID: generationID)
                return assertion
            } catch {
                await diagnostics.record("Apple assertion", "failed; inFlightAtStart=1; elapsedMs=\(Self.elapsedMilliseconds(since: started))", generationID: generationID, error: error)
                let code = (error as? DCError)?.code
                // J17 returned invalidInput for its saved, previously attested
                // key even though this hash is always a fresh 32-byte SHA256.
                // Re-enroll once; never bypass verification or retry generation.
                if code == .invalidKey || code == .invalidInput {
                    throw UnusableKey(keyID: saved.keyID)
                }
                throw error
            }
        }
        return ["X-App-Attest-Client-Data": Self.base64url(clientData),
                "X-App-Attest-Assertion": Self.base64url(assertion)]
    }

    private func enrolled(accountID: UUID, token: String, serviceURL: URL, session: URLSession) async throws -> Saved {
        let initialRevision = enrollmentRevision
        while true {
            try Task.checkCancellation()
            let revision = enrollmentRevision
            let task = enrollmentTask(accountID: accountID, token: token, serviceURL: serviceURL, session: session)
            let result = await task.result
            try Task.checkCancellation()
            guard initialRevision >= clearedEnrollmentRevision else { throw CancellationError() }
            // Another proof may have discarded the key while this task was checking it.
            if revision == enrollmentRevision { return try result.get() }
        }
    }

    private func invalidateEnrollment() {
        enrollmentRevision += 1
        enrollment?.cancel()
        enrollment = nil
    }

    private func enrollmentTask(accountID: UUID, token: String, serviceURL: URL, session: URLSession) -> Task<Saved, Error> {
        if let enrollment { return enrollment }
        let revision = enrollmentRevision
        let task = Task { [self] () throws -> Saved in
            // Clear the slot before releasing any waiter, including when enrollment fails.
            defer { if revision == enrollmentRevision { enrollment = nil } }
            try Task.checkCancellation()
            var saved: Saved
            if let previous = try load(), previous.accountID == accountID {
                saved = previous
                // If an attestation response was lost, the server may already
                // hold this key. This read avoids another Apple attestation.
                let remote = try await enrollmentStatus(token: token, serviceURL: serviceURL, session: session)
                try Task.checkCancellation()
                guard let key = Data(base64Encoded: saved.keyID) else { throw GenerationError.configuration }
                if let remote {
                    if remote == Self.base64url(key) {
                        if !saved.attested {
                            saved.attested = true
                            try save(saved)
                        }
                        return saved
                    }
                    // A replacement may not have reached the server yet. Keep
                    // its saved key and attest it instead of generating another.
                }
                // A locally enrolled key can still sign after its server record
                // is missing or replaced. Recover before sending any generation
                // POST, only after a successful status read confirms divergence.
                // Network errors retain the key and never trigger replacement.
                if saved.attested {
                    await diagnostics.record("Device verification", "server enrollment changed; replacement required")
                    throw UnusableKey(keyID: saved.keyID)
                }
            } else {
                let keyID: String
                do { keyID = try await service.generateKey() }
                catch {
                    await diagnostics.record("Apple key creation", "failed", error: error)
                    throw error
                }
                await diagnostics.record("Apple key creation", "ready")
                try Task.checkCancellation()
                saved = Saved(accountID: accountID, keyID: keyID, attested: false)
                try save(saved) // Save before the Apple request so a failed upload can retry.
            }
            let challenge = try await issueChallenge(purpose: "attestation", token: token, serviceURL: serviceURL, session: session)
            try Task.checkCancellation()
            let object: Data
            do { object = try await service.attestKey(saved.keyID, clientDataHash: Data(SHA256.hash(data: Data(challenge.utf8)))) }
            catch {
                await diagnostics.record("Apple attestation", "failed", error: error)
                if (error as? DCError)?.code == .invalidKey { throw UnusableKey(keyID: saved.keyID) }
                throw error
            }
            await diagnostics.record("Apple attestation", "ready")
            try Task.checkCancellation()
            guard let key = Data(base64Encoded: saved.keyID) else { throw GenerationError.configuration }
            var request = URLRequest(url: serviceURL.appending(path: "/v1/app-attest/attest"))
            request.httpMethod = "POST"
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(Attestation(
                challenge: challenge, keyID: Self.base64url(key), attestation: Self.base64url(object)))
            let data: Data
            let response: URLResponse
            do { (data, response) = try await session.data(for: request) }
            catch {
                await diagnostics.record("Worker attestation", "transport failed", error: error)
                throw error
            }
            await diagnostics.record("Worker attestation", "response",
                                              httpStatus: (response as? HTTPURLResponse)?.statusCode,
                                              workerCode: (response as? HTTPURLResponse)
                                                  .flatMap { WorkerClient.workerErrorCode(data, response: $0) })
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw GenerationError.configuration }
            try Task.checkCancellation()
            saved.attested = true
            try save(saved)
            return saved
        }
        enrollment = task
        return task
    }

    private func enrollmentStatus(token: String, serviceURL: URL, session: URLSession) async throws -> String? {
        var request = URLRequest(url: serviceURL.appending(path: "/v1/app-attest/status"))
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch {
            await diagnostics.record("Attestation status", "transport failed", error: error)
            throw error
        }
        await diagnostics.record("Attestation status", "response",
                                          httpStatus: (response as? HTTPURLResponse)?.statusCode,
                                          workerCode: (response as? HTTPURLResponse)
                                              .flatMap { WorkerClient.workerErrorCode(data, response: $0) })
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 1024 else {
            throw GenerationError.configuration
        }
        return try JSONDecoder().decode(Status.self, from: data).keyID
    }

    private func issueChallenge(purpose: String, token: String, serviceURL: URL,
                                session: URLSession, generationID: UUID? = nil) async throws -> String {
        var request = URLRequest(url: serviceURL.appending(path: "/v1/app-attest/challenge"))
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["purpose": purpose])
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch {
            await diagnostics.record("\(purpose) challenge", "transport failed", generationID: generationID, error: error)
            throw error
        }
        await diagnostics.record("\(purpose) challenge", "response", generationID: generationID,
                                          httpStatus: (response as? HTTPURLResponse)?.statusCode,
                                          workerCode: (response as? HTTPURLResponse)
                                              .flatMap { WorkerClient.workerErrorCode(data, response: $0) })
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 1024,
              let challenge = try? JSONDecoder().decode(Challenge.self, from: data).challenge,
              !challenge.isEmpty else { throw GenerationError.configuration }
        return challenge
    }

    private static func elapsedMilliseconds(since started: ContinuousClock.Instant) -> Int64 {
        let duration = started.duration(to: .now).components
        return duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService,
         kSecAttrAccount as String: "current"]
    }
    private func load() throws -> Saved? {
        var request = query()
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data,
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { throw GenerationError.configuration }
        return saved
    }
    private func save(_ saved: Saved) throws {
        let data = try JSONEncoder().encode(saved)
        let attrs: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query() as CFDictionary, attrs as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw GenerationError.configuration }
        var item = query()
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw GenerationError.configuration }
    }
}

/// An actor alone permits reentrancy across awaits. Hold an explicit permit
/// until the Apple callback completes, across all AppAttestClient instances.
actor AppleAssertionQueue {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run(_ operation: @Sendable () async throws -> Data) async throws -> Data {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
        defer {
            if waiters.isEmpty { busy = false }
            else { waiters.removeFirst().resume() }
        }
        // A cancelled waiter releases its permit without asking Apple to sign.
        try Task.checkCancellation()
        return try await operation()
    }
}
