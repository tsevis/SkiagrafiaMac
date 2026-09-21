import Foundation
import Testing
@testable import SkiagrafiaMac

/// Choosing where finished work goes, from the column where a run is set up.
///
/// It was reachable only from Settings, which is not where anyone decides
/// what a run produces: the Output picker is in the sidebar, and where that
/// output lands belongs beside it.
@MainActor
struct ResultsFolderBesideTheRunTests {
    @Test func aFolderChosenBesideTheRunIsTheOneSettingsShows() throws {
        // One folder, whichever column named it. Two views over separate
        // copies would disagree the moment either changed.
        let chosen = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: chosen) }
        let authorizations = try makeScratchAuthorizations()

        let fromTheRun = ResultsFolderAccess(authorizations: authorizations)
        fromTheRun.choose(chosen)

        #expect(fromTheRun.url == chosen)
        #expect(ResultsFolderAccess(authorizations: authorizations).url == chosen)
    }

    @Test func aRefusedFolderLeavesRunsWhereTheyWere() throws {
        // The refusal must not half-apply: reporting the fault while quietly
        // pointing runs at an unwritable folder is worse than either.
        let good = try makeScratchFolder()
        let bad = try makeScratchFolder()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bad.path)
            try? FileManager.default.removeItem(at: good)
            try? FileManager.default.removeItem(at: bad)
        }
        let resultsFolder = ResultsFolderAccess(authorizations: try makeScratchAuthorizations())
        resultsFolder.choose(good)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: bad.path)

        resultsFolder.choose(bad)

        #expect(resultsFolder.url == good)
        #expect(resultsFolder.refusal?.contains("cannot be written to") == true)
    }

    @Test func theBatchPanelTellsAResultsFolderFromAnInputFolder() throws {
        // One importer serves every panel this view raises, so the panels are
        // told apart by what was asked for, not by which one appeared.
        let chosen = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: chosen) }
        let batch = BatchModel(
            engineProvider: { UnusedEngineStub() },
            folderAuthorizations: try makeScratchAuthorizations()
        )

        batch.requestResultsFolderImport()
        batch.folderPanelDidDismiss()
        batch.completeFolderImport(with: .success([chosen]))

        #expect(batch.resultsFolder.url == chosen)
        #expect(batch.inputDirectoryURL == nil)
    }

    @Test func theWorkspacePanelTellsAResultsFolderFromAnImage() throws {
        // The single-image importer had one boolean and one content type. A
        // folder arriving through it would have been opened as an image.
        let chosen = try makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: chosen) }
        let workspace = WorkspaceModel(
            engineProvider: { UnusedEngineStub() },
            folderAuthorizations: try makeScratchAuthorizations()
        )

        workspace.requestResultsFolderImport()
        workspace.importPanelDidDismiss()
        workspace.completeImport(with: .success([chosen]))

        #expect(workspace.resultsFolder.url == chosen)
        #expect(workspace.importedImage == nil)
    }

    @Test func theResultsPanelAsksForAFolderAndTheImagePanelForAnImage() {
        #expect(WorkspaceImport.resultsFolder.allowsFolders == true)
        #expect(WorkspaceImport.image.allowsFolders == false)
    }
}

private func makeScratchFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.standardizedFileURL
}

private func makeScratchAuthorizations() throws -> FolderAuthorizationStore {
    let defaults = try #require(UserDefaults(suiteName: "results-beside-run-\(UUID().uuidString)"))
    return FolderAuthorizationStore(defaults: defaults)
}
