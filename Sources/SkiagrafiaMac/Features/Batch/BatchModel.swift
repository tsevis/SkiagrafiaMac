import AppKit
import Combine
import Foundation

@MainActor
final class BatchModel: ObservableObject {
    @Published private(set) var inputDirectoryURL: URL?
    @Published private(set) var imageURLs: [URL] = []
    @Published private(set) var selectedSourceURLs: Set<URL> = []
    @Published private(set) var excludedLabelsBySource: [URL: Set<String>] = [:]
    @Published private(set) var selectionPoliciesBySource: [URL: [String: BatchInstanceSelection]] = [:]
    @Published private(set) var knowledgePackURL: URL?
    @Published var confirmedLabels: [String] = []
    @Published private(set) var selectionRequest = ""
    @Published var labelDraft = ""
    @Published var outputMode: EngineOutputMode = .vectorAndBitmap
    @Published private(set) var selectedPresetID: String?
    @Published var processingOptions = EngineProcessingOptions()
    @Published private(set) var availableTemplates: [EngineTemplate] = []
    /// What the most recently adopted template asked for and this app does not
    /// apply. Shown rather than swallowed.
    @Published private(set) var appliedTemplateUnsupported: [EngineTemplateUnsupportedSetting] = []
    /// Which folder panel the workspace is asking for, if any.
    ///
    /// One value rather than two booleans, because SwiftUI presents only one
    /// `fileImporter` per view: the second modifier shadowed the first, so
    /// "Choose Folder…" set a flag nothing was listening to.
    ///
    /// It outlives the panel. Clearing it is the completion handler's job,
    /// not the dismissal's -- see `isChoosingFolder`.
    @Published private(set) var pendingFolderImport: BatchFolderImport?
    /// Whether the folder panel is on screen.
    ///
    /// Separate from `pendingFolderImport` because SwiftUI clears an
    /// importer's presentation binding when the panel closes, and does so
    /// before delivering the result. One value could not both dismiss the
    /// panel and still say what it had been opened for, so the completion
    /// handler read nil and dropped the chosen folder.
    @Published var isChoosingFolder = false
    @Published private(set) var phase: BatchPhase = .empty
    @Published private(set) var engineReadiness: EngineReadiness = .unknown
    @Published private(set) var batchStatus: EngineBatchStatus?
    @Published private(set) var outputDirectoryURL: URL?
    @Published private(set) var liveMetrics: BatchLiveMetrics?
    /// Warnings emitted during the current attempt, in arrival order.
    @Published private(set) var runWarnings: [String] = []
    /// Why the template list is empty, when the reason is a failed read rather
    /// than an absence of templates.
    @Published private(set) var templatesError: String?
    /// Set when a Domain Guide is present in the reviewed folder but was not
    /// usable. Distinct from simply having no guide.
    @Published private(set) var domainGuideWarning: String?
    @Published private(set) var recentBatchOutputURLs: [URL] = []
    @Published private(set) var folderAuthorizationMessage: String?
    @Published private(set) var hasRestorableAuthorizedBatch = false

    private let engineProvider: @Sendable () -> any EngineClient
    private let setupStatusDeadline: TimeInterval
    private let folderAuthorizations: FolderAuthorizationStore
    private var inputFolderAccess: SecurityScopedFolderAccess?
    let resultsFolder: ResultsFolderAccess
    private var restoredBatchFolderAccess: SecurityScopedFolderAccess?
    private var activeEngine: (any EngineClient)?
    private var activeRequestID: UUID?
    private var setupStatusRequestID: UUID?
    private var runStartedAt: Date?
    /// Jobs already terminal when the current attempt began. Subtracted from
    /// the helper's whole-batch counters so a resume or retry measures its own
    /// work rather than an earlier attempt's.
    private var finishedBeforeRun = 0

