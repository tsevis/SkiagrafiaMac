import Foundation

enum EngineMethod: String, Codable, Sendable {
    case setupStatus
    case scan
    case process
    case batchStart
    case batchResume
    case batchRetry
    case cancel
}

struct SetupStatusRequest: Codable, Equatable, Sendable {
    init() {}
}

struct ScanRequest: Codable, Equatable, Sendable {
    let sourceURL: URL
    let confirmedLabels: [String]
    /// Optional human wording that guides local semantic interrogation. It is
    /// never a confirmation, mask, or permission to fabricate a detection.
    let selectionRequest: String

    init(
        sourceURL: URL,
        confirmedLabels: [String],
        selectionRequest: String = ""
    ) {
        self.sourceURL = sourceURL
        self.confirmedLabels = confirmedLabels
        self.selectionRequest = selectionRequest
    }
}

/// A single-image processing request. `outputDirectory` is always a local file
/// URL selected by the native app; the engine never receives a network path.
struct ProcessRequest: Codable, Equatable, Sendable {
    let sourceURL: URL
    let confirmedLabels: [String]
    /// Carries the same reviewed human intent used during scanning so the
    /// Python core can apply it consistently while resolving confirmed labels.
    let selectionRequest: String
    /// Explicit user prompts for segmentation. Every label must also be in
    /// `confirmedLabels`; the engine rejects invalid rectangles instead of
    /// guessing a box from the canvas.
    let manualDetections: [ManualDetection]
    let outputDirectory: URL

    init(
        sourceURL: URL,
        confirmedLabels: [String],
        selectionRequest: String = "",
        manualDetections: [ManualDetection] = [],
        outputDirectory: URL
    ) {
        self.sourceURL = sourceURL
        self.confirmedLabels = confirmedLabels
        self.selectionRequest = selectionRequest
        self.manualDetections = manualDetections
        self.outputDirectory = outputDirectory
    }
}

/// Starts an isolated, local batch run. The native UI enumerates and reviews
/// these source URLs before sending them; the helper rejects non-file URLs and
/// paths outside `inputDirectoryURL`.
struct BatchStartRequest: Codable, Equatable, Sendable {
    let inputDirectoryURL: URL
    let sourceURLs: [URL]
    let confirmedLabels: [String]
    /// Human-written semantic intent frozen into the isolated local batch.
    /// Per-image Triage remains the authoritative approval gate.
    let selectionRequest: String
    /// Optional local TOML Domain Guide discovered in the reviewed input
    /// folder. The helper stages and validates its own immutable copy before
    /// processing, so a resumed batch cannot silently use changed guidance.
    let knowledgePackURL: URL?
    /// Explicit per-image human exclusions. A label in this list remains
    /// confirmed for the batch, but is never sent to the pipeline for this
    /// source image. This preserves curator decisions for ambiguous inputs.
    let triageDecisions: [BatchTriageDecision]
    let outputDirectory: URL

    init(
        inputDirectoryURL: URL,
        sourceURLs: [URL],
        confirmedLabels: [String],
        selectionRequest: String = "",
        knowledgePackURL: URL? = nil,
        triageDecisions: [BatchTriageDecision] = [],
        outputDirectory: URL
    ) {
        self.inputDirectoryURL = inputDirectoryURL
        self.sourceURLs = sourceURLs
        self.confirmedLabels = confirmedLabels
        self.selectionRequest = selectionRequest
        self.knowledgePackURL = knowledgePackURL
        self.triageDecisions = triageDecisions
        self.outputDirectory = outputDirectory
    }
}

/// A curator decision for one already-reviewed local batch source. The engine
/// validates that the source belongs to the reviewed selection and every
/// excluded label is globally confirmed before persisting it.
struct BatchTriageDecision: Codable, Equatable, Identifiable, Sendable {
    let sourceURL: URL
    let excludedLabels: [String]
    let selectionPolicies: [BatchLabelSelectionPolicy]

