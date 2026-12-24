import Foundation

/// Local-only JSON Lines client. A helper process is isolated per operation so
/// a stalled or cancelled ML run cannot poison the next request.
final class JSONLinesEngineClient: @unchecked Sendable, EngineClient {
    /// How long a cooperatively cancelled helper is given to report its own
    /// terminal event before the client terminates it.
    static let defaultCancellationGrace: TimeInterval = 5

    /// How long a terminated helper is given to stop the model server it owns
    /// before it is killed. Native code that never returns to the interpreter
    /// never runs the helper's own signal handler.
    static let defaultTerminationGrace: TimeInterval = 4

    /// Diagnostics are advisory, so a grandchild still holding the write end
    /// of the pipe is never allowed to gate an otherwise finished run.
    private static let diagnosticsDrainLimit: TimeInterval = 1

    private let helperURL: URL
    private let environment: [String: String]
    private let cancellationGrace: TimeInterval
    private let terminationGrace: TimeInterval
    private let lock = NSLock()
    private var sessions: [UUID: EngineProcessSession] = [:]

    init(
        helperURL: URL,
        environment: [String: String] = [:],
        cancellationGrace: TimeInterval = JSONLinesEngineClient.defaultCancellationGrace,
        terminationGrace: TimeInterval = JSONLinesEngineClient.defaultTerminationGrace
    ) {
        self.helperURL = helperURL
        self.environment = environment
        self.cancellationGrace = cancellationGrace
        self.terminationGrace = terminationGrace
    }

    func setupStatus(id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        stream(for: EngineWireRequest(id: id, method: .setupStatus, params: SetupStatusRequest()))
    }

    func templates(id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        stream(for: EngineWireRequest(id: id, method: .templates, params: SetupStatusRequest()))
    }

    func scan(_ request: ScanRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        stream(for: EngineWireRequest(id: id, method: .scan, params: request))
    }

    func process(_ request: ProcessRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        stream(for: EngineWireRequest(id: id, method: .process, params: request))
    }

    func batchStart(_ request: BatchStartRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        stream(for: EngineWireRequest(id: id, method: .batchStart, params: request))
    }

    func batchResume(_ request: BatchResumeRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        stream(for: EngineWireRequest(id: id, method: .batchResume, params: request))
    }

    func batchRetry(_ request: BatchRetryRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        stream(for: EngineWireRequest(id: id, method: .batchRetry, params: request))
    }

    func cancel(_ requestID: UUID) {
        lock.lock()
        let session = sessions[requestID]
        lock.unlock()
        session?.sendCancellation()
    }

