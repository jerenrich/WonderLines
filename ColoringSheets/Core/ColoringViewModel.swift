import SwiftUI

// Keep the current gallery and opaque recovery context together in one atomic file.
// Prompts and credentials are never part of this snapshot.
struct GallerySnapshot: Codable {
    struct Sheet: Codable {
        let id: UUID
        let data: Data
        let model: ImageModel
        let modelLabel: String?
        let metrics: GenerationMetrics?
        let access: AccessSnapshot?
        let generationID: UUID?

        init(_ result: ColoringResult) {
            id = result.id; data = result.data; model = result.requestedModel; modelLabel = result.modelLabel
            metrics = result.metrics; access = result.access; generationID = result.generationID
        }
        var result: ColoringResult? {
            guard let image = UIImage(data: data) else { return nil }
            return ColoringResult(data: data, image: image, requestedModel: model, metrics: metrics,
                                  access: access, generationID: generationID, id: id, modelLabel: modelLabel)
        }
    }
    let sheets: [Sheet]
    let waitingToReveal: [Sheet]
    let selectedID: UUID?
    let hasRevealedResults: Bool
    let generationBatchID: UUID?
    let recoveringIDs: Set<UUID>?
    let shouldResume: Bool
}

final class GalleryStore {
    let url: URL
    init(url: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("WonderLines/gallery.json")) { self.url = url }
    func load() -> GallerySnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(GallerySnapshot.self, from: data)
    }
    var modificationDate: Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
    func remove() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
    func save(_ snapshot: GallerySnapshot) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

@MainActor
final class ColoringViewModel: ObservableObject {
    enum Phase: Equatable { case idle, generating, result, error(String) }
    static let batchSize = 3
    // Drawing complexity is a preference, not a prerequisite for first use.
    static let defaultAge = 6
    static let sessionTimeout: TimeInterval = 15 * 60
    private static let sessionActivityKey = "lastSessionActivityAt"
    private static let discardGalleryKey = "discardPreviousSessionGallery"
    @Published private(set) var sessionID = UUID()
    @Published var description: String {
        didSet {
            defaults.set(description, forKey: "descriptionDraft")
            // A saved edit is foreground activity even if no sheet is generated.
            // Preserve it if the process exits before the background callback.
            if !isInBackground { recordActivity() }
        }
    }
    // Preserve the legacy preference and API value so existing installations
    // keep their drawing complexity without a backend or consent migration.
    @Published var age: Int { didSet { defaults.set(age, forKey: "childAge") } }
    var drawingDetail: DrawingDetail {
        get { DrawingDetail(legacyAge: age) }
        set { age = newValue.legacyAge }
    }
    @Published var model: ImageModel { didSet { defaults.set(model.rawValue, forKey: "generationModel") } }
    @Published private(set) var modelCatalogue: ModelCatalogue
    @Published private(set) var isRefreshingModels = false
    @Published private(set) var modelCatalogueMessage: String?
    private var hasModelCatalogue: Bool
    var availableModels: [ModelDescriptor] { modelCatalogue.models }
    var selectedModel: ModelDescriptor? { availableModels.first { $0.id == model } }
    @Published private(set) var imageCount: Int { didSet { defaults.set(imageCount, forKey: "imageCount") } }
    @Published var pageFormat: PageFormat = .a4Landscape
    private var previewSize = CGSize(width: 728, height: 512)
    private var displayScale: CGFloat = 2
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var results: [ColoringResult] = []
    @Published var selectedResultID: UUID?
    @Published private(set) var completedCount = 0
    @Published private(set) var failedCount = 0
    @Published private(set) var activeBatchSize = 0
    @Published private(set) var isRecovering = false
    @Published private(set) var batchMessage: String?
    @Published private(set) var unfinishedSheets: [PendingGeneration] = []
    @Published private(set) var access: AccessSnapshot = .free
    @Published var showsConsent = false
    @Published private(set) var hasConsent: Bool
    @Published private(set) var isDeletingAccount = false
    @Published private(set) var deletionPending: Bool
    @Published private(set) var isReporting = false
    @Published var privacyMessage: String?
    private let requiresConsent: Bool
    private var consentForRecovery = false
    var consentActionTitle: String { consentForRecovery ? "Agree and Continue" : "Agree and Generate" }
    var canUseService: Bool { (!requiresConsent || hasConsent) && !deletionPending }
    let isMock: Bool
    private let service: any GenerationServing
    private let defaults: UserDefaults
    private let diagnostics: DiagnosticLog
    private let now: () -> Date
    private var lastActiveAt: Date?
    private var tasks: [Task<Void, Never>] = []
    private var catalogueRefreshTask: Task<Void, Never>?
    private var catalogueGenerationTask: Task<Void, Never>?
    private var batchFallbackModels: [ImageModel: ModelDescriptor] = [:]
    private var attempt = UUID()
    private var receivedFirstResult = false
    private var pendingResults: [ColoringResult] = []
    private var revealTask: Task<Void, Never>?
    private var hasRevealedResults = false
    private var batchStarted = ContinuousClock.now
    private var firstFailure: String?
    private var resumesAfterBackground = false
    private var isInBackground = false
    private var revealsImmediately = false
    private var generationBatchID: UUID?
    private var recoveringIDs: Set<UUID>?
    private let galleryStore: GalleryStore?
    private var acknowledgedResultIDs: Set<UUID> = []
    private var localSaveFailed = false
    private static let saveFailureMessage = "The sheets could not be saved on this device. Keep the app open so they stay available; saving is retried when you leave or return to the app."

