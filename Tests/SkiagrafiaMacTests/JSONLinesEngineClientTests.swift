import Darwin
import Foundation
import Testing
@testable import SkiagrafiaMac

/// Subprocess-boundary tests for the local engine client.
///
/// Every fixture below is a real helper process speaking the JSON Lines
/// protocol badly on purpose: flooding its diagnostic channel, emitting an
/// invalid event, or refusing to honour a cancellation. These are the
/// behaviours a local ML helper actually exhibits, and none of them were
/// covered before.
struct JSONLinesEngineClientTests {

    // MARK: - Fixtures

    /// A helper script that self-destructs, so a client defect cannot leave a
    /// wedged process behind for the rest of the suite.
    private static let watchdogSeconds = 15

    private static func helper(_ body: String) throws -> (url: URL, directory: URL) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("engine-client-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("helper.sh")
        let script = """
        #!/bin/bash
        ( sleep \(watchdogSeconds); kill -9 $$ 2>/dev/null ) >/dev/null 2>&1 &
        read -r _request
        \(body)
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return (url, directory)
    }

    private struct StreamTimedOut: Error {}

    /// Drains a stream, failing rather than hanging when the client stalls.
    private func drain(
        _ stream: AsyncThrowingStream<EngineEvent, Error>,
        within seconds: Double
    ) async throws -> [EngineEvent] {
        try await withThrowingTaskGroup(of: [EngineEvent].self) { group in
            group.addTask {
                var events: [EngineEvent] = []
                for try await event in stream { events.append(event) }
                return events
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw StreamTimedOut()
            }
            guard let first = try await group.next() else { throw StreamTimedOut() }
            group.cancelAll()
            return first
        }
    }

    private func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0
    }

    // MARK: - 2.1 A flooded diagnostic channel must not stall the stream

    /// Catches: the helper's stderr pipe filling its buffer while the client
    /// reads only stdout, which wedges both processes permanently. Nothing
    /// else exercises the diagnostic channel during a run.
    @Test func floodedDiagnosticsDoNotStallTheStream() async throws {
        let id = UUID()
        let fixture = try Self.helper("""
        for i in $(seq 1 4096); do printf '%064d\\n' "$i" >&2; done
        printf '{"version":"1","id":"%s","kind":"completed","message":"done"}\\n' "$ENGINE_TEST_ID"
        """)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let client = JSONLinesEngineClient(
            helperURL: fixture.url,
            environment: ["ENGINE_TEST_ID": id.uuidString]
        )
        let events = try await drain(client.setupStatus(id: id), within: 5)
        #expect(events.map(\.kind) == [.completed])
    }

    // MARK: - 2.2 A failed run must not leave the helper behind

    /// Catches: an orphaned Python helper holding GPU memory after the client
    /// throws mid-stream. `EngineProcessSession.finish()` only clears its
    /// reference, so no code path terminates the child on an error.
    @Test func aMalformedEventTerminatesTheHelper() async throws {
        let id = UUID()
        let fixture = try Self.helper("""
        printf '%s\\n' "$$" > "$ENGINE_TEST_PID_FILE"
        printf 'this is not a protocol event\\n'
        sleep \(Self.watchdogSeconds)
        """)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let pidFile = fixture.directory.appendingPathComponent("helper.pid")

        let client = JSONLinesEngineClient(
            helperURL: fixture.url,
            environment: ["ENGINE_TEST_ID": id.uuidString, "ENGINE_TEST_PID_FILE": pidFile.path]
        )
        await #expect(throws: EngineClientError.self) {
            _ = try await drain(client.setupStatus(id: id), within: 5)
        }

        let recorded = try String(contentsOf: pidFile, encoding: .utf8)
        let pid = try #require(pid_t(recorded.trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(pid, SIGKILL) }

        // Give the client a moment to reap the child it started.
        var remainingChecks = 40
        while isAlive(pid) && remainingChecks > 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
            remainingChecks -= 1
        }
        #expect(!isAlive(pid), "The helper survived a failed run.")
    }

    // MARK: - 2.3 Cancellation must terminate, not merely request

    /// Catches: a helper that accepts the cooperative cancel line and ignores
    /// it, leaving the stream unresolved and its thread blocked. The protocol
    /// makes cancellation cooperative; nothing enforced an upper bound on it.
    @Test func anIgnoredCancellationStillEndsTheStream() async throws {
        let id = UUID()
        let fixture = try Self.helper("""
        printf '{"version":"1","id":"%s","kind":"started","message":"working"}\\n' "$ENGINE_TEST_ID"
        sleep \(Self.watchdogSeconds)
        """)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let client = JSONLinesEngineClient(
            helperURL: fixture.url,
            environment: ["ENGINE_TEST_ID": id.uuidString],
            cancellationGrace: 1
        )
        let stream = client.setupStatus(id: id)

        let timedOut = "<the stream never resolved>"
        let outcome = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                let started = try await iterator.next()
                #expect(started?.kind == .started)
                client.cancel(id)
                // The helper never answers. The client must still resolve the
                // stream once its cancellation grace expires.
                do {
                    while try await iterator.next() != nil {}
                    return ""
                } catch {
                    return error.localizedDescription
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 4_000_000_000)
                return timedOut
            }
            guard let first = try await group.next() else { return timedOut }
            group.cancelAll()
            return first
        }

        #expect(outcome != timedOut, "The stream outlived its cancellation grace.")
        #expect(
            outcome.contains("did not stop when it was cancelled"),
            "Expected the client to report terminating the helper, got: \(outcome)"
        )
    }

    // MARK: - A helper that cannot be reached must not take the app with it

    /// Catches: SIGPIPE. Writing to a pipe whose reader has exited raises it,
    /// its default action ends the whole process, and no Swift `catch` runs.
    @Test func writingToAnExitedHelperThrowsInsteadOfEndingTheApp() throws {
        let pipe = Pipe()
        EngineProcessSession.disableBrokenPipeSignal(on: pipe.fileHandleForWriting)
        // Asked of the descriptor rather than provoked: the failure being
        // guarded against would end the test run itself.
        try #require(fcntl(pipe.fileHandleForWriting.fileDescriptor, F_GETNOSIGPIPE) == 1)
        try pipe.fileHandleForReading.close()
        #expect(throws: (any Error).self) {
            try pipe.fileHandleForWriting.write(contentsOf: Data("x".utf8))
        }
    }

    /// Catches: a helper deaf to SIGTERM -- native code that never returns to
    /// the interpreter -- keeping the stream open and the GPU busy.
    @Test func aHelperThatIgnoresTerminationIsKilled() async throws {
        let id = UUID()
        let fixture = try Self.helper("""
        trap '' TERM
        printf '{"version":"1","id":"%s","kind":"started","message":"working"}\\n' "$ENGINE_TEST_ID"
        for _ in $(seq 1 100); do sleep 0.1; done
        """)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let client = JSONLinesEngineClient(
            helperURL: fixture.url,
            environment: ["ENGINE_TEST_ID": id.uuidString],
            cancellationGrace: 0.2,
            terminationGrace: 0.2
        )
        let started = Date()
        await #expect(throws: EngineClientError.self) {
            for try await event in client.setupStatus(id: id) where event.kind == .started {
                client.cancel(id)
            }
        }
        #expect(Date().timeIntervalSince(started) < 5)
    }
}
