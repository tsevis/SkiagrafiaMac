import Foundation
import Testing
@testable import SkiagrafiaMac

/// What must hold while a run is in progress, or when one follows another.
@MainActor
struct ActiveRunTests {
    /// Catches: a folder chosen mid-run resetting the model to `.ready` while
    /// its helper worked on, which armed Start for a second concurrent batch.
    @Test func choosingAFolderDoesNotDisturbARunningBatch() async throws {
        let first = try makeFolder()
        let second = try makeFolder()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let batch = BatchModel(engineProvider: { ScriptedEngine() }, resultsFolder: try results(in: first))
        batch.loadFolder(from: first)
        batch.confirmedLabels = ["product"]
        batch.refreshEngineStatus()
        try await until { batch.canStart }
        batch.start()
        #expect(batch.phase.isWorking)

        batch.loadFolder(from: second)
        #expect(batch.phase.isWorking)
        #expect(batch.inputDirectoryURL == first.standardizedFileURL)

        batch.restoreBatch(from: second)
        #expect(batch.phase.isWorking)
    }

    /// Catches: processing twice listing the first run's warnings again.
    @Test func processingAgainDropsTheWarningsOfThePreviousRun() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = WorkspaceModel(engineProvider: { ScriptedEngine() }, resultsFolder: try results(in: folder))
        workspace.loadImage(from: folder.appendingPathComponent("one.png"))
        workspace.confirmedLabels = ["product"]
        workspace.refreshEngineStatus()
        try await until { workspace.canProcess }
        for _ in 0..<2 {
            workspace.process()
            try await until { !workspace.phase.isWorking }
        }
        #expect(workspace.runWarnings == ["skipped a check"])
    }

    private func results(in folder: URL) throws -> ResultsFolderAccess {
        let defaults = try #require(UserDefaults(suiteName: "active-run-\(UUID().uuidString)"))
        let access = ResultsFolderAccess(authorizations: FolderAuthorizationStore(defaults: defaults))
        access.choose(folder)
        return access
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("active-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
        try #require(Data(base64Encoded: pixel)).write(to: folder.appendingPathComponent("one.png"))
        return folder
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        try #require(condition())
    }
}

/// Ready at once. A batch it starts never ends; an image finishes with one
/// warning.
private struct ScriptedEngine: EngineClient {
    private typealias Events = AsyncThrowingStream<EngineEvent, any Error>

    private func finishing(_ events: [EngineEvent]) -> Events {
        Events { continuation in
            events.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }

    func setupStatus(id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        let status = EngineSetupStatus(
            isReady: true, legacySourceURL: nil, pythonVersion: nil,
            configuredSegmentationBackend: nil, effectiveSegmentationBackend: nil, issues: []
        )
        return finishing([EngineEvent(id: id, kind: .completed, message: "ready", setupStatus: status)])
    }
    func templates(id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> { finishing([]) }
    func scan(_ request: ScanRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> { finishing([]) }
    func process(_ request: ProcessRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        finishing([
            EngineEvent(id: id, kind: .warning, message: "skipped a check"),
            EngineEvent(id: id, kind: .completed, message: "done"),
        ])
    }
    func batchStart(_ request: BatchStartRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        Events { _ in }
    }
    func batchResume(_ request: BatchResumeRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        finishing([])
    }
    func batchRetry(_ request: BatchRetryRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        finishing([])
    }
    func cancel(_ requestID: UUID) {}
}