    init(
        sourceURL: URL,
        excludedLabels: [String],
        selectionPolicies: [BatchLabelSelectionPolicy] = []
    ) {
        self.sourceURL = sourceURL
        self.excludedLabels = excludedLabels
        self.selectionPolicies = selectionPolicies
    }

    var id: URL { sourceURL }
}

/// The real Python pipeline uses this policy after detecting all instances of
/// a confirmed label. It never invents an instance; it deterministically
/// selects from the actual detected masks.
enum BatchInstanceSelection: String, Codable, CaseIterable, Identifiable, Sendable {
    case all
    case leftmost
    case rightmost
    case largest
    case smallest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All instances"
        case .leftmost: "Leftmost instance"
        case .rightmost: "Rightmost instance"
        case .largest: "Largest instance"
        case .smallest: "Smallest instance"
        }
    }
}

struct BatchLabelSelectionPolicy: Codable, Equatable, Identifiable, Sendable {
    let label: String
    let selection: BatchInstanceSelection

    var id: String { label }
}

/// Resumes only unfinished entries in a previously created local batch run.
struct BatchResumeRequest: Codable, Equatable, Sendable {
    let outputDirectory: URL
}

/// Retries only explicit failed jobs from a durable local batch state.
struct BatchRetryRequest: Codable, Equatable, Sendable {
    let outputDirectory: URL
    let jobIDs: [String]
}

struct CancelRequest: Codable, Equatable, Sendable {
    let requestID: UUID
}

enum EngineEventKind: String, Codable, Sendable {
    case started
    case progress
    case candidates
    case layers
    case completed
    case warning
    case cancelled
    case failed

    var isTerminal: Bool {
        switch self {
        case .completed, .cancelled, .failed:
            true
        case .started, .progress, .candidates, .layers, .warning:
            false
        }
    }
}

/// A processed layer whose files were produced by the local engine.
/// `maskURL` is a transparent PNG whose alpha channel is the true pipeline
/// mask, suitable for a safe SwiftUI canvas overlay.
struct EngineLayer: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let role: String
    let parentID: String?
    let parentLabel: String?
    let confidence: Double?
    let source: String
    let boundingBox: NormalizedRect
    let maskURL: URL
    let alphaURL: URL?
}

struct EngineOutputMetadata: Codable, Equatable, Sendable {
    let outputDirectory: URL
    let svgURL: URL?
    let tiffURLs: [URL]
}

enum EngineBatchJobStatus: String, Codable, Equatable, Sendable {
    case pending
    case running
    case complete
    case failed
    /// The curator explicitly excluded every confirmed label for this image.
    /// No segmentation or output is claimed for a skipped job.
    case skipped
}

/// A durable per-input summary. It contains only paths actually produced by
/// the local pipeline; `outputs` stays nil for pending or failed jobs.
struct EngineBatchJob: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let sourceURL: URL
    let status: EngineBatchJobStatus
    let message: String?
    let layerCount: Int
    let outputs: EngineOutputMetadata?
}

struct EngineBatchStatus: Codable, Equatable, Sendable {
    let batchID: String
    let outputDirectory: URL
    let total: Int
    let completed: Int
    let failed: Int
    let remaining: Int
    let jobs: [EngineBatchJob]
}

enum EngineSetupIssueSeverity: String, Codable, Equatable, Sendable {
    case info
    case warning
    case error
}

/// A named prerequisite checked by `setupStatus`. Components make the
/// development preflight actionable without inferring that a missing model or
/// Python runtime can be substituted by another backend.
enum EngineSetupComponentState: String, Codable, Equatable, Sendable {
    case ready
    case warning
    case error
    case notRequired
}

struct EngineSetupComponent: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let state: EngineSetupComponentState
    let detail: String
    let remediation: String?
}

struct EngineSetupIssue: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let severity: EngineSetupIssueSeverity
    let message: String
    let remediation: String?
}

