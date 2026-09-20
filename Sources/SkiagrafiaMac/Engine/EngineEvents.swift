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