    init(service: any GenerationServing, isMock: Bool, defaults: UserDefaults = .standard,
         galleryStore: GalleryStore? = nil, requiresConsent: Bool? = nil, diagnostics: DiagnosticLog? = nil,
         now: @escaping () -> Date = Date.init) {
        self.service = service; self.isMock = isMock; self.defaults = defaults
        self.diagnostics = diagnostics ?? .shared
        self.now = now
        self.requiresConsent = requiresConsent ?? !isMock
        hasConsent = defaults.integer(forKey: PrivacyConsent.key) == PrivacyConsent.currentVersion
        deletionPending = defaults.bool(forKey: PrivacyConsent.deletionKey)
        description = defaults.string(forKey: "descriptionDraft") ?? ""
        self.galleryStore = galleryStore ?? (!isMock && defaults === UserDefaults.standard ? GalleryStore() : nil)
        // Existing installations can use the gallery date until their first
        // foreground/background timestamp has been recorded.
        lastActiveAt = defaults.object(forKey: Self.sessionActivityKey) as? Date ?? self.galleryStore?.modificationDate
        let stored = defaults.integer(forKey: "childAge")
        age = (3...18).contains(stored) ? stored : Self.defaultAge
        let cached = service.modelCatalogueCacheKey.flatMap { defaults.data(forKey: $0) }
            .flatMap { try? JSONDecoder().decode(ModelCatalogue.self, from: $0).validated() }
        let initialCatalogue = cached ?? (service.modelCatalogueCacheKey == nil ? .preview :
            ModelCatalogue(schemaVersion: 1, revision: "pending", defaultModel: nil, models: []))
        modelCatalogue = initialCatalogue
        hasModelCatalogue = cached != nil || service.modelCatalogueCacheKey == nil
        let storedModel = defaults.string(forKey: "generationModel").flatMap(ImageModel.init(rawValue:))
        model = initialCatalogue.models.first(where: { $0.id == storedModel })?.id ?? initialCatalogue.defaultModel ??
            (service.modelCatalogueCacheKey == nil ? nil : storedModel) ?? .sunburst
        let storedCount = defaults.object(forKey: "imageCount") == nil ? Self.batchSize : defaults.integer(forKey: "imageCount")
        imageCount = min(max(storedCount, 1), Self.batchSize)
        if !sessionHasExpired, !defaults.bool(forKey: Self.discardGalleryKey), let saved = self.galleryStore?.load() {
            results = saved.sheets.compactMap(\.result)
            selectedResultID = results.first(where: { $0.id == saved.selectedID })?.id ?? results.first?.id
            pendingResults = saved.waitingToReveal.compactMap(\.result)
            hasRevealedResults = saved.hasRevealedResults
            generationBatchID = saved.generationBatchID
            recoveringIDs = saved.recoveringIDs
            resumesAfterBackground = saved.shouldResume
            revealsImmediately = saved.shouldResume
            acknowledgeSavedResults()
            revealPendingResults()
            phase = results.isEmpty ? .idle : .result
        }
        resetExpiredSessionIfNeeded()
        recordActivity()
    }

