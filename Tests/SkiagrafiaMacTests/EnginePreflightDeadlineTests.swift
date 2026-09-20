import Foundation
import Testing
@testable import SkiagrafiaMac

/// A helper that accepts the preflight and then never answers: the shape of an
/// engine stuck loading a model, or of one whose pipes have wedged. It retains
/// every continuation so the stream stays genuinely open.
private final class SilentEngineClient: EngineClient, @unchecked Sendable {
    private let lock = NSLock()
    private var held: [AsyncThrowingStream<EngineEvent, Error>.Continuation] = []

    private func silentStream() -> AsyncThrowingStream<EngineEvent, Error> {
        AsyncThrowingStream { continuation in
            lock.lock()
            held.append(continuation)
            lock.unlock()
        }
    }

    func setupStatus(id: UUID) -> AsyncThrowingStream<EngineEvent, Error> { silentStream() }
    func templates(id: UUID) -> AsyncThrowingStream<EngineEvent, Error> { silentStream() }
    func scan(_ request: ScanRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> { silentStream() }
    func process(_ request: ProcessRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> { silentStream() }
    func batchStart(_ request: BatchStartRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> { silentStream() }
    func batchResume(_ request: BatchResumeRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> { silentStream() }
    func batchRetry(_ request: BatchRetryRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> { silentStream() }
    func cancel(_ requestID: UUID) {}
}

@MainActor
struct EnginePreflightDeadlineTests {

    private func settle(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Catches: a silent helper leaving the workspace in `.checking` forever
    /// with nothing shown to the user. No other test drives a stream that
    /// neither yields nor finishes.
    @Test func aSilentHelperDoesNotLeaveTheWorkspaceChecking() async {
        let workspace = WorkspaceModel(engine: SilentEngineClient(), setupStatusDeadline: 0.5)
        workspace.refreshEngineStatus()
        #expect(workspace.engineReadiness == .checking)

        await settle(2)

        guard case let .unavailable(message) = workspace.engineReadiness else {
            Issue.record("Readiness stayed \(workspace.engineReadiness) past its deadline.")
            return
        }
        #expect(message.contains("did not answer"))
    }

    /// Catches: the same stall in the Batch workspace, which has its own copy
    /// of the preflight and would otherwise never enable or explain itself.
    @Test func aSilentHelperDoesNotLeaveTheBatchChecking() async {
        let batch = BatchModel(
            engineProvider: { SilentEngineClient() },
            setupStatusDeadline: 0.5
        )
        batch.refreshEngineStatus()
        #expect(batch.engineReadiness == .checking)

        await settle(2)

        guard case let .unavailable(message) = batch.engineReadiness else {
            Issue.record("Readiness stayed \(batch.engineReadiness) past its deadline.")
            return
        }
        #expect(message.contains("did not answer"))
    }

    /// Catches: a deadline that fires anyway and overwrites a preflight that
    /// already answered. Guards the fix from becoming a new failure mode.
    @Test func aPromptAnswerIsNotOverwrittenByTheDeadline() async {
        let workspace = WorkspaceModel(
            engine: UnavailableEngineClient(reason: "helper missing"),
            setupStatusDeadline: 0.3
        )
        workspace.refreshEngineStatus()
        await settle(1.5)

        guard case let .unavailable(message) = workspace.engineReadiness else {
            Issue.record("Expected the reported failure, got \(workspace.engineReadiness).")
            return
        }
        #expect(message.contains("helper missing"))
    }
}
