import AppKit
import Combine
import Foundation

@MainActor
final class WorkspaceModel: ObservableObject {
    @Published private(set) var importedImage: ImportedImage?
    /// The conventional Domain Guide found beside the imported image, if any.
    /// Shown to the user, because a guide changes what the pipeline produces.
    @Published private(set) var knowledgePackURL: URL?
    @Published private(set) var candidates: [DetectionCandidate] = []
    @Published private(set) var processedLayers: [EngineLayer] = []
    @Published private(set) var outputs: EngineOutputMetadata?
    /// What the engine said it could not do during the current run. Emitted as
    /// `warning` events and previously discarded, so a run that degraded
    /// finished with an unqualified success row.
    @Published private(set) var runWarnings: [String] = []
    @Published private(set) var phase: WorkspacePhase = .empty
    @Published private(set) var engineReadiness: EngineReadiness = .unknown
    @Published var confirmedLabels: [String] = []
    @Published private(set) var selectionRequest = ""
    @Published private(set) var manualDetections: [ManualDetection] = []
    @Published private(set) var activeManualBoxLabel: String?
    @Published var labelDraft = ""
    @Published var outputMode: EngineOutputMode = .vectorAndBitmap
    @Published private(set) var selectedPresetID: String?
    @Published var processingOptions = EngineProcessingOptions()
    /// Whether the file panel is on screen. Separate from `pendingImport`
    /// because SwiftUI clears an importer's presentation binding before the
    /// result arrives, so one value cannot both dismiss the panel and still
    /// say what it was raised for.
    @Published var isImporting = false
    /// What the panel was raised for. Cleared once its result is handled.
    @Published private(set) var pendingImport: WorkspaceImport?
    @Published private(set) var hiddenLayerIDs: Set<String> = []

    /// The preflight is specified as read-only and must not start a model, so
    /// a helper that has not answered by now is a fault to report rather than
    /// something to keep waiting on.
    static let defaultSetupStatusDeadline: TimeInterval = 30

    private let engineProvider: @Sendable () -> any EngineClient
    private let setupStatusDeadline: TimeInterval
    let resultsFolder: ResultsFolderAccess
    private var activeEngine: (any EngineClient)?
    private var activeRequestID: UUID?
    private var activeOperation: ActiveOperation?
    private var setupStatusRequestID: UUID?

    private enum ActiveOperation: Equatable {
        case scan
        case process
    }

    init(
        engine: any EngineClient,
        folderAuthorizations: FolderAuthorizationStore = FolderAuthorizationStore(),
        resultsFolder: ResultsFolderAccess? = nil,
        setupStatusDeadline: TimeInterval = WorkspaceModel.defaultSetupStatusDeadline
    ) {
        engineProvider = { engine }
        self.setupStatusDeadline = setupStatusDeadline
        self.resultsFolder = resultsFolder ?? ResultsFolderAccess(authorizations: folderAuthorizations)
    }

    init(
        engineProvider: @escaping @Sendable () -> any EngineClient,
        folderAuthorizations: FolderAuthorizationStore = FolderAuthorizationStore(),
        resultsFolder: ResultsFolderAccess? = nil,
        setupStatusDeadline: TimeInterval = WorkspaceModel.defaultSetupStatusDeadline
    ) {
        self.engineProvider = engineProvider
        self.setupStatusDeadline = setupStatusDeadline
        self.resultsFolder = resultsFolder ?? ResultsFolderAccess(authorizations: folderAuthorizations)
    }

    var canScan: Bool {
        importedImage != nil && activeManualBoxLabel == nil && !phase.isWorking
    }

    var canProcess: Bool {
        importedImage != nil
            && !confirmedLabels.isEmpty
            && activeManualBoxLabel == nil
            && !phase.isWorking
            && engineReadiness.allowsProcessing
    }

    var canCancel: Bool {
        phase.isWorking && activeRequestID != nil
    }