    private func stream(for request: EngineWireRequest) -> AsyncThrowingStream<EngineEvent, Error> {
        AsyncThrowingStream { continuation in
            let session = EngineProcessSession(
                requestID: request.id,
                cancellationGrace: cancellationGrace,
                terminationGrace: terminationGrace
            )
            register(session, for: request.id)

            // A dedicated thread rather than a detached Task: the run loop is
            // entirely blocking and never suspends, so leaving it on the
            // cooperative pool would hold one of its threads for the length of
            // an ML run and give task cancellation nothing to observe.
            let thread = Thread { [weak self, helperURL, environment] in
                defer { self?.unregister(request.id) }
                do {
                    try Self.run(
                        helperURL: helperURL,
                        environment: environment,
                        request: request,
                        session: session,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            thread.name = "SkiagrafiaMac.engine.\(request.id.uuidString)"
            thread.qualityOfService = .userInitiated
            thread.start()

            // Cancelling the stream asks the helper to stop; the session
            // terminates it if that request goes unanswered.
            continuation.onTermination = { [weak self] termination in
                if case .cancelled = termination {
                    self?.cancel(request.id)
                }
            }
        }
    }

    private func register(_ session: EngineProcessSession, for requestID: UUID) {
        lock.lock()
        sessions[requestID] = session
        lock.unlock()
    }

    private func unregister(_ requestID: UUID) {
        lock.lock()
        sessions.removeValue(forKey: requestID)
        lock.unlock()
    }

    private static func run(
        helperURL: URL,
        environment: [String: String],
        request: EngineWireRequest,
        session: EngineProcessSession,
        continuation: AsyncThrowingStream<EngineEvent, Error>.Continuation
    ) throws {
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            throw EngineClientError.unavailable(
                "The configured engine helper is not executable: \(helperURL.path)"
            )
        }

        let process = Process()
        process.executableURL = helperURL
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, override in override }

        let input = Pipe()
        let output = Pipe()
        let diagnostics = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics

        EngineProcessSession.disableBrokenPipeSignal(on: input.fileHandleForWriting)
        try process.run()
        defer {
            EngineProcessSession.stop(process, killingAfter: session.terminationGrace)
            process.waitUntilExit()
        }

        // The diagnostic channel is drained on its own thread. Reading it only
        // after waitUntilExit deadlocks: the helper blocks writing once the
        // ~64 KB pipe buffer fills, and this thread blocks reading a stdout
        // that can no longer be produced.
        let diagnosticsBuffer = DiagnosticsBuffer()
        let diagnosticsDrained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            diagnosticsBuffer.store(diagnostics.fileHandleForReading.readDataToEndOfFile())
            diagnosticsDrained.signal()
        }

        session.start(process: process, input: input.fileHandleForWriting)
        try session.write(request)

        var unfinished = Data()
        var receivedTerminalEvent = false
        let decoder = JSONDecoder()

        while true {
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty else { break }
            unfinished.append(data)

            while let newline = unfinished.firstIndex(of: 0x0A) {
                let line = unfinished.prefix(upTo: newline)
                unfinished.removeSubrange(...newline)
                guard !line.isEmpty else { continue }

                let event: EngineEvent
                do {
                    event = try decoder.decode(EngineEvent.self, from: line)
                } catch {
                    throw EngineClientError.malformedResponse(
                        "The engine emitted an invalid protocol event: \(error.localizedDescription)"
                    )
                }

                // A cancel acknowledgement has its own request ID. The stream
                // remains concerned only with the operation it started.
                guard event.id == request.id else { continue }
                continuation.yield(event)
                if event.kind.isTerminal {
                    receivedTerminalEvent = true
                    session.closeInput()
                }
            }
        }

        process.waitUntilExit()
        _ = diagnosticsDrained.wait(timeout: .now() + diagnosticsDrainLimit)
        let diagnosticData = diagnosticsBuffer.value
        let wasTerminatedAfterCancellation = session.didTerminate
        session.finish()

        if wasTerminatedAfterCancellation {
            throw EngineClientError.processFailed(
                "The local engine helper did not stop when it was cancelled and was terminated."
            )
        }

        guard process.terminationStatus == 0 else {
            let diagnostic = String(decoding: diagnosticData, as: UTF8.self)
            throw EngineClientError.processFailed(
                diagnostic.isEmpty
                    ? "The local engine helper exited with status \(process.terminationStatus)."
                    : diagnostic
            )
        }

        guard receivedTerminalEvent else {
            throw EngineClientError.malformedResponse(
                "The engine did not finish request \(request.id.uuidString)."
            )
        }
    }
}

/// Accumulates the helper's diagnostic output away from the protocol stream.
private final class DiagnosticsBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func store(_ value: Data) {
        lock.lock()
        data = value
        lock.unlock()
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// `Process` is not Sendable; the state read through this and the signal sent
/// are safe from any thread.
private struct StoppingProcess: @unchecked Sendable {
    let process: Process
}

final class EngineProcessSession: @unchecked Sendable {
    private let requestID: UUID
    private let cancellationGrace: TimeInterval
    let terminationGrace: TimeInterval
    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var cancellationSent = false
    private var terminated = false

