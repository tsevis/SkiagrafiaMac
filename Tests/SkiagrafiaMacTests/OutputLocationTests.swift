import Foundation
import Testing
@testable import SkiagrafiaMac

/// Where finished work is written.
///
/// Both workspaces used to build a path inside the application's own support
/// folder and write there without asking. Nothing named that folder in the
/// interface, so the only way to reach a finished run was "Show in Finder".
struct OutputLocationTests {
    @Test func aChosenFolderIsWhereARunWrites() throws {
        let chosen = try makeFolder()
        defer { try? FileManager.default.removeItem(at: chosen) }

        let root = try OutputLocation.resolve(configured: chosen)

        #expect(root == chosen.standardizedFileURL)
    }

    @Test func choosingNothingStillWritesWhereItAlwaysDid() throws {
        // The folder people already have runs in. Changing where an unset
        // preference points would strand them.
        let root = try OutputLocation.resolve(configured: nil)

        #expect(root.lastPathComponent == "Skiagrafia")
        #expect(root.deletingLastPathComponent().lastPathComponent == "Application Support")
    }

    @Test func batchAndSingleImageRunsKeepSeparateShelves() throws {
        // One chosen folder holds both kinds of run. Without the shelf they
        // would interleave, and a chosen folder full of mixed run names is
        // not something anyone can read.
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let batch = try OutputLocation.directory(in: root, shelf: .batch, named: "batch-1")
        let export = try OutputLocation.directory(in: root, shelf: .exports, named: "page-1")

        #expect(batch == root.appendingPathComponent("Batch/batch-1").standardizedFileURL)
        #expect(export == root.appendingPathComponent("Exports/page-1").standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: batch.path))
        #expect(FileManager.default.fileExists(atPath: export.path))
    }

    @Test func aFolderThatCannotBeWrittenToIsRefusedBeforeTheRunStarts() throws {
        // Otherwise the refusal arrives from the helper, after the wait.
        let chosen = try makeFolder()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: chosen.path)
            try? FileManager.default.removeItem(at: chosen)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: chosen.path)

        #expect(throws: OutputLocationError.notWritable(chosen.standardizedFileURL)) {
            try OutputLocation.resolve(configured: chosen)
        }
    }

    @Test func aFolderThatHasSinceBeenMovedAwayIsRefused() throws {
        // A saved choice outlives the folder it named.
        let chosen = try makeFolder()
        try FileManager.default.removeItem(at: chosen)

        #expect(throws: OutputLocationError.missing(chosen.standardizedFileURL)) {
            try OutputLocation.resolve(configured: chosen)
        }
    }

    @Test func aFileWhereAFolderShouldBeIsRefused() throws {
        let parent = try makeFolder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let file = parent.appendingPathComponent("not-a-folder")
        try Data([0x00]).write(to: file)

        #expect(throws: OutputLocationError.notAFolder(file.standardizedFileURL)) {
            try OutputLocation.resolve(configured: file)
        }
    }
}

/// The wiring between the folder Settings names and the run that writes into
/// it. A mismatch here is silent: every run keeps landing in the default and
/// the chosen folder simply never fills.
@MainActor
struct ResultsFolderAccessTests {
    @Test func theFolderSettingsNamesIsTheFolderARunIsHanded() throws {
        let chosen = try makeFolder()
        defer { try? FileManager.default.removeItem(at: chosen) }
        let defaults = try #require(UserDefaults(suiteName: "results-folder-\(UUID().uuidString)"))
        let authorizations = FolderAuthorizationStore(defaults: defaults)
        try authorizations.save(chosen, for: .resultsFolder, readOnly: false)

        let access = ResultsFolderAccess(authorizations: authorizations)

        #expect(access.current() == chosen)
    }

    @Test func theResultsPickerAsksForAFolder() {
        // It selects a destination to write into. Offering files would make
        // the only useful choice unselectable.
        #expect(SettingsPathImport.resultsFolder.allowsFolders == true)
    }
}

private func makeFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.standardizedFileURL
}