    var canDrawManualBox: Bool {
        importedImage != nil && !confirmedLabels.isEmpty && !phase.isWorking
    }

    var usesMLXSAM3: Bool {
        engineReadiness.usesMLXSAM3
    }

    var visibleLayers: [EngineLayer] {
        processedLayers.filter { !hiddenLayerIDs.contains($0.id) }
    }

    var exportStatus: String? {
        guard let outputs else { return nil }
        var descriptions: [String] = []
        if outputs.svgURL != nil {
            descriptions.append("SVG")
        }
        if !outputs.tiffURLs.isEmpty {
            descriptions.append("\(outputs.tiffURLs.count) TIFF \(outputs.tiffURLs.count == 1 ? "layer" : "layers")")
        }
        return descriptions.isEmpty ? "No export files were produced." : descriptions.joined(separator: " · ")
    }

    /// Whether `exportStatus` reports files that exist. The view renders the
    /// status with a green check, which over "No export files were produced"
    /// is a success badge on a failure.
    /// What to say about a drawn box, without asserting a backend the
    /// preflight has not answered for. `usesMLXSAM3` is false for `unknown`,
    /// `checking` and `unavailable` alike, and the view turned that false into
    /// the positive claim that SAM 2.1 would receive the prompt.
    var manualBoxBackendDescription: String {
        let opening = "Draw an explicit box when text detection misses an object."
        switch engineReadiness {
        case let .ready(status), let .needsAttention(status):
            switch status.effectiveSegmentationBackend {
            case "mlx-sam3":
                return opening + " MLX SAM 3 receives it as a real geometric prompt."
            case "sam2":
                return opening + " The local engine uses it as a real SAM 2.1 prompt."
            case let backend?:
                return opening + " The local engine reports its segmentation backend as \(backend)."
            case nil:
                return opening + " The local engine did not report which backend will receive it."
            }
        case .unknown, .checking:
            return opening + " Check Local Engine to see which backend will receive it."
        case .unavailable:
            return opening + " The local engine is unavailable, so no backend will receive it yet."
        }
    }

    var exportProducedFiles: Bool {
        guard let outputs else { return false }
        return outputs.svgURL != nil || !outputs.tiffURLs.isEmpty
    }

    func requestImageImport() {
        requestPanel(.image)
    }

    func requestResultsFolderImport() {
        requestPanel(.resultsFolder)
    }

    private func requestPanel(_ kind: WorkspaceImport) {
        pendingImport = kind
        isImporting = true
    }

    /// The panel closed. Called from the importer's presentation binding,
    /// which SwiftUI drives itself -- before the result arrives, so this must
    /// not forget what the panel was for.
    func importPanelDidDismiss() {
        isImporting = false
    }