    init(
        engineProvider: @escaping @Sendable () -> any EngineClient,
        folderAuthorizations: FolderAuthorizationStore = FolderAuthorizationStore(),
        resultsFolder: ResultsFolderAccess? = nil,
        setupStatusDeadline: TimeInterval = WorkspaceModel.defaultSetupStatusDeadline
    ) {
        self.engineProvider = engineProvider
        self.folderAuthorizations = folderAuthorizations
        self.setupStatusDeadline = setupStatusDeadline
        self.resultsFolder = resultsFolder ?? ResultsFolderAccess(authorizations: folderAuthorizations)
        recentBatchOutputURLs = BatchRecentHistoryStore.load()
        hasRestorableAuthorizedBatch = folderAuthorizations.hasAuthorization(for: .lastRestoredBatchFolder)
    }

    var canStart: Bool {
        inputDirectoryURL != nil
            && !selectedSourceURLs.isEmpty
            && !confirmedLabels.isEmpty
            && !phase.isWorking
            && engineReadiness.allowsProcessing
    }

    var canResume: Bool {
        outputDirectoryURL != nil
            && (batchStatus?.remaining ?? 0) > 0
            && !phase.isWorking
            && engineReadiness.allowsProcessing
    }

    var canValidateOutputs: Bool {
        outputDirectoryURL != nil
            && (batchStatus?.completed ?? 0) > 0
            && !phase.isWorking
            && engineReadiness.allowsProcessing
    }

    var canRetry: Bool {
        outputDirectoryURL != nil
            && (batchStatus?.failed ?? 0) > 0
            && !phase.isWorking
            && engineReadiness.allowsProcessing
    }

    var canCancel: Bool {
        phase.isWorking && activeRequestID != nil
    }

    var selectedImageURLs: [URL] {
        imageURLs.filter(selectedSourceURLs.contains)
    }

    /// The exact, reviewed exclusions sent to the local helper. Ordering stays
    /// aligned with the confirmed labels, which also keeps manifests stable.
    var batchTriageDecisions: [BatchTriageDecision] {
        selectedImageURLs.compactMap { sourceURL in
            let excluded = confirmedLabels.filter(excludedLabels(for: sourceURL).contains)
            let policies = confirmedLabels.compactMap { label -> BatchLabelSelectionPolicy? in
                guard !excluded.contains(label),
                      let selection = selectionPoliciesBySource[sourceURL.standardizedFileURL]?[label],
                      selection != .all else {
                    return nil
                }
                return BatchLabelSelectionPolicy(label: label, selection: selection)
            }
            guard !excluded.isEmpty || !policies.isEmpty else { return nil }
            return BatchTriageDecision(
                sourceURL: sourceURL,
                excludedLabels: excluded,
                selectionPolicies: policies
            )
        }
    }

    func excludedLabels(for sourceURL: URL) -> Set<String> {
        excludedLabelsBySource[sourceURL.standardizedFileURL] ?? []
    }

    func selection(for label: String, sourceURL: URL) -> BatchInstanceSelection {
        selectionPoliciesBySource[sourceURL.standardizedFileURL]?[label] ?? .all
    }

    func requestFolderImport() {
        requestFolderPanel(.inputFolder)
    }

    func requestExistingBatchImport() {
        requestFolderPanel(.existingBatch)
    }

    func requestResultsFolderImport() {
        requestFolderPanel(.resultsFolder)
    }

    private func requestFolderPanel(_ kind: BatchFolderImport) {
        pendingFolderImport = kind
        isChoosingFolder = true
    }

    /// The folder panel closed. Called from the importer's presentation
    /// binding, which SwiftUI drives itself -- before the result arrives, so
    /// this must not forget what the panel was for.
    func folderPanelDidDismiss() {
        isChoosingFolder = false
    }

