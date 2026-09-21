import Foundation

enum EngineEventKind: String, Codable, Sendable {
    case started
    case progress
    case candidates
    case layers
    case completed
    case warning
    case cancelled
    case failed
    /// A kind this build does not know. The helper is upgraded independently
    /// of the app, so a new advisory kind is an expected condition, not a
    /// corrupt stream -- and it must never be mistaken for the end of a run.
    case unknown

    init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = EngineEventKind(rawValue: raw) ?? .unknown
    }

    var isTerminal: Bool {
        switch self {
        case .completed, .cancelled, .failed:
            true
        case .started, .progress, .candidates, .layers, .warning, .unknown:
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

    init(
        id: String,
        label: String,
        role: String = "",
        parentID: String? = nil,
        parentLabel: String? = nil,
        confidence: Double? = nil,
        source: String = "",
        boundingBox: NormalizedRect,
        maskURL: URL,
        alphaURL: URL? = nil
    ) {
        self.id = id
        self.label = label
        self.role = role
        self.parentID = parentID
        self.parentLabel = parentLabel
        self.confidence = confidence
        self.source = source
        self.boundingBox = boundingBox
        self.maskURL = maskURL
        self.alphaURL = alphaURL
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        label = try container.decode(String.self, forKey: .label)
        // `role` and `source` describe provenance. Losing one must not
        // discard a mask the pipeline has already written.
        role = try container.decodeIfPresent(String.self, forKey: .role) ?? ""
        parentID = try container.decodeIfPresent(String.self, forKey: .parentID)
        parentLabel = try container.decodeIfPresent(String.self, forKey: .parentLabel)
        confidence = try container.decodeIfPresent(Double.self, forKey: .confidence)
        source = try container.decodeIfPresent(String.self, forKey: .source) ?? ""
        boundingBox = try container.decode(NormalizedRect.self, forKey: .boundingBox)
        maskURL = try container.decode(URL.self, forKey: .maskURL)
        alphaURL = try container.decodeIfPresent(URL.self, forKey: .alphaURL)
    }
}

struct EngineOutputMetadata: Codable, Equatable, Sendable {
    let outputDirectory: URL
    let svgURL: URL?
    let tiffURLs: [URL]
    /// The whole-subject composite. It is also present in `tiffURLs`; naming
    /// it separately is what lets the app tell it apart from a layer export.
    let allObjectsTIFFURL: URL?

    init(
        outputDirectory: URL,
        svgURL: URL?,
        tiffURLs: [URL],
        allObjectsTIFFURL: URL? = nil
    ) {
        self.outputDirectory = outputDirectory
        self.svgURL = svgURL
        self.tiffURLs = tiffURLs
        self.allObjectsTIFFURL = allObjectsTIFFURL
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        outputDirectory = try container.decode(URL.self, forKey: .outputDirectory)
        svgURL = try container.decodeIfPresent(URL.self, forKey: .svgURL)
        // A `vector` run produces no per-layer TIFFs. A helper that omits the
        // empty array rather than sending [] must not fail a finished run.
        tiffURLs = try container.decodeIfPresent([URL].self, forKey: .tiffURLs) ?? []
        allObjectsTIFFURL = try container.decodeIfPresent(URL.self, forKey: .allObjectsTIFFURL)
    }
}

enum EngineBatchJobStatus: String, Codable, Equatable, Sendable {
    case pending
    case running
    case complete
    case failed
    /// The curator explicitly excluded every confirmed label for this image.
    /// No segmentation or output is claimed for a skipped job.
    case skipped
    /// A status this build does not know. One unfamiliar job must not throw
    /// for the whole `batchStatus`, which would lose every other job's
    /// progress in the middle of a running batch.
    case unknown

    init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = EngineBatchJobStatus(rawValue: raw) ?? .unknown
    }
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
    /// What the pipeline could not do on this image: a check it skipped,
    /// proposals it excluded, a ceiling it reached. The local core collapses
    /// identical messages to one line carrying a count before they arrive.
    let warnings: [String]

    init(
        id: String,
        sourceURL: URL,
        status: EngineBatchJobStatus,
        message: String?,
        layerCount: Int,
        outputs: EngineOutputMetadata?,
        warnings: [String] = []
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.status = status
        self.message = message
        self.layerCount = layerCount
        self.outputs = outputs
        self.warnings = warnings
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        sourceURL = try container.decode(URL.self, forKey: .sourceURL)
        status = try container.decode(EngineBatchJobStatus.self, forKey: .status)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        // A skipped job claims no outputs and may carry no count at all.
        layerCount = try container.decodeIfPresent(Int.self, forKey: .layerCount) ?? 0
        outputs = try container.decodeIfPresent(EngineOutputMetadata.self, forKey: .outputs)
        // Additive in protocol v1: a helper that predates batch warnings must
        // still decode rather than failing the whole batch.
        warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
    }
}

struct EngineBatchStatus: Codable, Equatable, Sendable {
    let batchID: String
    let outputDirectory: URL
    let total: Int
    let completed: Int
    let failed: Int
    let remaining: Int
    let jobs: [EngineBatchJob]

    /// Every warning across the run. A 231-image batch that says nothing here
    /// really did say nothing, which is worth being able to state.
    var warningCount: Int {
        jobs.reduce(0) { $0 + $1.warnings.count }
    }

    /// How many images reported at least one. Counted separately because one
    /// image with four warnings and four images with one are different
    /// situations for whoever has to act on them.
    var imagesWithWarnings: Int {
        jobs.count { !$0.warnings.isEmpty }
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
    /// Templates reported by the read-only `templates` method. Additive
    /// in protocol v1, so an older helper simply reports none.
    let templates: [EngineTemplate]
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
        templates: [EngineTemplate] = [],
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
        self.templates = templates
        self.batchStatus = batchStatus
    }

    private enum CodingKeys: String, CodingKey {
        case version, id, kind, message, fractionCompleted, candidates, layers, outputs, setupStatus, batchStatus
        case templates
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
        templates = try container.decodeIfPresent([EngineTemplate].self, forKey: .templates) ?? []
        batchStatus = try container.decodeIfPresent(EngineBatchStatus.self, forKey: .batchStatus)
    }
}
