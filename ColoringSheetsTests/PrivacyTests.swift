import XCTest
import UIKit
@testable import ColoringSheets

@MainActor
private final class PrivacyService: GenerationServing {
    var generations = 0
    var reports = 0
    var deletions = 0
    var failDeletion = false
    var failReport = false
    var pending: [PendingGeneration] = []
    func generate(_ request: GenerationRequest) async throws -> ColoringResult {
        generations += 1
        let image = MockGenerator.sampleImage()
        return ColoringResult(data: image.pngData()!, image: image, requestedModel: request.model, metrics: nil, generationID: UUID())
    }
    func deleteAccount() async throws {
        deletions += 1
        if failDeletion { throw URLError(.notConnectedToInternet) }
        pending = []
    }
    func reportSheet(_ id: UUID, reason: String) async throws {
        reports += 1
        if failReport { throw URLError(.notConnectedToInternet) }
    }
    func pendingGenerations() async -> [PendingGeneration] { pending }
}

@MainActor
final class PrivacyTests: XCTestCase {
    func testPrivacyDocumentsAllowKnownProviderRedirectsAndAnchors() {
        for address in [
            "https://jerenrich.github.io/WonderLines/privacy.html#information-we-collect",
            "https://www.cloudflare.com/privacypolicy/",
            "https://openai.com/policies/privacy-policy/",
            "https://openai.com/en-US/policies/privacy-policy/",
            "https://fal.ai/privacy", "https://fal.ai/legal/privacy-policy",
            "https://docs.typesafe.ai/legal", "https://typesafe.ai/legal/privacy-policy",
            "https://www.apple.com/legal/privacy/", "https://www.apple.com/legal/privacy/en-ww/"
        ] {
            XCTAssertTrue(PrivacyPolicyNavigation.allowsDocument(URL(string: address)), address)
        }
    }

    func testPrivacyDocumentsRejectBrowsingAndURLBypasses() {
        XCTAssertFalse(PrivacyPolicyNavigation.allowsDocument(nil))
        for address in [
            "https://jerenrich.github.io/WonderLines/",
            "https://openai.com/", "https://openai.com/chatgpt/",
            "https://fal.ai/models", "https://docs.typesafe.ai/",
            "https://www.apple.com/", "https://www.cloudflare.com/products/",
            "https://www.cloudflare.com/privacypolicy/other",
            "https://www.cloudflare.com/privacypolicy?redirect=https://example.com",
            "https://www.cloudflare.com:444/privacypolicy/",
            "https://user:password@www.cloudflare.com/privacypolicy/",
            "https://www.cloudflare.com.evil.example/privacypolicy/",
            "https://www.cloudflare.com/%70rivacypolicy/",
            "https://www.cloudflare.com/privacypolicy%2f..%2fproducts/",
            "http://www.cloudflare.com/privacypolicy/",
            "file:///privacy.html", "about:blank", "mailto:support@example.com",
            "javascript:window.location='https://example.com'"
        ] {
            XCTAssertFalse(PrivacyPolicyNavigation.allowsDocument(URL(string: address)), address)
        }
    }

