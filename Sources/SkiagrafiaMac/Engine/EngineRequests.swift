import Foundation

struct SetupStatusRequest: Codable, Equatable, Sendable {
    init() {}
}

struct ScanRequest: Codable, Equatable, Sendable {
    let sourceURL: URL
    let confirmedLabels: [String]
    /// Optional human wording that guides local semantic interrogation. It is
    /// never a confirmation, mask, or permission to fabricate a detection.
    let selectionRequest: String
    /// The reviewed folder's conventional Domain Guide, when the user's image
    /// sits beside one. The engine validates it before any local ML work.
    let knowledgePackURL: URL?
    /// A bundled preset chosen instead of a folder's guide. The engine rejects
    /// a request that supplies both.
    let presetID: String?
    /// Per-run pipeline settings. Anything unset is inherited from the Python
    /// application's preferences, which this app never edits.
    let processingOptions: EngineProcessingOptions

    init(
        sourceURL: URL,
        confirmedLabels: [String],
        selectionRequest: String = "",
        knowledgePackURL: URL? = nil,
        presetID: String? = nil,
        processingOptions: EngineProcessingOptions = EngineProcessingOptions()
    ) {
        self.sourceURL = sourceURL
        self.confirmedLabels = confirmedLabels
        self.selectionRequest = selectionRequest
        self.knowledgePackURL = knowledgePackURL
        self.presetID = presetID
        self.processingOptions = processingOptions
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
    /// The same local Domain Guide convention the scan step may have used.
    let knowledgePackURL: URL?
    /// What this run should produce. The core takes it per run rather than
    /// from a preference, so it travels with the request.
    let outputMode: EngineOutputMode
    /// A bundled preset chosen instead of a folder's guide.
    let presetID: String?
    /// Per-run pipeline settings, inherited where unset.
    let processingOptions: EngineProcessingOptions
    let outputDirectory: URL

    init(
        sourceURL: URL,
        confirmedLabels: [String],
        selectionRequest: String = "",
        manualDetections: [ManualDetection] = [],
        knowledgePackURL: URL? = nil,
        outputMode: EngineOutputMode = .vectorAndBitmap,
        presetID: String? = nil,
        processingOptions: EngineProcessingOptions = EngineProcessingOptions(),
        outputDirectory: URL
    ) {
        self.sourceURL = sourceURL
        self.confirmedLabels = confirmedLabels
        self.selectionRequest = selectionRequest
        self.manualDetections = manualDetections
        self.knowledgePackURL = knowledgePackURL
        self.outputMode = outputMode
        self.presetID = presetID
        self.processingOptions = processingOptions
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
    /// What the batch should produce. It is frozen into the manifest with
    /// everything else, so a resume cannot change it partway through.
    let outputMode: EngineOutputMode
    /// A bundled preset chosen instead of the reviewed folder's own guide.
    let presetID: String?
    /// Per-run pipeline settings, frozen into the manifest with the rest.
    let processingOptions: EngineProcessingOptions
    let outputDirectory: URL

    init(
        inputDirectoryURL: URL,
        sourceURLs: [URL],
        confirmedLabels: [String],
        selectionRequest: String = "",
        knowledgePackURL: URL? = nil,
        triageDecisions: [BatchTriageDecision] = [],
        outputMode: EngineOutputMode = .vectorAndBitmap,
        presetID: String? = nil,
        processingOptions: EngineProcessingOptions = EngineProcessingOptions(),
        outputDirectory: URL
    ) {
        self.inputDirectoryURL = inputDirectoryURL
        self.sourceURLs = sourceURLs
        self.confirmedLabels = confirmedLabels
        self.selectionRequest = selectionRequest
        self.knowledgePackURL = knowledgePackURL
        self.triageDecisions = triageDecisions
        self.outputMode = outputMode
        self.presetID = presetID
        self.processingOptions = processingOptions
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