    /// Handles what the folder panel returned.
    ///
    /// The branch lives here rather than in the view so that the order in
    /// which SwiftUI dismisses the panel and delivers its result is something
    /// a test can state.
    func completeFolderImport(with result: Result<[URL], any Error>) {
        let requested = pendingFolderImport
        pendingFolderImport = nil
        isChoosingFolder = false
        guard case let .success(urls) = result, let url = urls.first else { return }
        switch requested {
        case .inputFolder:
            loadFolder(from: url)
        case .existingBatch:
            restoreBatch(from: url)
        case .resultsFolder:
            resultsFolder.choose(url)
        case nil:
            break
        }
    }

    func loadFolder(from url: URL) {
        let access = SecurityScopedFolderAccess(url)
        loadFolder(from: access, saveAuthorization: true)
    }

    /// Restores only a folder the user previously selected through the native
    /// picker. It never scans arbitrary paths saved in a batch manifest.
    func restoreLastAuthorizedInputFolderIfAvailable() {
        guard inputDirectoryURL == nil,
              let access = folderAuthorizations.access(for: .lastBatchInputFolder) else {
            return
        }
        loadFolder(from: access, saveAuthorization: false)
    }

    func restoreLastAuthorizedBatchIfAvailable() {
        guard let access = folderAuthorizations.access(for: .lastRestoredBatchFolder) else {
            hasRestorableAuthorizedBatch = false
            return
        }
        restoreBatch(from: access, saveAuthorization: false)
    }