    @discardableResult
    private func persistState() -> Bool {
        if !isInBackground { recordActivity() }
        do {
            try galleryStore?.save(GallerySnapshot(sheets: results.map(GallerySnapshot.Sheet.init),
                waitingToReveal: pendingResults.map(GallerySnapshot.Sheet.init), selectedID: selectedResultID,
                hasRevealedResults: hasRevealedResults, generationBatchID: generationBatchID,
                recoveringIDs: recoveringIDs, shouldResume: isGenerating || resumesAfterBackground))
            defaults.removeObject(forKey: Self.discardGalleryKey)
            acknowledgeSavedResults()
            if localSaveFailed {
                localSaveFailed = false
                if batchMessage == Self.saveFailureMessage { batchMessage = nil }
            }
            return true
        } catch {
            localSaveFailed = true
            batchMessage = Self.saveFailureMessage
            diagnostics.record("Gallery", "local save failed; recovery IDs retained", error: error)
            return false
        }
    }

    private func acknowledgeSavedResults() {
        let savedIDs = Set((results + pendingResults).compactMap(\.generationID))
        let newIDs = savedIDs.subtracting(acknowledgedResultIDs)
        guard !newIDs.isEmpty else { return }
        acknowledgedResultIDs.formUnion(newIDs)
        // A later successful save may include sheets whose earlier save failed.
        // Relaunch also closes a termination between saving and acknowledgement.
        Task { [service] in
            for id in newIDs { await service.acknowledgeResult(id) }
        }
    }

    var isGenerating: Bool { phase == .generating }
    var isShowingPreviousBatch: Bool { isGenerating && !hasRevealedResults && !results.isEmpty }
    var result: ColoringResult? { results.first(where: { $0.id == selectedResultID }) ?? results.first }
    var selectedIndex: Int { results.firstIndex(where: { $0.id == selectedResultID }) ?? 0 }
    var readyCount: Int { completedCount - failedCount }
    private var activeSheetLabel: String { "\(activeBatchSize) \(activeBatchSize == 1 ? "sheet" : "sheets")" }
    var progressText: String {
        (isRecovering ? "Checking \(activeSheetLabel)" : "Drawing \(activeSheetLabel)") + " · \(readyCount) ready" + (failedCount > 0 ? " · \(failedCount) unavailable" : "")
    }

    func acceptConsent() {
        defaults.set(PrivacyConsent.currentVersion, forKey: PrivacyConsent.key)
        hasConsent = true; showsConsent = false
        if consentForRecovery { recoverUnfinishedSheets() } else { generate() }
    }

    func withdrawConsent() {
        cancel()
        resumesAfterBackground = false
        defaults.removeObject(forKey: PrivacyConsent.key)
        hasConsent = false; showsConsent = false
        persistState()
    }

    func deleteAccountAndData() async {
        guard !isDeletingAccount, !isReporting else { return }
        isDeletingAccount = true
        deletionPending = true
        defaults.set(true, forKey: PrivacyConsent.deletionKey)
        defer { isDeletingAccount = false }
        // Drain any registration/submission already started before removing its
        // credential. Cancellation alone does not finish an async registration.
        let running = tasks
        let catalogueRequest = catalogueRefreshTask
        let preparingGeneration = catalogueGenerationTask
        cancel()
        for task in running { await task.value }
        await catalogueRequest?.value
        await preparingGeneration?.value
        do {
            try await service.deleteAccount()
            try galleryStore?.remove()
            results = []; pendingResults = []; unfinishedSheets = []
            selectedResultID = nil; acknowledgedResultIDs = []
            resumesAfterBackground = false; recoveringIDs = nil; generationBatchID = nil
            hasRevealedResults = false; localSaveFailed = false; batchMessage = nil
            completedCount = 0; failedCount = 0; activeBatchSize = 0; isRecovering = false
            access = .free; firstFailure = nil; receivedFirstResult = false
            description = ""; age = Self.defaultAge; model = .sunburst; imageCount = Self.batchSize
            if let key = service.modelCatalogueCacheKey {
                defaults.removeObject(forKey: key)
                modelCatalogue = ModelCatalogue(schemaVersion: 1, revision: "pending", defaultModel: nil, models: [])
                hasModelCatalogue = false
            }
            modelCatalogueMessage = nil
            for key in ["descriptionDraft", "childAge", "generationModel", "imageCount", PrivacyConsent.key, PrivacyConsent.deletionKey] {
                defaults.removeObject(forKey: key)
            }
            diagnostics.clear()
            hasConsent = false; deletionPending = false; showsConsent = false
            phase = .idle
            privacyMessage = "Your service account, saved sheets and app history have been deleted. Copies you exported remain where you saved or shared them. Provider logs follow the retention described in the privacy policy."
        } catch {
            privacyMessage = "Deletion could not be confirmed. Your saved account is kept so you can retry. Generation stays paused until deletion finishes. Please check your connection and tap Delete account and data again."
        }
    }

