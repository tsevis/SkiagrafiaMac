import Foundation
import Testing
@testable import SkiagrafiaMac

/// Numbers and states that describe a previous attempt, or a fact nobody
/// checked, presented as if they described this one.
struct StaleStateTests {
    private func status(
        total: Int, completed: Int, failed: Int, remaining: Int, skipped: Int = 0
    ) -> EngineBatchStatus {
        var jobs: [EngineBatchJob] = []
        for index in 0..<skipped {
            jobs.append(EngineBatchJob(
                id: "s\(index)", sourceURL: URL(fileURLWithPath: "/in/s\(index).png"),
                status: .skipped, message: nil, layerCount: 0, outputs: nil
            ))
        }
        return EngineBatchStatus(
            batchID: "batch-1",
            outputDirectory: URL(fileURLWithPath: "/out", isDirectory: true),
            total: total, completed: completed, failed: failed,
            remaining: remaining, jobs: jobs
        )
    }

    @Test func resumingDoesNotBorrowTheFirstAttemptsCompletions() throws {
        // 90 of 100 finished in an earlier attempt. The user cancels and
        // resumes; one image takes 60s. Counting all 91 as this run's work
        // reports ~91 images/min and "6s remaining" for nine minutes of work.
        let started = Date()
        let built = BatchLiveMetrics(
            status: status(total: 100, completed: 91, failed: 0, remaining: 9),
            startedAt: started,
            now: started.addingTimeInterval(60),
            finishedBeforeRun: 90
        )

        let metrics = try #require(built)
        #expect(metrics.finishedJobs == 1)
        #expect(metrics.secondsPerJob == 60)
        #expect(metrics.estimatedRemainingSeconds == 540)
    }

    @Test func skippedImagesDoNotInflateTheRate() throws {
        // Skipped jobs consume wall time but were never "finished work".
        let started = Date()
        let built = BatchLiveMetrics(
            status: status(total: 10, completed: 2, failed: 0, remaining: 3, skipped: 5),
            startedAt: started,
            now: started.addingTimeInterval(20),
            finishedBeforeRun: 0
        )

        let metrics = try #require(built)
        #expect(metrics.finishedJobs == 2)
    }

    @Test func aFreshRunIsUnchanged() throws {
        let started = Date()
        let built = BatchLiveMetrics(
            status: status(total: 10, completed: 2, failed: 0, remaining: 8),
            startedAt: started,
            now: started.addingTimeInterval(10),
            finishedBeforeRun: 0
        )

        let metrics = try #require(built)
        #expect(metrics.finishedJobs == 2)
        #expect(metrics.secondsPerJob == 5)
        #expect(metrics.estimatedRemainingSeconds == 40)
    }
}

/// Claims the UI made that the data did not support.
struct MisleadingClaimTests {
    @Test func recordedOutputsNamingNoFilesAreNotAccessible() throws {
        // allSatisfy on an empty array is true, so a job recording 12 layers
        // and no files counted as having validated outputs.
        let root = URL(fileURLWithPath: "/out", isDirectory: true)
        let outputs = EngineOutputMetadata(
            outputDirectory: root.appendingPathComponent("jobs/image-0007"),
            svgURL: nil,
            tiffURLs: []
        )

        #expect(BatchOutputSafety.hasAccessibleRecordedOutputs(outputs, within: root) == false)
    }

    @MainActor
    @Test func anExportThatProducedNothingIsNotReportedAsSuccess() throws {
        let model = WorkspaceModel(engineProvider: { FailingEngineStub() })

        #expect(model.exportProducedFiles == false)
        #expect(model.manualBoxBackendDescription.contains("Check Local Engine"))
    }
}

private struct FailingEngineStub: EngineClient {
    func setupStatus(id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func templates(id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func scan(_ request: ScanRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func process(_ request: ProcessRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func batchStart(_ request: BatchStartRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func batchResume(_ request: BatchResumeRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func batchRetry(_ request: BatchRetryRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func cancel(_ requestID: UUID) {}
}
