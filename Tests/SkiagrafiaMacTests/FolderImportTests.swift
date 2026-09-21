import Foundation
import Testing
@testable import SkiagrafiaMac

/// Which folder panel the Batch workspace is asking for.
///
/// Two `fileImporter` modifiers were attached to the same view, each with its
/// own boolean. SwiftUI presents only one of them, so "Choose Folder…" set a
/// flag nothing was listening to and no panel ever appeared.
struct FolderImportTests {
    @MainActor
    @Test func choosingAnInputFolderAsksForThatPanel() {
        let batch = BatchModel(engineProvider: { UnusedEngineStub() })

        batch.requestFolderImport()

        #expect(batch.pendingFolderImport == .inputFolder)
    }

    @MainActor
    @Test func openingAnExistingBatchAsksForThatPanel() {
        let batch = BatchModel(engineProvider: { UnusedEngineStub() })

        batch.requestExistingBatchImport()

        #expect(batch.pendingFolderImport == .existingBatch)
    }

    @MainActor
    @Test func askingForOneReplacesTheOtherRatherThanRacingIt() {
        // A single value cannot hold both, which is the point: two booleans
        // could, and the view could only honour one of them.
        let batch = BatchModel(engineProvider: { UnusedEngineStub() })

        batch.requestFolderImport()
        batch.requestExistingBatchImport()

        #expect(batch.pendingFolderImport == .existingBatch)
    }

    @Test func theHelperPickerAsksForAFileAndTheModelLibraryForAFolder() {
        // Settings had the same two-importer fault. These differ in what they
        // may select, which is the part a single importer has to carry.
        #expect(SettingsPathImport.helperExecutable.allowsFolders == false)
        #expect(SettingsPathImport.modelsDirectory.allowsFolders == true)
    }

    @MainActor
    @Test func nothingIsRequestedByDefault() {
        let batch = BatchModel(engineProvider: { UnusedEngineStub() })

        #expect(batch.pendingFolderImport == nil)
    }
}

private struct UnusedEngineStub: EngineClient {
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

/// What an installed copy needs that a development build does not.
struct InstalledBundleTests {
    @Test func theCoreLocationIsPassedToTheHelperWhenSet() throws {
        let defaults = try #require(UserDefaults(suiteName: "installed-bundle-\(UUID().uuidString)"))
        defaults.set("/Users/someone/AI/ClaudeCode/skiagrafia", forKey: "legacySourcePath")

        let environment = EngineClientFactory.helperEnvironment(
            environment: [:],
            defaults: defaults,
            isBundledDevelopmentHelper: true
        )

        #expect(environment["SKIAGRAFIA_LEGACY_SOURCE"] == "/Users/someone/AI/ClaudeCode/skiagrafia")
    }

    @Test func anUnsetCoreLocationLeavesTheLauncherToFindItAsBefore() throws {
        let defaults = try #require(UserDefaults(suiteName: "installed-bundle-\(UUID().uuidString)"))

        let environment = EngineClientFactory.helperEnvironment(
            environment: [:],
            defaults: defaults,
            isBundledDevelopmentHelper: true
        )

        #expect(environment["SKIAGRAFIA_LEGACY_SOURCE"] == nil)
    }
}
