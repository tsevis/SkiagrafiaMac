import Foundation

/// Everything a native batch directory's persisted state says, once validated.
///
/// Reading a batch back is pure work: decode the manifest, check it describes
/// this directory, and derive what the workspace should show. Keeping it out of
/// the model means the validation can be exercised on its own, and the model is
/// left with the assignments only.
///
/// A job recorded as complete whose outputs have gone is returned to pending
/// rather than presented as valid, and a job left running by a cancellation is
/// returned to pending too.
struct RestoredBatch {
    let outputDirectory: URL
    let inputDirectoryURL: URL
    let knowledgePackURL: URL?
    let confirmedLabels: [String]
    let selectionRequest: String
    let exclusionsBySource: [URL: Set<String>]
    let selectionPoliciesBySource: [URL: [String: BatchInstanceSelection]]
    let status: EngineBatchStatus
    let completed: Int
    let failed: Int
    let skipped: Int

    var imageURLs: [URL] { status.jobs.map(\.sourceURL) }

    /// Manifest URLs put in the form the rest of the app compares against.
    /// `loadFolder` standardizes, `excludedLabels(for:)` standardizes on read,
    /// and the Triage guards test membership with the standardized URL -- so a
    /// manifest holding `/private/var/...` produced a card whose every Triage
    /// menu item was a silent no-op.
    private static func standardized(_ job: EngineBatchJob) -> EngineBatchJob {
        EngineBatchJob(
            id: job.id,
            sourceURL: job.sourceURL.standardizedFileURL,
            status: job.status,
            message: job.message,
            layerCount: job.layerCount,
            outputs: job.outputs,
            warnings: job.warnings
        )
    }

    init(directory: URL) throws {
        let stateURL = directory.appendingPathComponent("native-batch-state.json")
        let state = try JSONDecoder().decode(
            PersistedBatchState.self, from: Data(contentsOf: stateURL)
        )
        let outputDirectory = directory.standardizedFileURL
        guard state.version == 1 else {
            throw BatchRestoreError.invalidState
        }
        guard state.outputDirectory.standardizedFileURL == outputDirectory else {
            throw BatchRestoreError.movedFromRecordedLocation
        }
        guard state.inputDirectoryURL.isFileURL,
              !state.jobs.isEmpty,
              state.jobs.allSatisfy({ $0.sourceURL.isFileURL }),
              state.knowledgePackURL.map({
                  BatchOutputSafety.isAccessibleLocalFile($0, within: outputDirectory)
              }) ?? true else {
            throw BatchRestoreError.invalidState
        }

        let labels = Self.normalisedLabels(state.confirmedLabels)
        guard !labels.isEmpty else {
            throw BatchRestoreError.invalidState
        }
        let exclusions = try Self.exclusions(in: state.jobs, within: labels)
        let policies = try Self.selectionPolicies(in: state.jobs, within: labels, excluding: exclusions)
        let jobs = state.jobs.map { Self.standardized(Self.restored($0, within: outputDirectory)) }

        let completed = jobs.filter { $0.status == .complete }.count
        let failed = jobs.filter { $0.status == .failed }.count
        let skipped = jobs.filter { $0.status == .skipped }.count

        self.outputDirectory = outputDirectory
        inputDirectoryURL = state.inputDirectoryURL.standardizedFileURL
        knowledgePackURL = state.knowledgePackURL?.standardizedFileURL
        confirmedLabels = labels
        selectionRequest = state.selectionRequest ?? ""
        exclusionsBySource = exclusions
        selectionPoliciesBySource = policies
        self.completed = completed
        self.failed = failed
        self.skipped = skipped
        status = EngineBatchStatus(
            batchID: state.batchID,
            outputDirectory: outputDirectory,
            total: jobs.count,
            completed: completed,
            failed: failed,
            remaining: jobs.count - completed - failed - skipped,
            jobs: jobs
        )
    }

    private static func normalisedLabels(_ raw: [String]) -> [String] {
        raw
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .reduce(into: [String]()) { labels, label in
                if !labels.contains(label) {
                    labels.append(label)
                }
            }
    }

    private static func exclusions(
        in jobs: [PersistedBatchJob],
        within labels: [String]
    ) throws -> [URL: Set<String>] {
        try jobs.reduce(into: [URL: Set<String>]()) { result, job in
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
    }

    private static func selectionPolicies(
        in jobs: [PersistedBatchJob],
        within labels: [String],
        excluding exclusionsBySource: [URL: Set<String>]
    ) throws -> [URL: [String: BatchInstanceSelection]] {
        try jobs.reduce(into: [URL: [String: BatchInstanceSelection]]()) { result, job in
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
    }

    private static func restored(
        _ job: PersistedBatchJob,
        within outputDirectory: URL
    ) -> EngineBatchJob {
        if job.status == .complete,
           !BatchOutputSafety.hasAccessibleRecordedOutputs(job.outputs, within: outputDirectory) {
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
            outputs: job.outputs,
            // The two branches above deliberately do not carry these: both
            // queue the image again, and the warnings describe the attempt
            // being discarded along with its outputs.
            warnings: job.warnings ?? []
        )
    }
}
