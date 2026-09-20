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
    @Published var isImportingFolder = false
    @Published var isRestoringBatch = false
    @Published private(set) var phase: BatchPhase = .empty
    @Published private(set) var engineReadiness: EngineReadiness = .unknown
    @Published private(set) var batchStatus: EngineBatchStatus?
    @Published private(set) var outputDirectoryURL: URL?
    @Published private(set) var liveMetrics: BatchLiveMetrics?
    @Published private(set) var recentBatchOutputURLs: [URL] = []
    @Published private(set) var folderAuthorizationMessage: String?
    @Published private(set) var hasRestorableAuthorizedBatch = false

    private let engineProvider: @Sendable () -> any EngineClient
    private let setupStatusDeadline: TimeInterval
    private let folderAuthorizations: FolderAuthorizationStore
    private var inputFolderAccess: SecurityScopedFolderAccess?
    private var restoredBatchFolderAccess: SecurityScopedFolderAccess?
    private var activeEngine: (any EngineClient)?
    private var activeRequestID: UUID?
    private var setupStatusRequestID: UUID?
    private var runStartedAt: Date?
    private static let recentBatchDefaultsKey = "recentBatchOutputDirectories"
    private static let maximumRecentBatches = 8

    init(
        engineProvider: @escaping @Sendable () -> any EngineClient,
        folderAuthorizations: FolderAuthorizationStore = FolderAuthorizationStore(),
        setupStatusDeadline: TimeInterval = WorkspaceModel.defaultSetupStatusDeadline
    ) {
        self.engineProvider = engineProvider
        self.folderAuthorizations = folderAuthorizations
        self.setupStatusDeadline = setupStatusDeadline
        recentBatchOutputURLs = Self.loadRecentBatchURLs()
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
        isImportingFolder = true
    }

    func requestExistingBatchImport() {
        isRestoringBatch = true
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
                knowledgePackURL = Self.discoveredKnowledgePack(in: url)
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
            knowledgePackURL = Self.discoveredKnowledgePack(in: url)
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
        let url = access.url
        guard url.isFileURL else {
            phase = .failed(message: "The selected batch folder must be local.")
            return
        }

        do {
            let stateURL = url.appendingPathComponent("native-batch-state.json")
            let state = try JSONDecoder().decode(PersistedBatchState.self, from: Data(contentsOf: stateURL))
            let outputDirectory = url.standardizedFileURL
            guard state.version == 1,
                  state.outputDirectory.standardizedFileURL == outputDirectory,
                  state.inputDirectoryURL.isFileURL,
                  !state.jobs.isEmpty,
                  state.jobs.allSatisfy({ $0.sourceURL.isFileURL }),
                  state.knowledgePackURL.map({ Self.isAccessibleLocalFile($0, within: outputDirectory) }) ?? true else {
                throw BatchRestoreError.invalidState
            }

            let labels = state.confirmedLabels
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
                .reduce(into: [String]()) { labels, label in
                    if !labels.contains(label) {
                        labels.append(label)
                    }
                }
            guard !labels.isEmpty else {
                throw BatchRestoreError.invalidState
            }

            let exclusionsBySource = try state.jobs.reduce(into: [URL: Set<String>]()) { result, job in
                let exclusions = Set(
                    (job.excludedLabels ?? []).map {
                        $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    }.filter { !$0.isEmpty }
                )
                guard exclusions.isSubset(of: Set(labels)) else {
                    throw BatchRestoreError.invalidState
                }
                if !exclusions.isEmpty {
                    result[job.sourceURL.standardizedFileURL] = exclusions
                }
            }
            let selectionPoliciesBySource = try state.jobs.reduce(into: [URL: [String: BatchInstanceSelection]]()) { result, job in
                let sourceURL = job.sourceURL.standardizedFileURL
                let exclusions = exclusionsBySource[sourceURL] ?? []
                var policies: [String: BatchInstanceSelection] = [:]
                for policy in job.selectionPolicies ?? [] {
                    let label = policy.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !label.isEmpty,
                          labels.contains(label),
                          !exclusions.contains(label),
                          policies[label] == nil else {
                        throw BatchRestoreError.invalidState
                    }
                    if policy.selection != .all {
                        policies[label] = policy.selection
                    }
                }
                if !policies.isEmpty {
                    result[sourceURL] = policies
                }
            }

            let jobs = state.jobs.map { job in
                if job.status == .complete,
                   !Self.hasAccessibleRecordedOutputs(job.outputs, within: outputDirectory) {
                    return EngineBatchJob(
                        id: job.id,
                        sourceURL: job.sourceURL,
                        status: .pending,
                        message: "Recorded local outputs are unavailable; ready to validate and process again",
                        layerCount: 0,
                        outputs: nil
                    )
                }
                if job.status == .running {
                    return EngineBatchJob(
                        id: job.id,
                        sourceURL: job.sourceURL,
                        status: .pending,
                        message: "Interrupted before completion; ready to resume",
                        layerCount: 0,
                        outputs: nil
                    )
                }
                return EngineBatchJob(
                    id: job.id,
                    sourceURL: job.sourceURL,
                    status: job.status,
                    message: job.message,
                    layerCount: job.layerCount,
                    outputs: job.outputs
                )
            }
            let completed = jobs.filter { $0.status == .complete }.count
            let failed = jobs.filter { $0.status == .failed }.count
            let skipped = jobs.filter { $0.status == .skipped }.count
            let status = EngineBatchStatus(
                batchID: state.batchID,
                outputDirectory: outputDirectory,
                total: jobs.count,
                completed: completed,
                failed: failed,
                remaining: jobs.count - completed - failed - skipped,
                jobs: jobs
            )

            inputDirectoryURL = state.inputDirectoryURL.standardizedFileURL
            restoredBatchFolderAccess = access
            saveRestoredBatchAuthorizationIfNeeded(url, shouldSave: saveAuthorization)
            imageURLs = jobs.map(\.sourceURL)
            selectedSourceURLs = Set(imageURLs)
            excludedLabelsBySource = exclusionsBySource
            self.selectionPoliciesBySource = selectionPoliciesBySource
            knowledgePackURL = state.knowledgePackURL?.standardizedFileURL
            confirmedLabels = labels
            selectionRequest = state.selectionRequest ?? ""
            labelDraft = ""
            outputDirectoryURL = outputDirectory
            batchStatus = status
            liveMetrics = nil
            runStartedAt = nil
            if status.remaining > 0 {
                phase = .cancelled
            } else {
                phase = .completed(
                    message: "Loaded local batch: \(completed) complete, \(failed) failed, \(skipped) skipped"
                )
            }
        } catch {
            phase = .failed(message: "Could not read this native batch state: \(error.localizedDescription)")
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
                    knowledgePackURL: knowledgePackURL,
                    triageDecisions: batchTriageDecisions,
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
        phase = .running(progress: 0, message: "Resuming unfinished local images")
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
        UserDefaults.standard.set(
            recentBatchOutputURLs.map(\.absoluteString),
            forKey: Self.recentBatchDefaultsKey
        )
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
        case .candidates, .layers, .warning:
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
        case .started, .progress, .candidates, .layers, .warning, .cancelled:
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
        if !imageURLs.isEmpty {
            phase = .ready(imageCount: selectedSourceURLs.count)
        }
    }

    private func beginMetricsRun(now: Date = .now) {
        runStartedAt = now
        liveMetrics = nil
    }

    private func refreshLiveMetrics(for status: EngineBatchStatus, now: Date = .now) {
        guard let runStartedAt else {
            liveMetrics = nil
            return
        }
        liveMetrics = BatchLiveMetrics(status: status, startedAt: runStartedAt, now: now)
    }

    private func isSafeLocalOutputDirectory(_ candidate: URL) -> Bool {
        guard let batchRoot = outputDirectoryURL else {
            return false
        }
        return Self.isAccessibleLocalDirectory(candidate, within: batchRoot)
    }

    private static func hasAccessibleRecordedOutputs(
        _ outputs: EngineOutputMetadata?,
        within batchRoot: URL
    ) -> Bool {
        guard let outputs,
              isAccessibleLocalDirectory(outputs.outputDirectory, within: batchRoot) else {
            return false
        }
        if let svgURL = outputs.svgURL,
           !isAccessibleLocalFile(svgURL, within: outputs.outputDirectory) {
            return false
        }
        return outputs.tiffURLs.allSatisfy {
            isAccessibleLocalFile($0, within: outputs.outputDirectory)
        }
    }

    private static func isAccessibleLocalFile(_ candidate: URL, within directory: URL) -> Bool {
        guard candidate.isFileURL,
              isContained(candidate, in: directory) else {
            return false
        }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    private static func isAccessibleLocalDirectory(_ candidate: URL, within batchRoot: URL) -> Bool {
        guard candidate.isFileURL,
              isContained(candidate, in: batchRoot) else {
            return false
        }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func isContained(_ candidate: URL, in root: URL) -> Bool {
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        return resolvedCandidate.path.hasPrefix(rootPath)
    }

    /// Mirrors the current Python workflow: a Domain Guide is opt-in only
    /// when the reviewed folder contains its conventional local TOML file.
    private static func discoveredKnowledgePack(in inputDirectory: URL) -> URL? {
        let candidate = inputDirectory.appendingPathComponent("skiagrafia_guide.toml")
        do {
            let values = try candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                return nil
            }
            return candidate.standardizedFileURL
        } catch {
            return nil
        }
    }

    private func rememberRecentBatch(_ outputDirectory: URL) {
        guard outputDirectory.isFileURL else { return }
        let standardURL = outputDirectory.standardizedFileURL
        recentBatchOutputURLs.removeAll { $0.standardizedFileURL == standardURL }
        recentBatchOutputURLs.insert(standardURL, at: 0)
        recentBatchOutputURLs = Array(recentBatchOutputURLs.prefix(Self.maximumRecentBatches))
        UserDefaults.standard.set(
            recentBatchOutputURLs.map(\.absoluteString),
            forKey: Self.recentBatchDefaultsKey
        )
    }

    private static func loadRecentBatchURLs() -> [URL] {
        let rawURLs = UserDefaults.standard.stringArray(forKey: recentBatchDefaultsKey) ?? []
        var seen: Set<URL> = []
        return rawURLs.compactMap(URL.init(string:)).compactMap { url in
            let standardURL = url.standardizedFileURL
            guard standardURL.isFileURL,
                  FileManager.default.fileExists(atPath: standardURL.path),
                  !seen.contains(standardURL) else {
                return nil
            }
            seen.insert(standardURL)
            return standardURL
        }
    }

    private func makeOutputDirectory() throws -> URL {
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = applicationSupport
            .appendingPathComponent("Skiagrafia", isDirectory: true)
            .appendingPathComponent("Batch", isDirectory: true)
            .appendingPathComponent("batch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

private struct PersistedBatchState: Decodable {
    let version: Int
    let batchID: String
    let inputDirectoryURL: URL
    let outputDirectory: URL
    let confirmedLabels: [String]
    /// Absent for v1 manifests created before semantic requests were added.
    let selectionRequest: String?
    let knowledgePackURL: URL?
    let jobs: [PersistedBatchJob]
}

private struct PersistedBatchJob: Decodable {
    let id: String
    let sourceURL: URL
    let status: EngineBatchJobStatus
    let message: String?
    let layerCount: Int
    let outputs: EngineOutputMetadata?
    let excludedLabels: [String]?
    let selectionPolicies: [BatchLabelSelectionPolicy]?
}

private enum BatchRestoreError: LocalizedError {
    case invalidState

    var errorDescription: String? {
        switch self {
        case .invalidState:
            "The folder does not contain a valid native batch manifest."
        }
    }
}