    private func loadFolder(from access: SecurityScopedFolderAccess, saveAuthorization: Bool) {
        // A running helper keeps working on the batch it was given. Replacing
        // the state under it would arm Start for a second one beside it.
        guard !phase.isWorking else { return }
        let url = access.url
        guard url.isFileURL else {
            phase = .failed(message: "The selected batch folder must be local.")
            return
        }

        do {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else {
                phase = .failed(message: "The selected batch input is not a folder.")
                return
            }

            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
            let options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
            let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: Array(keys),
                options: options
            )
            let supportedExtensions: Set<String> = ["png", "jpg", "jpeg", "tif", "tiff", "bmp", "webp"]
            var discovered: [URL] = []
            while let candidate = enumerator?.nextObject() as? URL {
                let candidateValues = try candidate.resourceValues(forKeys: keys)
                guard candidateValues.isRegularFile == true, candidateValues.isSymbolicLink != true else {
                    continue
                }
                if supportedExtensions.contains(candidate.pathExtension.lowercased()) {
                    discovered.append(candidate.standardizedFileURL)
                }
            }
            discovered.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            guard !discovered.isEmpty else {
                inputDirectoryURL = url.standardizedFileURL
                imageURLs = []
                selectedSourceURLs = []
                excludedLabelsBySource = [:]
                selectionPoliciesBySource = [:]
                knowledgePackURL = DomainGuideDiscovery.discoveredKnowledgePack(in: url)
                confirmedLabels = []
                selectionRequest = ""
                batchStatus = nil
                outputDirectoryURL = nil
                liveMetrics = nil
                runStartedAt = nil
                phase = .failed(message: "No supported local images were found in that folder.")
                return
            }

            inputFolderAccess = access
            saveInputAuthorizationIfNeeded(url, shouldSave: saveAuthorization)
            inputDirectoryURL = url.standardizedFileURL
            imageURLs = discovered
            selectedSourceURLs = Set(discovered)
            excludedLabelsBySource = [:]
            selectionPoliciesBySource = [:]
            let guide = DomainGuideDiscovery.lookup(in: url)
            knowledgePackURL = guide.url
            domainGuideWarning = guide.unreadableReason
            confirmedLabels = []
            selectionRequest = ""
            batchStatus = nil
            outputDirectoryURL = nil
            liveMetrics = nil
            runStartedAt = nil
            phase = .ready(imageCount: discovered.count)
        } catch {
            phase = .failed(message: "Could not read the selected local folder: \(error.localizedDescription)")
        }
    }

    /// Restores only the native helper's durable manifest. The helper repeats
    /// its own path and output checks before any resumed processing begins.
    func restoreBatch(from url: URL) {
        let access = SecurityScopedFolderAccess(url)
        restoreBatch(from: access, saveAuthorization: true)
    }

    private func restoreBatch(from access: SecurityScopedFolderAccess, saveAuthorization: Bool) {
        guard !phase.isWorking else { return }
        let url = access.url
        guard url.isFileURL else {
            phase = .failed(message: "The selected batch folder must be local.")
            return
        }

        do {
            // Reading and validating the manifest is pure work; this method
            // only applies what it produced.
            let restored = try RestoredBatch(directory: url)

            inputDirectoryURL = restored.inputDirectoryURL
            restoredBatchFolderAccess = access
            saveRestoredBatchAuthorizationIfNeeded(url, shouldSave: saveAuthorization)
            imageURLs = restored.imageURLs
            selectedSourceURLs = Set(restored.imageURLs)
            excludedLabelsBySource = restored.exclusionsBySource
            selectionPoliciesBySource = restored.selectionPoliciesBySource
            knowledgePackURL = restored.knowledgePackURL
            confirmedLabels = restored.confirmedLabels
            selectionRequest = restored.selectionRequest
            labelDraft = ""
            outputDirectoryURL = restored.outputDirectory
            batchStatus = restored.status
            liveMetrics = nil
            runStartedAt = nil
            if restored.status.remaining > 0 {
                // A manifest whose jobs are all still pending was never
                // started, and "Batch cancelled" claims an event that did not
                // happen. Both are resumable, which is why they shared a case.
                let neverStarted = restored.status.jobs.allSatisfy { $0.status == .pending }
                phase = neverStarted
                    ? .restored(remaining: restored.status.remaining)
                    : .cancelled
            } else {
                phase = .completed(
                    message: """
                    Loaded local batch: \(restored.completed) complete, \
                    \(restored.failed) failed, \(restored.skipped) skipped
                    """
                )
            }
        } catch {
            // Everything below described the batch that was loaded before this
            // attempt. Leaving it in place put a failure message above another
            // batch's job table, with Resume, Retry and Validate still armed
            // and acting on it.
            clearPreviousRun()
            imageURLs = []
            selectedSourceURLs = []
            excludedLabelsBySource = [:]
            selectionPoliciesBySource = [:]
            confirmedLabels = []
            selectionRequest = ""
            knowledgePackURL = nil
            outputDirectoryURL = nil
            restoredBatchFolderAccess = nil
            phase = .failed(
                message: "Could not read this native batch state: \(error.localizedDescription)"
            )
        }
    }

    func addConfirmedLabel() {
        let label = labelDraft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !label.isEmpty, !confirmedLabels.contains(label), !phase.isWorking else {
            return
        }
        confirmedLabels.append(label)
        labelDraft = ""
        clearPreviousRun()
    }

    func updateSelectionRequest(_ proposed: String) {
        let normalized = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized != selectionRequest, !phase.isWorking else { return }
        selectionRequest = normalized
        clearPreviousRun()
    }

    func removeConfirmedLabel(_ label: String) {
        guard !phase.isWorking else { return }
        confirmedLabels.removeAll { $0 == label }
        for sourceURL in Array(excludedLabelsBySource.keys) {
            excludedLabelsBySource[sourceURL]?.remove(label)
            if excludedLabelsBySource[sourceURL]?.isEmpty == true {
                excludedLabelsBySource.removeValue(forKey: sourceURL)
            }
        }
        for sourceURL in Array(selectionPoliciesBySource.keys) {
            selectionPoliciesBySource[sourceURL]?.removeValue(forKey: label)
            if selectionPoliciesBySource[sourceURL]?.isEmpty == true {
                selectionPoliciesBySource.removeValue(forKey: sourceURL)
            }
        }
        clearPreviousRun()
    }

    func toggleSourceSelection(_ sourceURL: URL) {
        guard !phase.isWorking, imageURLs.contains(sourceURL) else { return }
        if selectedSourceURLs.contains(sourceURL) {
            selectedSourceURLs.remove(sourceURL)
        } else {
            selectedSourceURLs.insert(sourceURL)
        }
        clearPreviousRun()
    }

    func toggleLabelExclusion(_ label: String, for sourceURL: URL) {
        let normalizedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedSource = sourceURL.standardizedFileURL
        guard !phase.isWorking,
              imageURLs.contains(normalizedSource),
              selectedSourceURLs.contains(normalizedSource),
              confirmedLabels.contains(normalizedLabel) else {
            return
        }

        var exclusions = excludedLabelsBySource[normalizedSource] ?? []
        if exclusions.contains(normalizedLabel) {
            exclusions.remove(normalizedLabel)
        } else {
            exclusions.insert(normalizedLabel)
        }
        if exclusions.isEmpty {
            excludedLabelsBySource.removeValue(forKey: normalizedSource)
        } else {
            excludedLabelsBySource[normalizedSource] = exclusions
        }
        clearPreviousRun()
    }

    func setSelection(
        _ selection: BatchInstanceSelection,
        for label: String,
        sourceURL: URL
    ) {
        let normalizedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedSource = sourceURL.standardizedFileURL
        guard !phase.isWorking,
              imageURLs.contains(normalizedSource),
              selectedSourceURLs.contains(normalizedSource),
              confirmedLabels.contains(normalizedLabel),
              !excludedLabels(for: normalizedSource).contains(normalizedLabel) else {
            return
        }

        var policies = selectionPoliciesBySource[normalizedSource] ?? [:]
        if selection == .all {
            policies.removeValue(forKey: normalizedLabel)
        } else {
            policies[normalizedLabel] = selection
        }
        if policies.isEmpty {
            selectionPoliciesBySource.removeValue(forKey: normalizedSource)
        } else {
            selectionPoliciesBySource[normalizedSource] = policies
        }
        clearPreviousRun()
    }

    /// Presets the local engine reported during its read-only preflight.
    var availablePresets: [EnginePreset] {
        switch engineReadiness {
        case let .ready(status), let .needsAttention(status):
            return status.presets
        default:
            return []
        }
    }

    /// Adopt a bundled preset, or return to the folder's own guide.
    ///
    /// The preset's wording is placed in the selection request rather than
    /// applied behind it, so the person can read and edit what it asks for.
    func selectPreset(_ presetID: String?) {
        guard !phase.isWorking else { return }
        selectedPresetID = presetID
        guard let presetID,
              let preset = availablePresets.first(where: { $0.id == presetID }) else { return }
        updateSelectionRequest(preset.selectionRequest)
    }

    /// Adopt a template saved in the local Python application.
    ///
    /// Everything the template carries and this app understands is applied at
    /// once, and whatever it asks for that cannot be applied is recorded for
    /// the view to show. The reviewed folder and its per-image Triage are
    /// untouched: a template proposes settings, not decisions about images.
    func adopt(_ template: EngineTemplate) {
        guard !phase.isWorking else { return }
        // Cleared first: clearPreviousRun() drops the previous template's
        // unsupported list, and this template's must survive it.
        clearPreviousRun()
        confirmedLabels = template.confirmedLabels
        updateSelectionRequest(template.selectionRequest)
        outputMode = template.outputMode
        processingOptions = template.processingOptions
        // A preset chosen earlier would otherwise still supply the vocabulary
        // for this template's labels, silently and without appearing in the
        // unsupported list the UI promises will surface exactly this.
        if selectedPresetID != nil {
            selectedPresetID = nil
            appliedTemplateUnsupported = template.unsupported + [
                EngineTemplateUnsupportedSetting(
                    setting: "presetID",
                    reason: "The Domain Guide preset selected earlier was cleared, because a template carries its own vocabulary."
                )
            ]
        } else {
            appliedTemplateUnsupported = template.unsupported
        }
    }

    /// Read the templates on disk. Read-only: nothing is written or removed.
    func refreshTemplates() {
        let requestID = UUID()
        let engine = engineProvider()
        Task { [weak self, engine] in
            var found: [EngineTemplate] = []
            do {
                for try await event in engine.templates(id: requestID) {
                    if !event.templates.isEmpty { found = event.templates }
                }
            } catch {
                // Not a batch failure, so the run is not stopped -- but the
                // preflight does not cover this: a helper can be ready and
                // still fail `templates`, which left the picker permanently
                // empty with nothing said.
                await MainActor.run { [weak self] in
                    self?.availableTemplates = []
                    self?.templatesError = "Could not read the saved batch templates: "
                        + error.localizedDescription
                }
                return
            }
            await MainActor.run { [weak self] in
                self?.availableTemplates = found
                self?.templatesError = nil
            }
        }
    }

    func refreshEngineStatus() {
        guard setupStatusRequestID == nil else { return }
        let requestID = UUID()
        let engine = engineProvider()
        setupStatusRequestID = requestID
        engineReadiness = .checking

        // A helper that answers nothing at all would otherwise leave the view
        // in `.checking` with no message and no way forward.
        let deadline = Task { [weak self, engine, setupStatusDeadline] in
            try? await Task.sleep(nanoseconds: UInt64(setupStatusDeadline * 1_000_000_000))
            guard !Task.isCancelled,
                  let self,
                  self.setupStatusRequestID == requestID else { return }
            self.setupStatusRequestID = nil
            engine.cancel(requestID)
            self.engineReadiness = .unavailable(
                """
                The local engine preflight did not answer within \
                \(max(1, Int(setupStatusDeadline.rounded()))) seconds.
                """
            )
        }

        Task { [engine] in
            defer { deadline.cancel() }
            do {
                for try await event in engine.setupStatus(id: requestID) {
                    guard setupStatusRequestID == requestID else { return }
                    applySetupStatus(event)
                }
                finishSetupStatusIfNeeded(for: requestID)
            } catch {
                guard setupStatusRequestID == requestID else { return }
                setupStatusRequestID = nil
                engineReadiness = .unavailable(error.localizedDescription)
            }
        }
    }

    func start() {
        guard let inputDirectoryURL, canStart else { return }
        do {
            let outputDirectory = try makeOutputDirectory()
            outputDirectoryURL = outputDirectory
            rememberRecentBatch(outputDirectory)
            start(
                request: BatchStartRequest(
                    inputDirectoryURL: inputDirectoryURL,
                    sourceURLs: selectedImageURLs,
                    confirmedLabels: confirmedLabels,
                    selectionRequest: selectionRequest,
                    knowledgePackURL: selectedPresetID == nil ? knowledgePackURL : nil,
                    triageDecisions: batchTriageDecisions,
                    outputMode: outputMode,
                    presetID: selectedPresetID,
                    processingOptions: processingOptions,
                    outputDirectory: outputDirectory
                ),
                message: "Staging reviewed local images"
            )
        } catch {
            phase = .failed(message: "Could not prepare the local batch output folder: \(error.localizedDescription)")
        }
    }

    func resume() {
        guard let outputDirectoryURL, canResume || canValidateOutputs else { return }
        let requestID = UUID()
        let engine = engineProvider()
        activeEngine = engine
        activeRequestID = requestID
        beginMetricsRun()
        phase = .running(
            progress: 0,
            message: canResume
                ? "Resuming unfinished local images"
                : "Validating the recorded local outputs"
        )
        Task { [engine] in
            do {
                let request = BatchResumeRequest(outputDirectory: outputDirectoryURL)
                for try await event in engine.batchResume(request, id: requestID) {
                    guard activeRequestID == requestID else { return }
                    apply(event)
                }
                finishStreamIfNeeded(for: requestID)
            } catch {
                fail(error, for: requestID)
            }
        }
    }

    func retryFailed() {
        guard let outputDirectoryURL, canRetry else { return }
        let failedJobIDs = batchStatus?.jobs
            .filter { $0.status == .failed }
            .map(\.id) ?? []
        guard !failedJobIDs.isEmpty else { return }

        let requestID = UUID()
        let engine = engineProvider()
        activeEngine = engine
        activeRequestID = requestID
        beginMetricsRun()
        phase = .running(progress: 0, message: "Retrying failed local images")
        Task { [engine] in
            do {
                let request = BatchRetryRequest(outputDirectory: outputDirectoryURL, jobIDs: failedJobIDs)
                for try await event in engine.batchRetry(request, id: requestID) {
                    guard activeRequestID == requestID else { return }
                    apply(event)
                }
                finishStreamIfNeeded(for: requestID)
            } catch {
                fail(error, for: requestID)
            }
        }
    }

    func cancel() {
        guard let activeRequestID else { return }
        activeEngine?.cancel(activeRequestID)
    }

    func revealOutputs() {
        guard let outputDirectoryURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([outputDirectoryURL])
    }

    func openRecentBatch(_ outputDirectory: URL) {
        restoreBatch(from: outputDirectory)
    }

    func forgetRecentBatch(_ outputDirectory: URL) {
        recentBatchOutputURLs.removeAll { $0.standardizedFileURL == outputDirectory.standardizedFileURL }
        BatchRecentHistoryStore.save(recentBatchOutputURLs)
    }

    private func saveInputAuthorizationIfNeeded(_ url: URL, shouldSave: Bool) {
        guard shouldSave else { return }
        do {
            try folderAuthorizations.save(url, for: .lastBatchInputFolder, readOnly: true)
            folderAuthorizationMessage = nil
        } catch {
            folderAuthorizationMessage = "Folder access is available for this session, but could not be saved for a later resume: \(error.localizedDescription)"
        }
    }

    private func saveRestoredBatchAuthorizationIfNeeded(_ url: URL, shouldSave: Bool) {
        guard shouldSave else { return }
        do {
            try folderAuthorizations.save(url, for: .lastRestoredBatchFolder, readOnly: false)
            hasRestorableAuthorizedBatch = true
            folderAuthorizationMessage = nil
        } catch {
            folderAuthorizationMessage = "Batch access is available for this session, but could not be saved for a later resume: \(error.localizedDescription)"
        }
    }

    private func start(request: BatchStartRequest, message: String) {
        let requestID = UUID()
        let engine = engineProvider()
        activeEngine = engine
        activeRequestID = requestID
        batchStatus = nil
        beginMetricsRun()
        phase = .running(progress: 0, message: message)
        Task { [engine] in
            do {
                for try await event in engine.batchStart(request, id: requestID) {
                    guard activeRequestID == requestID else { return }
                    apply(event)
                }
                finishStreamIfNeeded(for: requestID)
            } catch {
                fail(error, for: requestID)
            }
        }
    }

    private func apply(_ event: EngineEvent) {
        if let status = event.batchStatus {
            batchStatus = status
            outputDirectoryURL = status.outputDirectory
            refreshLiveMetrics(for: status)
        }
        switch event.kind {
        case .started, .progress:
            phase = .running(progress: event.fractionCompleted, message: event.message)
        case .completed:
            clearActiveRequest()
            phase = .completed(message: event.message)
        case .cancelled:
            clearActiveRequest()
            phase = .cancelled
        case .failed:
            clearActiveRequest()
            phase = .failed(message: event.message)
        case .warning:
            // Per-image warnings the helper sends as they happen. The job
            // record carries them too; this keeps the live stream honest.
            runWarnings.append(event.message)
        case .candidates, .layers:
            break
        case .unknown:
            // A kind added by a newer helper. Ignored deliberately: it is not
            // terminal, so the run continues and its terminal event still
            // arrives.
            break
        }
    }

    private func applySetupStatus(_ event: EngineEvent) {
        switch event.kind {
        case .completed:
            guard let status = event.setupStatus else {
                engineReadiness = .unavailable("The local helper did not return setup status.")
                setupStatusRequestID = nil
                return
            }
            setupStatusRequestID = nil
            engineReadiness = status.isReady ? .ready(status) : .needsAttention(status)
        case .failed:
            setupStatusRequestID = nil
            engineReadiness = .unavailable(event.message)
        case .started, .progress, .candidates, .layers, .warning, .cancelled, .unknown:
            break
        }
    }

    private func finishSetupStatusIfNeeded(for requestID: UUID) {
        guard setupStatusRequestID == requestID else { return }
        setupStatusRequestID = nil
        engineReadiness = .unavailable("The local helper did not finish its setup check.")
    }

    private func finishStreamIfNeeded(for requestID: UUID) {
        guard activeRequestID == requestID else { return }
        clearActiveRequest()
        if phase.isWorking {
            phase = .failed(message: "The local batch helper ended without a terminal event.")
        }
    }

    private func fail(_ error: Error, for requestID: UUID) {
        guard activeRequestID == requestID else { return }
        clearActiveRequest()
        phase = .failed(message: error.localizedDescription)
    }

    private func clearActiveRequest() {
        activeRequestID = nil
        activeEngine = nil
    }

    func canRevealOutputs(for job: EngineBatchJob) -> Bool {
        guard let outputDirectory = job.outputs?.outputDirectory else { return false }
        return isSafeLocalOutputDirectory(outputDirectory)
    }

    func revealOutputs(for job: EngineBatchJob) {
        guard let outputDirectory = job.outputs?.outputDirectory,
              isSafeLocalOutputDirectory(outputDirectory) else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([outputDirectory])
    }

    private func clearPreviousRun() {
        batchStatus = nil
        outputDirectoryURL = nil
        liveMetrics = nil
        runStartedAt = nil
        finishedBeforeRun = 0
        // Listed the settings of a template that no longer describes this
        // configuration, and kept doing so after the folder changed.
        appliedTemplateUnsupported = []
        if !imageURLs.isEmpty {
            phase = .ready(imageCount: selectedSourceURLs.count)
        }
    }

    private func beginMetricsRun(now: Date = .now) {
        runStartedAt = now
        liveMetrics = nil
        runWarnings = []
        finishedBeforeRun = (batchStatus?.completed ?? 0) + (batchStatus?.failed ?? 0)
    }

    private func refreshLiveMetrics(for status: EngineBatchStatus, now: Date = .now) {
        guard let runStartedAt else {
            liveMetrics = nil
            return
        }
        liveMetrics = BatchLiveMetrics(
            status: status,
            startedAt: runStartedAt,
            now: now,
            finishedBeforeRun: finishedBeforeRun
        )
    }

    private func isSafeLocalOutputDirectory(_ candidate: URL) -> Bool {
        guard let batchRoot = outputDirectoryURL else {
            return false
        }
        return BatchOutputSafety.isAccessibleLocalDirectory(candidate, within: batchRoot)
    }


    private func rememberRecentBatch(_ outputDirectory: URL) {
        guard outputDirectory.isFileURL else { return }
        let standardURL = outputDirectory.standardizedFileURL
        recentBatchOutputURLs.removeAll { $0.standardizedFileURL == standardURL }
        recentBatchOutputURLs.insert(standardURL, at: 0)
        recentBatchOutputURLs = Array(
            recentBatchOutputURLs.prefix(BatchRecentHistoryStore.maximumEntries)
        )
        BatchRecentHistoryStore.save(recentBatchOutputURLs)
    }


    private func makeOutputDirectory() throws -> URL {
        let root = try OutputLocation.resolve(configured: resultsFolder.current())
        return try OutputLocation.directory(in: root, shelf: .batch, named: "batch-\(UUID().uuidString)")
    }
}