    func reportSelectedSheet(reason: SheetReportReason) async {
        guard !isReporting, !deletionPending, let selected = result else { return }
        guard let generationID = selected.generationID else {
            privacyMessage = "This sheet has no service reference. Please contact support using the link in Settings."
            return
        }
        isReporting = true
        defer { isReporting = false }
        do {
            try await service.reportSheet(generationID, reason: reason.rawValue)
            results.removeAll { $0.id == selected.id }
            selectedResultID = results.first?.id
            phase = results.isEmpty ? .idle : .result
            persistState()
            privacyMessage = "Report received. This sheet has been removed from your gallery and recovery. Support will review it."
        } catch {
            privacyMessage = "Your report could not be sent. Please try again, or contact support in Settings."
        }
    }

    func setImageCount(_ count: Int) {
        imageCount = min(max(count, 1), Self.batchSize)
    }

    func refreshModelCatalogue() async {
        guard canUseService else { return }
        if let active = catalogueRefreshTask { await active.value; return }
        isRefreshingModels = true
        let shared = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.fetchModelCatalogue()
        }
        catalogueRefreshTask = shared
        await shared.value
        catalogueRefreshTask = nil
        isRefreshingModels = false
    }

    private func fetchModelCatalogue() async {
        do {
            let catalogue = try await service.modelCatalogue().validated()
            guard canUseService else { return }
            modelCatalogue = catalogue
            hasModelCatalogue = true
            if let key = service.modelCatalogueCacheKey {
                defaults.set(try JSONEncoder().encode(catalogue), forKey: key)
            }
            let hadSavedSelection = defaults.string(forKey: "generationModel") != nil
            let selectionRemoved = !catalogue.models.contains(where: { $0.id == model })
            if (!hadSavedSelection || selectionRemoved), let replacement = catalogue.defaultModel {
                model = replacement
                modelCatalogueMessage = nil
            } else {
                modelCatalogueMessage = catalogue.models.isEmpty ? "Image generation is temporarily paused. Please try again later." : nil
            }
        } catch {
            guard canUseService else { return }
            modelCatalogueMessage = hasModelCatalogue
                ? "The model list could not be refreshed. Showing the last saved list; availability is checked when you generate."
                : "The model list could not be loaded. Check your connection and tap Refresh models."
        }
    }

    func selectResult(at index: Int) {
        guard results.indices.contains(index) else { return }
        selectedResultID = results[index].id
        persistState()
    }
    func selectResult(id: UUID?) {
        guard let index = results.firstIndex(where: { $0.id == id }) else { return }
        selectResult(at: index)
    }
    var validationMessage: String? {
        do { _ = try requests(requireAvailableModel: hasModelCatalogue); return nil } catch { return error.localizedDescription }
    }
    private func requests(batchID: UUID? = nil, requireAvailableModel: Bool = true) throws -> [GenerationRequest] {
        if requireAvailableModel && selectedModel == nil {
            throw GenerationError.validation(hasModelCatalogue ? "Image generation is temporarily unavailable. Refresh models in Settings and try again." : "Open Settings to load the available models.")
        }
        let size = pageFormat.imageSize(for: previewSize, displayScale: displayScale)
        return try SheetComposition.allCases.prefix(imageCount).map { composition in
            try GenerationRequest(description: description, age: age, model: model,
                                  size: size, composition: composition, batchID: batchID, modelLabel: selectedModel?.label)
        }
    }

    func updatePreview(size: CGSize, displayScale: CGFloat) {
        // Ignore transient zero-sized layouts while the window is resizing.
        guard size.width > 0, size.height > 0 else { return }
        previewSize = size; self.displayScale = displayScale
    }

    func generate() {
        guard !isGenerating, !deletionPending, !isReporting else { return }
        guard canUseService else { consentForRecovery = false; showsConsent = true; return }
        if !hasModelCatalogue {
            guard catalogueGenerationTask == nil else { return }
            catalogueGenerationTask = Task { [weak self] in
                guard let self else { return }
                await refreshModelCatalogue()
                guard !Task.isCancelled else { return }
                catalogueGenerationTask = nil
                guard canUseService else { return }
                if hasModelCatalogue { generate() }
                else { phase = .error(modelCatalogueMessage ?? "The model list could not be loaded. Please try again.") }
            }
            return
        }
        let current = UUID()
        let requests: [GenerationRequest]
        do { requests = try self.requests(batchID: current) } catch { phase = .error(error.localizedDescription); return }
        phase = .generating
        isRecovering = false
        activeBatchSize = requests.count
        completedCount = 0; failedCount = 0; batchMessage = nil
        receivedFirstResult = false; firstFailure = nil
        revealTask?.cancel(); revealTask = nil
        pendingResults = []; hasRevealedResults = false
        attempt = current
        batchFallbackModels = [:]
        generationBatchID = current
        recoveringIDs = nil
        resumesAfterBackground = false
        revealsImmediately = false
        batchStarted = .now
        persistState()
        diagnostics.record("Batch", "started; requested=\(activeBatchSize); mode=\(isMock ? "mock" : "live")", batchID: current)
        // Each task starts its own request without waiting for the other requests.
        // Validate and capture every composition before starting any paid request.
        // Editing/resizing cannot change the subject, age, or size of this batch.
        tasks = requests.map { request in
            Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                let outcome: Result<ColoringResult, Error>
                do { outcome = .success(try await DiagnosticContext.$batchID.withValue(current) { try await generateWithModelFallback(request, attempt: current) }) }
                catch { outcome = .failure(error) }
                guard !Task.isCancelled else { return }
                receive(outcome, attempt: current)
            }
        }
    }

    private func generateWithModelFallback(_ request: GenerationRequest, attempt current: UUID) async throws -> ColoringResult {
        do { return try await service.generate(request) }
        catch GenerationError.modelUnavailable {
            // Only this explicit pre-admission rejection proves that no job or
            // paid inference started. Timeouts and provider failures never retry.
            try Task.checkCancellation()
            guard canUseService, isGenerating, attempt == current else { throw GenerationError.cancelled }
            if batchFallbackModels[request.model] == nil { await refreshModelCatalogue() }
            try Task.checkCancellation()
            guard canUseService, isGenerating, attempt == current else { throw GenerationError.cancelled }
            guard let replacement = batchFallbackModels[request.model] ?? modelCatalogue.fallback(excluding: request.model) else {
                throw GenerationError.modelUnavailable
            }
            batchFallbackModels[request.model] = replacement
            if model == request.model { model = replacement.id }
            // Every image in this batch uses the same replacement, even if KV
            // propagation returns another catalogue revision during the batch.
            let retry = try request.replacingModel(with: replacement)
            return try await service.generate(retry)
        }
    }

    private func receive(_ outcome: Result<ColoringResult, Error>, attempt current: UUID) {
        guard attempt == current, isGenerating else { return }
        defer { persistState() }
        completedCount += 1
        switch outcome {
        case .success(let image):
            if let access = image.access { self.access = access }
            pendingResults.append(image)
            // Start one window at the first success; later arrivals do not reset it.
            if !receivedFirstResult {
                receivedFirstResult = true
                if !revealsImmediately {
                    revealTask = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(5)) }
                        catch { return }
                        guard let self, !Task.isCancelled, self.attempt == current, self.isGenerating else { return }
                        self.revealPendingResults()
                        self.revealTask = nil
                    }
                }
            }
            if hasRevealedResults || revealsImmediately {
                revealPendingResults(save: false)
            }
        case .failure(let error):
            failedCount += 1
            if firstFailure == nil {
                firstFailure = (error as? GenerationError)?.localizedDescription ?? GenerationError.uncertain.localizedDescription
            }
        }
        guard completedCount == activeBatchSize else { return }
        logBatchSummary("completed")
        Task {
            await refreshUnfinishedSheets()
            if resumesAfterBackground && !isInBackground { await enteredForeground() }
        }
        tasks = []
        revealTask?.cancel(); revealTask = nil
        revealPendingResults(save: false)
        if receivedFirstResult {
            if failedCount > 0 {
                batchMessage = "\(readyCount) of \(activeSheetLabel) are ready. \(failedCount) could not finish. " + (firstFailure ?? "")
            }
            phase = .result
        } else {
            phase = .error(activeBatchSize == 1
                           ? "The sheet could not finish. " + (firstFailure ?? "")
                           : "None of the \(activeSheetLabel) could finish. " + (firstFailure ?? ""))
        }
    }

    private func revealPendingResults(save: Bool = true) {
        var seen = Set(hasRevealedResults ? results.compactMap(\.generationID) : [])
        pendingResults = pendingResults.filter { image in
            guard let id = image.generationID else { return true }
            return seen.insert(id).inserted
        }
        guard let first = pendingResults.first else { return }
        if hasRevealedResults {
            // Append in arrival order without moving the selected page.
            results.append(contentsOf: pendingResults)
            if selectedResultID == nil { selectedResultID = first.id }
        } else {
            // Keep the old gallery until the new batch is ready to browse.
            results = pendingResults
            selectedResultID = first.id
            hasRevealedResults = true
        }
        pendingResults = []
        if save { persistState() }
    }

    private func logBatchSummary(_ reason: String) {
        let duration = batchStarted.duration(to: .now).components
        let elapsed = duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000
        diagnostics.record("Batch summary", "\(reason); requested=\(activeBatchSize); succeeded=\(readyCount); failed=\(failedCount); unfinished=\(activeBatchSize - completedCount); elapsedMs=\(elapsed)", batchID: attempt)
    }

    func cancel() {
        resumesAfterBackground = false
        cancel(reason: "user stopped waiting")
    }

    private func cancel(reason: String) {
        catalogueGenerationTask?.cancel(); catalogueGenerationTask = nil
        guard isGenerating else { return }
        logBatchSummary(reason)
        attempt = UUID()
        tasks.forEach { $0.cancel() }; tasks = []
        Task { await refreshUnfinishedSheets() }
        revealTask?.cancel(); revealTask = nil
        revealPendingResults()
        let message = "Stopped waiting. Any sheets already received are still available."
        if receivedFirstResult {
            batchMessage = message; phase = .result
        } else {
            phase = .error(message)
        }
        persistState()
    }
    func enteredBackground() {
        if !isInBackground { recordActivity() }
        isInBackground = true
        if isGenerating {
            resumesAfterBackground = true
            revealsImmediately = true
            logBatchSummary("app entered background; requests retained")
            revealTask?.cancel(); revealTask = nil
            revealPendingResults()
            persistState()
        } else if localSaveFailed {
            // A completed batch has no more arrivals to retry a failed save.
            persistState()
        }
        diagnostics.flush()
    }

    func enteredForeground() async {
        let returningFromBackground = isInBackground
        isInBackground = false
        if returningFromBackground { resetExpiredSessionIfNeeded() }
        recordActivity()
        guard canUseService else { await refreshUnfinishedSheets(); return }
        // Catalogue loading must not hold up polling of already-submitted jobs.
        Task { await refreshModelCatalogue() }
        if localSaveFailed { persistState() }
        let interruptedAttempt = attempt
        if returningFromBackground && isGenerating {
            isRecovering = true
            revealsImmediately = true
            revealTask?.cancel(); revealTask = nil
            revealPendingResults()
            diagnostics.record("App foreground", "resuming existing checks; requested=\(activeBatchSize); ready=\(readyCount)", batchID: interruptedAttempt)
            diagnostics.flush()
            await service.resumePolling()
        }
        await refreshUnfinishedSheets()
        guard attempt == interruptedAttempt, resumesAfterBackground else { return }
        if isGenerating {
            // Keep the original upload/poll tasks and counters. Starting a new
            // recovery here would cancel submissions which are still in flight.
            persistState()
            return
        }
        resumesAfterBackground = false
        let pending = unfinishedSheets.filter { entry in
            if let recoveringIDs { return recoveringIDs.contains(entry.id) }
            return generationBatchID != nil && entry.batchID == generationBatchID
        }
        // Before the first new sheet arrives, the gallery still belongs to the
        // previous batch. Preserve replacement versus append across every unlock.
        recover(pending, appending: hasRevealedResults)
        persistState()
    }

    private func recordActivity() {
        lastActiveAt = now()
        defaults.set(lastActiveAt, forKey: Self.sessionActivityKey)
    }

    private var sessionHasExpired: Bool {
        lastActiveAt.map { now().timeIntervalSince($0) >= Self.sessionTimeout } ?? false
    }

    private func resetExpiredSessionIfNeeded() {
        guard sessionHasExpired else { return }
        // If clearing the snapshot fails, a quick relaunch must still ignore it.
        defaults.set(true, forKey: Self.discardGalleryKey)
        // Stop local waits and ignore late callbacks. Service recovery IDs remain
        // available for an explicit check; opening the app starts no new requests.
        attempt = UUID()
        tasks.forEach { $0.cancel() }; tasks = []
        revealTask?.cancel(); revealTask = nil
        results = []; pendingResults = []
        selectedResultID = nil
        resumesAfterBackground = false; recoveringIDs = nil; generationBatchID = nil
        hasRevealedResults = false; receivedFirstResult = false; revealsImmediately = false
        completedCount = 0; failedCount = 0; activeBatchSize = 0
        isRecovering = false; firstFailure = nil; batchMessage = nil
        description = ""
        showsConsent = false; consentForRecovery = false
        phase = .idle
        sessionID = UUID()
        persistState()
    }

    func refreshUsage() async {
        guard canUseService else { return }
        // The gallery total needs refreshed estimates for every provider, not
        // only the selected fal image. Reads never submit another generation.
        let saved = results.compactMap { sheet in sheet.generationID.map { (sheet.id, $0) } }
        var updated = false
        for (sheetID, generationID) in saved {
            guard canUseService, !Task.isCancelled else { break }
            do {
                guard let metrics = try await service.generationMetrics(generationID), canUseService,
                      let index = results.firstIndex(where: { $0.id == sheetID }) else { continue }
                // Preserve usable saved evidence when the latest read is incomplete.
                if metrics.estimatedTotalUsd == nil, results[index].metrics?.estimatedTotalUsd != nil { continue }
                results[index].metrics = metrics
                updated = true
            } catch { /* Keep saved estimates if a read-only lookup fails. */ }
        }
        if updated { persistState() }
    }

    func refreshUnfinishedSheets() async {
        let currentAttempt = attempt
        let entries = await service.pendingGenerations()
        guard !deletionPending, currentAttempt == attempt else { return }
        let displayed = Set(results.compactMap(\.generationID))
        unfinishedSheets = entries.filter { !displayed.contains($0.id) }
    }

    func recoverUnfinishedSheets() {
        guard !deletionPending else { return }
        guard canUseService else { consentForRecovery = true; showsConsent = true; return }
        resumesAfterBackground = false
        recover(unfinishedSheets, appending: true)
    }

    private func recover(_ entries: [PendingGeneration], appending: Bool) {
        guard !isGenerating, canUseService else { return }
        let displayed = Set(appending ? results.compactMap(\.generationID) : [])
        var seen = displayed
        let pending = entries.filter { seen.insert($0.id).inserted }
        guard !pending.isEmpty else { return }
        recoveringIDs = Set(pending.map(\.id))
        phase = .generating
        isRecovering = true
        revealsImmediately = true
        activeBatchSize = pending.count
        completedCount = 0; failedCount = 0; batchMessage = nil
        receivedFirstResult = false; firstFailure = nil
        revealTask?.cancel(); revealTask = nil
        pendingResults = []; hasRevealedResults = appending
        let current = UUID(); attempt = current
        batchStarted = .now
        persistState()
        diagnostics.record("Batch", "recovery started; requested=\(activeBatchSize); mode=\(isMock ? "mock" : "live")", batchID: current)
        tasks = pending.map { entry in
            Task { [weak self, service] in
                let outcome: Result<ColoringResult, Error>
                do { outcome = .success(try await DiagnosticContext.$batchID.withValue(current) { try await service.recoverPending(entry) }) }
                catch { outcome = .failure(error) }
                guard !Task.isCancelled else { return }
                self?.receive(outcome, attempt: current)
            }
        }
    }
}