/// Read-only local readiness information. This does not download models,
/// contact a service, or start the ML pipeline.
struct EngineSetupStatus: Codable, Equatable, Sendable {
    let isReady: Bool
    let legacySourceURL: URL?
    let pythonVersion: String?
    let configuredSegmentationBackend: String?
    let effectiveSegmentationBackend: String?
    let issues: [EngineSetupIssue]
    /// Additive v1 preflight detail. Older helpers omit it, in which case the
    /// app still renders the protocol's existing issue list.
    let components: [EngineSetupComponent]

    init(
        isReady: Bool,
        legacySourceURL: URL?,
        pythonVersion: String?,
        configuredSegmentationBackend: String?,
        effectiveSegmentationBackend: String?,
        issues: [EngineSetupIssue],
        components: [EngineSetupComponent] = []
    ) {
        self.isReady = isReady
        self.legacySourceURL = legacySourceURL
        self.pythonVersion = pythonVersion
        self.configuredSegmentationBackend = configuredSegmentationBackend
        self.effectiveSegmentationBackend = effectiveSegmentationBackend
        self.issues = issues
        self.components = components
    }

    private enum CodingKeys: String, CodingKey {
        case isReady, legacySourceURL, pythonVersion, configuredSegmentationBackend
        case effectiveSegmentationBackend, issues, components
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isReady = try container.decode(Bool.self, forKey: .isReady)
        legacySourceURL = try container.decodeIfPresent(URL.self, forKey: .legacySourceURL)
        pythonVersion = try container.decodeIfPresent(String.self, forKey: .pythonVersion)
        configuredSegmentationBackend = try container.decodeIfPresent(String.self, forKey: .configuredSegmentationBackend)
        effectiveSegmentationBackend = try container.decodeIfPresent(String.self, forKey: .effectiveSegmentationBackend)
        issues = try container.decodeIfPresent([EngineSetupIssue].self, forKey: .issues) ?? []
        components = try container.decodeIfPresent([EngineSetupComponent].self, forKey: .components) ?? []
    }
}

struct EngineEvent: Codable, Equatable, Sendable {
    let version: String
    let id: UUID
    let kind: EngineEventKind
    let message: String
    let fractionCompleted: Double?
    let candidates: [DetectionCandidate]
    let layers: [EngineLayer]
    let outputs: EngineOutputMetadata?
    let setupStatus: EngineSetupStatus?
    let batchStatus: EngineBatchStatus?

    init(
        version: String = EngineWire.version,
        id: UUID,
        kind: EngineEventKind,
        message: String,
        fractionCompleted: Double? = nil,
        candidates: [DetectionCandidate] = [],
        layers: [EngineLayer] = [],
        outputs: EngineOutputMetadata? = nil,
        setupStatus: EngineSetupStatus? = nil,
        batchStatus: EngineBatchStatus? = nil
    ) {
        self.version = version
        self.id = id
        self.kind = kind
        self.message = message
        self.fractionCompleted = fractionCompleted
        self.candidates = candidates
        self.layers = layers
        self.outputs = outputs
        self.setupStatus = setupStatus
        self.batchStatus = batchStatus
    }

    private enum CodingKeys: String, CodingKey {
        case version, id, kind, message, fractionCompleted, candidates, layers, outputs, setupStatus, batchStatus
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(EngineEventKind.self, forKey: .kind)
        message = try container.decode(String.self, forKey: .message)
        fractionCompleted = try container.decodeIfPresent(Double.self, forKey: .fractionCompleted)
        candidates = try container.decodeIfPresent([DetectionCandidate].self, forKey: .candidates) ?? []
        layers = try container.decodeIfPresent([EngineLayer].self, forKey: .layers) ?? []
        outputs = try container.decodeIfPresent(EngineOutputMetadata.self, forKey: .outputs)
        setupStatus = try container.decodeIfPresent(EngineSetupStatus.self, forKey: .setupStatus)
        batchStatus = try container.decodeIfPresent(EngineBatchStatus.self, forKey: .batchStatus)
    }
}