    init(requestID: UUID, cancellationGrace: TimeInterval, terminationGrace: TimeInterval) {
        self.terminationGrace = terminationGrace
        self.requestID = requestID
        self.cancellationGrace = cancellationGrace
    }

    /// True once this session had to stop an unresponsive helper itself.
    var didTerminate: Bool {
        lock.lock()
        defer { lock.unlock() }
        return terminated
    }

    func start(process: Process, input: FileHandle) {
        lock.lock()
        self.process = process
        self.input = input
        lock.unlock()
    }

    func write(_ request: EngineWireRequest) throws {
        let data = try JSONEncoder().encode(request)
        // The handle is copied out under the lock and written to OUTSIDE it.
        // A request larger than the pipe buffer blocks until the helper
        // drains it, and holding the lock across that blocked write made
        // cancel() -- which is @MainActor and needs the same lock -- freeze
        // the UI until the helper read its stdin.
        lock.lock()
        let handle = input
        lock.unlock()
        guard let handle else {
            throw EngineClientError.processFailed("The local engine input pipe closed unexpectedly.")
        }
        try Self.write(data + Data([0x0A]), to: handle)
    }

    /// A write to a pipe whose reader has exited raises SIGPIPE, whose default
    /// action ends this whole process before any error can be thrown. With the
    /// signal off for this descriptor, the write fails with EPIPE instead.
    static func disableBrokenPipeSignal(on handle: FileHandle) {
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    /// Asks a helper to exit, and kills it if it is still there after `grace`.
    static func stop(_ process: Process, killingAfter grace: TimeInterval) {
        guard process.isRunning else { return }
        process.terminate()
        let stopping = StoppingProcess(process: process)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + grace) {
            guard stopping.process.isRunning else { return }
            kill(stopping.process.processIdentifier, SIGKILL)
        }
    }

    /// `FileHandle.write(_:)` raises an Objective-C exception on a closed
    /// pipe, which Swift cannot catch: a helper that exits early took the app
    /// down with it instead of reporting its exit status.
    private static func write(_ data: Data, to handle: FileHandle) throws {
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw EngineClientError.processFailed(
                "The local engine helper stopped reading its input: \(error.localizedDescription)"
            )
        }
    }

    func sendCancellation() {
        lock.lock()
        guard !cancellationSent, let input else {
            lock.unlock()
            return
        }
        cancellationSent = true
        let request = EngineWireRequest(method: .cancel, params: CancelRequest(requestID: requestID))
        // An unencodable cancel request must still escalate below, so a
        // failure here is not a reason to leave the helper running.
        let handle = input
        lock.unlock()
        if let data = try? JSONEncoder().encode(request) {
            // Best effort: the escalation below is what guarantees the helper
            // stops, so a pipe that is already gone is not an error here.
            try? Self.write(data + Data([0x0A]), to: handle)
        }

        // Cancellation stays cooperative, as the protocol specifies, but it is
        // no longer unbounded: a helper that cannot reach its own cancel point
        // is stopped rather than left holding the pipe open.
        DispatchQueue.global(qos: .userInitiated)
            .asyncAfter(deadline: .now() + cancellationGrace) { [weak self] in
                self?.terminate()
            }
    }

    /// Stops an unresponsive helper. Doing nothing once the run has finished
    /// keeps a late escalation from reaching an unrelated process.
    func terminate() {
        lock.lock()
        let running = process
        process = nil
        lock.unlock()
        guard let running, running.isRunning else { return }
        // Recorded only when a process was actually still running and is being
        // stopped. Setting it for one that had already exited on its own made
        // the run report "did not stop when it was cancelled" after a clean,
        // timely cancellation.
        lock.lock()
        terminated = true
        lock.unlock()
        Self.stop(running, killingAfter: terminationGrace)
    }

    func closeInput() {
        lock.lock()
        input?.closeFile()
        input = nil
        lock.unlock()
    }

    func finish() {
        closeInput()
        lock.lock()
        process = nil
        lock.unlock()
    }
}