    /// Handles what the panel returned.
    func completeImport(with result: Result<[URL], any Error>) {
        let requested = pendingImport
        pendingImport = nil
        isImporting = false
        guard case let .success(urls) = result, let url = urls.first else { return }
        switch requested {
        case .image:
            loadImage(from: url)
        case .resultsFolder:
            resultsFolder.choose(url)
        case nil:
            break
        }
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

    func loadImage(from url: URL) {
        cancelActiveOperation()
        // A previous isolated helper may still be acknowledging cancellation,
        // but it must not update the newly imported document.
        activeRequestID = nil
        activeOperation = nil
        activeEngine = nil
        guard let image = NSImage(contentsOf: url) else {
            phase = .failed(message: "The selected file could not be opened as an image.")
            return
        }

        let size = image.representations.first.map {
            CGSize(width: $0.pixelsWide, height: $0.pixelsHigh)
        } ?? image.size

        importedImage = ImportedImage(url: url, image: image, pixelSize: size)
        knowledgePackURL = DomainGuideDiscovery.discoveredKnowledgePack(
            in: url.deletingLastPathComponent()
        )
        candidates = []
        confirmedLabels = []
        selectionRequest = ""
        manualDetections = []
        activeManualBoxLabel = nil
        clearProcessedResults()
        phase = .ready
    }

    func addConfirmedLabel() {
        let label = labelDraft
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !label.isEmpty, !confirmedLabels.contains(label) else {
            return
        }
        confirmedLabels.append(label)
        labelDraft = ""
        clearProcessedResults()
    }

    func updateSelectionRequest(_ proposed: String) {
        let normalized = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized != selectionRequest, !phase.isWorking else { return }
        selectionRequest = normalized
        candidates = []
        clearProcessedResults()
    }

    func confirmCandidate(_ candidate: DetectionCandidate) {
        let label = candidate.label
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !label.isEmpty, !confirmedLabels.contains(label) else { return }
        confirmedLabels.append(label)
        clearProcessedResults()
    }

    func removeConfirmedLabel(_ label: String) {
        confirmedLabels.removeAll { $0 == label }
        manualDetections.removeAll { $0.label == label }
        if activeManualBoxLabel == label {
            activeManualBoxLabel = nil
        }
        clearProcessedResults()
    }

    func beginManualBox(for label: String) {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard canDrawManualBox, confirmedLabels.contains(normalized) else {
            return
        }
        activeManualBoxLabel = normalized
    }

    func cancelManualBox() {
        activeManualBoxLabel = nil
    }

    func addManualDetection(label: String, boundingBox: NormalizedRect) {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        defer { activeManualBoxLabel = nil }
        guard confirmedLabels.contains(normalized), boundingBox.isUsable else {
            return
        }
        manualDetections.append(ManualDetection(label: normalized, boundingBox: boundingBox))
        clearProcessedResults()
    }

    func removeManualDetection(_ detection: ManualDetection) {
        manualDetections.removeAll { $0.id == detection.id }
        clearProcessedResults()
    }

    func toggleLayerVisibility(_ layer: EngineLayer) {
        if hiddenLayerIDs.contains(layer.id) {
            hiddenLayerIDs.remove(layer.id)
        } else {
            hiddenLayerIDs.insert(layer.id)
        }
    }

    func scan() {
        guard let image = importedImage, !phase.isWorking else {
            return
        }

        clearProcessedResults()
        candidates = []
        let requestID = UUID()
        let engine = engineProvider()
        activeEngine = engine
        activeRequestID = requestID
        activeOperation = .scan
        phase = .scanning(progress: nil)
        let request = ScanRequest(
            sourceURL: image.url,
            confirmedLabels: confirmedLabels,
            selectionRequest: selectionRequest,
            knowledgePackURL: selectedPresetID == nil ? knowledgePackURL : nil,
            presetID: selectedPresetID,
            processingOptions: processingOptions
        )

        Task { [engine] in
            do {
                for try await event in engine.scan(request, id: requestID) {
                    guard activeRequestID == requestID else { return }
                    apply(event, operation: .scan)
                }
                finishStreamIfNeeded(for: requestID)
            } catch {
                fail(error, for: requestID)
            }
        }
    }

    func process() {
        guard let image = importedImage,
              !confirmedLabels.isEmpty,
              !phase.isWorking,
              engineReadiness.allowsProcessing else {
            return
        }

        do {
            let requestID = UUID()
            let outputDirectory = try makeOutputDirectory(for: image, requestID: requestID)
            let engine = engineProvider()
            activeEngine = engine
            activeRequestID = requestID
            activeOperation = .process
            clearProcessedResults()
            phase = .processing(progress: 0, message: "Preparing local pipeline")

            let request = ProcessRequest(
                sourceURL: image.url,
                confirmedLabels: confirmedLabels,
                selectionRequest: selectionRequest,
                manualDetections: manualDetections,
                knowledgePackURL: selectedPresetID == nil ? knowledgePackURL : nil,
                outputMode: outputMode,
                presetID: selectedPresetID,
                processingOptions: processingOptions,
                outputDirectory: outputDirectory
            )
            Task { [engine] in
                do {
                    for try await event in engine.process(request, id: requestID) {
                        guard activeRequestID == requestID else { return }
                        apply(event, operation: .process)
                    }
                    finishStreamIfNeeded(for: requestID)
                } catch {
                    fail(error, for: requestID)
                }
            }
        } catch {
            phase = .failed(message: "Could not prepare the local export folder: \(error.localizedDescription)")
        }
    }

    func cancelActiveOperation() {
        guard let activeRequestID else { return }
        activeEngine?.cancel(activeRequestID)
        phase = .cancelling
    }

    func revealOutputs() {
        guard let outputs else { return }
        NSWorkspace.shared.activateFileViewerSelecting([outputs.outputDirectory])
    }

    private func apply(_ event: EngineEvent, operation: ActiveOperation) {
        switch event.kind {
        case .started:
            switch operation {
            case .scan:
                phase = .scanning(progress: event.fractionCompleted)
            case .process:
                phase = .processing(progress: event.fractionCompleted, message: event.message)
            }
        case .progress:
            switch operation {
            case .scan:
                phase = .scanning(progress: event.fractionCompleted)
            case .process:
                phase = .processing(progress: event.fractionCompleted, message: event.message)
            }
        case .candidates:
            candidates = event.candidates
        case .layers:
            processedLayers = event.layers
            if let outputs = event.outputs {
                self.outputs = outputs
            }
        case .completed:
            if !event.candidates.isEmpty {
                candidates = event.candidates
            }
            if !event.layers.isEmpty {
                processedLayers = event.layers
            }
            if let outputs = event.outputs {
                self.outputs = outputs
            }
            activeRequestID = nil
            activeOperation = nil
            activeEngine = nil
            if operation == .process {
                phase = .processed(message: event.message)
            } else {
                // A scan that found nothing says so in its message; dropping it
                // left the sidebar reading "Ready to scan" with no explanation.
                phase = .ready
                if candidates.isEmpty, !event.message.isEmpty {
                    runWarnings.append(event.message)
                }
            }
        case .warning:
            // Non-blocking while a run is in flight, but kept: a completed run
            // that degraded had no way at all to say so.
            runWarnings.append(event.message)
        case .unknown:
            // A kind added by a newer helper. Not terminal, so the run
            // continues and its own terminal event still arrives.
            break
        case .cancelled:
            activeRequestID = nil
            activeOperation = nil
            activeEngine = nil
            phase = .cancelled
        case .failed:
            activeRequestID = nil
            activeOperation = nil
            activeEngine = nil
            phase = .failed(message: event.message)
        }
    }

    private func finishStreamIfNeeded(for requestID: UUID) {
        guard activeRequestID == requestID else { return }
        activeRequestID = nil
        activeOperation = nil
        activeEngine = nil
        if phase.isWorking {
            // The batch model reports this; here the user watched
            // "Processing 40%" become "Ready to scan" with no outputs and no
            // explanation.
            phase = .failed(
                message: "The local engine helper ended without a terminal event."
            )
        }
    }

    private func fail(_ error: Error, for requestID: UUID) {
        guard activeRequestID == requestID else { return }
        activeRequestID = nil
        activeOperation = nil
        activeEngine = nil
        phase = .failed(message: error.localizedDescription)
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

    private func clearProcessedResults() {
        processedLayers = []
        outputs = nil
        hiddenLayerIDs = []
        // They describe the run whose results are being discarded.
        runWarnings = []
    }

    private func makeOutputDirectory(for image: ImportedImage, requestID: UUID) throws -> URL {
        let safeStem = image.url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let root = try OutputLocation.resolve(configured: resultsFolder.current())
        return try OutputLocation.directory(
            in: root,
            shelf: .exports,
            named: "\(safeStem)-\(requestID.uuidString.prefix(8))"
        )
    }
}
