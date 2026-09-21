import Foundation

// The decoded shape of a batch directory's persisted state, kept beside
// the model rather than inside it: these are plain value types with no
// access to the model's state.

struct PersistedBatchState: Decodable {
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

struct PersistedBatchJob: Decodable {
    let id: String
    let sourceURL: URL
    let status: EngineBatchJobStatus
    let message: String?
    let layerCount: Int
    let outputs: EngineOutputMetadata?
    let excludedLabels: [String]?
    let selectionPolicies: [BatchLabelSelectionPolicy]?
    /// Absent in a manifest written before the helper recorded these, so it
    /// stays optional here and is read as "none" rather than failing the
    /// whole restore.
    let warnings: [String]?
}

enum BatchRestoreError: LocalizedError, Equatable {
    case invalidState
    /// The manifest records a different home for itself. Eight causes used to
    /// collapse into `invalidState`, and this is the one that is recoverable
    /// and the user's own doing -- security-scoped bookmarks follow a moved
    /// folder, so the app reopens it and then denies it is a batch.
    case movedFromRecordedLocation

    var errorDescription: String? {
        switch self {
        case .invalidState:
            "The folder does not contain a valid native batch manifest."
        case .movedFromRecordedLocation:
            """
            This batch was created in a different folder and has been moved or             copied. A batch records where its outputs live, so it can only be             reopened from that location.
            """
        }
    }
}
