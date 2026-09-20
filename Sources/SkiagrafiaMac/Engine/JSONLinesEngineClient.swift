import Foundation

/// Local-only JSON Lines client. A helper process is isolated per operation so
/// a stalled or cancelled ML run cannot poison the next request.
final class JSONLinesEngineClient: @unchecked Sendable, EngineClient {
    /// How long a cooperatively cancelled helper is given to report its own
    /// terminal event before the client terminates it.
    static let defaultCancellationGrace: TimeInterval = 5

    private let helperURL: URL
    private let environment: [String: String]
    private let cancellationGrace: TimeInterval
    private let lock = NSLock()
    private var sessions: [UUID: EngineProcessSession] = [:]

    init(
        helperURL: URL,
        environment: [String: String] = [:],
        cancellationGrace: TimeInterval = JSONLinesEngineClient.defaultCancellationGrace
    ) {
        self.helperURL = helperURL
        self.environment = environment
        self.cancellationGrace = cancellationGrace
    }

    func setupStatus(id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        stream(for: EngineWireRequest(id: id, method: .setupStatus, params: SetupStatusRequest()))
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
            let session = EngineProcessSession(requestID: request.id)
            register(session, for: request.id)

            let task = Task.detached(priority: .userInitiated) { [helperURL, environment] in
                defer { self.unregister(request.id) }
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

            continuation.onTermination = { [weak self] termination in
                if case .cancelled = termination {
                    self?.cancel(request.id)
                }
                task.cancel()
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

        try process.run()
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
        let diagnosticData = diagnostics.fileHandleForReading.readDataToEndOfFile()
        session.finish()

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

private final class EngineProcessSession: @unchecked Sendable {
    private let requestID: UUID
    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var cancellationSent = false

    init(requestID: UUID) {
        self.requestID = requestID
    }

    func start(process: Process, input: FileHandle) {
        lock.lock()
        self.process = process
        self.input = input
        lock.unlock()
    }

    func write(_ request: EngineWireRequest) throws {
        let data = try JSONEncoder().encode(request)
        lock.lock()
        defer { lock.unlock() }
        guard let input else {
            throw EngineClientError.processFailed("The local engine input pipe closed unexpectedly.")
        }
        input.write(data)
        input.write(Data([0x0A]))
    }

    func sendCancellation() {
        lock.lock()
        defer { lock.unlock() }
        guard !cancellationSent, let input else { return }
        cancellationSent = true
        let request = EngineWireRequest(method: .cancel, params: CancelRequest(requestID: requestID))
        guard let data = try? JSONEncoder().encode(request) else { return }
        input.write(data)
        input.write(Data([0x0A]))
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
