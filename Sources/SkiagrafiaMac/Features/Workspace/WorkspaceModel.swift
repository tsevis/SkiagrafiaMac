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
    @Published var isImporting = false
    @Published private(set) var hiddenLayerIDs: Set<String> = []

    /// The preflight is specified as read-only and must not start a model, so
    /// a helper that has not answered by now is a fault to report rather than
    /// something to keep waiting on.
    static let defaultSetupStatusDeadline: TimeInterval = 30

    private let engineProvider: @Sendable () -> any EngineClient
    private let setupStatusDeadline: TimeInterval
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
        setupStatusDeadline: TimeInterval = WorkspaceModel.defaultSetupStatusDeadline
    ) {
        engineProvider = { engine }
        self.setupStatusDeadline = setupStatusDeadline
    }

    init(
        engineProvider: @escaping @Sendable () -> any EngineClient,
        setupStatusDeadline: TimeInterval = WorkspaceModel.defaultSetupStatusDeadline
    ) {
        self.engineProvider = engineProvider
        self.setupStatusDeadline = setupStatusDeadline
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

    func requestImageImport() {
        isImporting = true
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
            processedLayers = []
            outputs = nil
            hiddenLayerIDs = []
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
            phase = operation == .process
                ? .processed(message: event.message)
                : .ready
        case .warning:
            // The final success state includes durable output metadata; a
            // warning is deliberately non-blocking while a run is in flight.
            break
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
            phase = .ready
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
    }

    private func makeOutputDirectory(for image: ImportedImage, requestID: UUID) throws -> URL {
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let safeStem = image.url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let folder = applicationSupport
            .appendingPathComponent("Skiagrafia", isDirectory: true)
            .appendingPathComponent("Exports", isDirectory: true)
            .appendingPathComponent("\(safeStem)-\(requestID.uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