protocol EngineClient: Sendable {
    func setupStatus(id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func scan(_ request: ScanRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func process(_ request: ProcessRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func batchStart(_ request: BatchStartRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func batchResume(_ request: BatchResumeRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func batchRetry(_ request: BatchRetryRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func cancel(_ requestID: UUID)
}

enum EngineClientError: LocalizedError, Equatable {
    case unavailable(String)
    case malformedResponse(String)
    case processFailed(String)

    var errorDescription: String? {
        switch self {
        case let .unavailable(message), let .malformedResponse(message), let .processFailed(message):
            message
        }
    }
}

enum EngineWire {
    static let version = "1"
}

/// The wire envelope has a method-specific `params` object while retaining a
/// single strongly typed Swift representation.
struct EngineWireRequest: Codable, Equatable, Sendable {
    let version: String
    let id: UUID
    let method: EngineMethod
    private let payload: Payload

    private enum Payload: Equatable, Sendable {
        case setupStatus(SetupStatusRequest)
        case scan(ScanRequest)
        case process(ProcessRequest)
        case batchStart(BatchStartRequest)
        case batchResume(BatchResumeRequest)
        case batchRetry(BatchRetryRequest)
        case cancel(CancelRequest)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: SetupStatusRequest) {
        precondition(method == .setupStatus)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .setupStatus(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: ScanRequest) {
        precondition(method == .scan)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .scan(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: ProcessRequest) {
        precondition(method == .process)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .process(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: BatchStartRequest) {
        precondition(method == .batchStart)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .batchStart(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: BatchResumeRequest) {
        precondition(method == .batchResume)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .batchResume(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: BatchRetryRequest) {
        precondition(method == .batchRetry)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .batchRetry(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: CancelRequest) {
        precondition(method == .cancel)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .cancel(params)
    }

    var scanRequest: ScanRequest? {
        guard case let .scan(request) = payload else { return nil }
        return request
    }

    var setupStatusRequest: SetupStatusRequest? {
        guard case let .setupStatus(request) = payload else { return nil }
        return request
    }

    var processRequest: ProcessRequest? {
        guard case let .process(request) = payload else { return nil }
        return request
    }

    var batchStartRequest: BatchStartRequest? {
        guard case let .batchStart(request) = payload else { return nil }
        return request
    }

    var batchResumeRequest: BatchResumeRequest? {
        guard case let .batchResume(request) = payload else { return nil }
        return request
    }

    var batchRetryRequest: BatchRetryRequest? {
        guard case let .batchRetry(request) = payload else { return nil }
        return request
    }

    var cancelRequest: CancelRequest? {
        guard case let .cancel(request) = payload else { return nil }
        return request
    }

    private enum CodingKeys: String, CodingKey {
        case version, id, method, params
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(id, forKey: .id)
        try container.encode(method, forKey: .method)
        switch payload {
        case let .setupStatus(params):
            try container.encode(params, forKey: .params)
        case let .scan(params):
            try container.encode(params, forKey: .params)
        case let .process(params):
            try container.encode(params, forKey: .params)
        case let .batchStart(params):
            try container.encode(params, forKey: .params)
        case let .batchResume(params):
            try container.encode(params, forKey: .params)
        case let .batchRetry(params):
            try container.encode(params, forKey: .params)
        case let .cancel(params):
            try container.encode(params, forKey: .params)
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        id = try container.decode(UUID.self, forKey: .id)
        method = try container.decode(EngineMethod.self, forKey: .method)
        switch method {
        case .setupStatus:
            payload = .setupStatus(try container.decode(SetupStatusRequest.self, forKey: .params))
        case .scan:
            payload = .scan(try container.decode(ScanRequest.self, forKey: .params))
        case .process:
            payload = .process(try container.decode(ProcessRequest.self, forKey: .params))
        case .batchStart:
            payload = .batchStart(try container.decode(BatchStartRequest.self, forKey: .params))
        case .batchResume:
            payload = .batchResume(try container.decode(BatchResumeRequest.self, forKey: .params))
        case .batchRetry:
            payload = .batchRetry(try container.decode(BatchRetryRequest.self, forKey: .params))
        case .cancel:
            payload = .cancel(try container.decode(CancelRequest.self, forKey: .params))
        }
    }
}