    private var suite: String!
    private var defaults: UserDefaults!
    override func setUp() {
        suite = "PrivacyTests-\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDown() { defaults.removePersistentDomain(forName: suite) }
    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<150 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Privacy operation did not finish")
    }
    private func store(_ service: PrivacyService, file: GalleryStore? = nil) -> ColoringViewModel {
        let store = ColoringViewModel(service: service, isMock: false, defaults: defaults, galleryStore: file)
        store.description = "A friendly flower"; store.setImageCount(1)
        return store
    }
    func testConsentSendsNothingUntilAcceptedAndSurvivesRelaunch() async {
        let service = PrivacyService()
        let model = store(service)
        await model.enteredForeground()
        model.generate()
        XCTAssertTrue(model.showsConsent)
        model.showsConsent = false // Cancel or swipe dismissal.
        XCTAssertFalse(model.hasConsent)
        XCTAssertEqual(model.description, "A friendly flower")
        XCTAssertEqual(service.generations, 0)
        let active = store(service)
        active.generate(); XCTAssertEqual(service.generations, 0)
        active.acceptConsent()
        await waitFor { active.results.count == 1 }
        XCTAssertEqual(service.generations, 1)
        let relaunched = store(service)
        XCTAssertTrue(relaunched.hasConsent)
        relaunched.generate()
        await waitFor { relaunched.results.count == 1 }
        XCTAssertFalse(relaunched.showsConsent)
        XCTAssertEqual(service.generations, 2)
        relaunched.withdrawConsent()
        relaunched.generate()
        XCTAssertTrue(relaunched.showsConsent)
        XCTAssertEqual(service.generations, 2)
    }
    func testMaterialConsentVersionChangeRequiresNewPermission() {
        defaults.set(PrivacyConsent.currentVersion - 1, forKey: PrivacyConsent.key)
        let service = PrivacyService()
        let model = store(service)
        model.generate()
        XCTAssertTrue(model.showsConsent)
        XCTAssertFalse(model.hasConsent)
        XCTAssertEqual(service.generations, 0)
    }
    func testDeletionFailureKeepsDataAndRetrySurvivesRelaunch() async throws {
        defaults.set(PrivacyConsent.currentVersion, forKey: PrivacyConsent.key)
        let service = PrivacyService()
        let file = GalleryStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("privacy-\(UUID())/gallery.json"))
        defer { try? file.remove() }
        let model = store(service, file: file)
        model.generate(); await waitFor { model.results.count == 1 }
        XCTAssertNotNil(file.load())
        service.failDeletion = true
        await model.deleteAccountAndData()
        XCTAssertTrue(model.deletionPending)
        XCTAssertEqual(model.results.count, 1)
        let retry = store(service, file: file)
        retry.generate()
        XCTAssertTrue(retry.deletionPending)
        XCTAssertEqual(service.generations, 1)
        service.failDeletion = false
        await retry.deleteAccountAndData()
        XCTAssertEqual(service.deletions, 2)
        XCTAssertFalse(retry.deletionPending)
        XCTAssertTrue(retry.results.isEmpty)
        XCTAssertEqual(retry.description, "")
        XCTAssertFalse(retry.hasConsent)
        XCTAssertNil(file.load())
    }

    func testDeletionClearsOnlyTheInjectedDiagnosticStore() async {
        let ownerEvents = Set(DiagnosticLog.shared.events.map(\.id))
        let diagnostics = DiagnosticLog(defaults: defaults)
        diagnostics.record("Test account", "enrolled")
        diagnostics.flush()
        let service = PrivacyService()
        let model = ColoringViewModel(service: service, isMock: false, defaults: defaults, diagnostics: diagnostics)

        await model.deleteAccountAndData()

        XCTAssertEqual(service.deletions, 1)
        XCTAssertTrue(diagnostics.events.isEmpty)
        XCTAssertTrue(DiagnosticLog(defaults: defaults).events.isEmpty)
        XCTAssertTrue(ownerEvents.isSubset(of: Set(DiagnosticLog.shared.events.map(\.id))))
    }

    func testReportFailurePreservesSheetAndSuccessRemovesIt() async {
        defaults.set(PrivacyConsent.currentVersion, forKey: PrivacyConsent.key)
        let service = PrivacyService()
        let model = store(service)
        let active = model
        active.generate(); await waitFor { active.results.count == 1 }
        service.failReport = true
        await active.reportSelectedSheet(reason: .violence)
        XCTAssertEqual(active.results.count, 1)
        service.failReport = false
        await active.reportSelectedSheet(reason: .violence)
        XCTAssertTrue(active.results.isEmpty)
        XCTAssertEqual(service.reports, 2)
        XCTAssertEqual(service.generations, 1)
        XCTAssertTrue(active.hasConsent) // Saved choice remains unchanged by reporting.
    }
    func testWorkerDeletionUsesExpiredCredentialWithoutRegisteringAndRetainsItOnFailure() async throws {
        let identities = AnonymousIdentityStore(service: "privacy-keychain-\(UUID())")
        let saved = AnonymousSession(accountID: UUID(), accessToken: "synthetic-expired", expiresAt: .distantPast)
        try await identities.save(saved)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); MockURLProtocol.handler = nil }
        let client = WorkerClient(serviceURL: URL(string: "https://privacy.example")!, session: session, identities: identities)
        var methods: [String] = [], fail = true
        MockURLProtocol.handler = { request in
            methods.append(request.httpMethod!)
            XCTAssertEqual(request.url?.path, "/v1/account")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-expired")
            return (HTTPURLResponse(url: request.url!, statusCode: fail ? 503 : 200, httpVersion: nil, headerFields: nil)!, Data((fail ? "{}" : "{\"deleted\":true}").utf8))
        }
        do { try await client.deleteAccount(); XCTFail("Must not discard credentials before confirmation") } catch {}
        let retained = await identities.session()
        XCTAssertEqual(retained, saved)
        fail = false
        try await client.deleteAccount()
        let removed = await identities.session()
        XCTAssertNil(removed)
        XCTAssertEqual(methods, ["DELETE", "DELETE"])
        try await client.deleteAccount()
        XCTAssertEqual(methods.count, 2, "No saved account means no new registration just to delete")
    }
}
