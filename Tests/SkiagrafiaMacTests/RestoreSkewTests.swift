import Foundation
import Testing
@testable import SkiagrafiaMac

/// A restored manifest whose URLs are not in the form every consumer uses.
struct RestoreSkewTests {
    private func manifest(sourcePath: String, outputDirectory: URL) -> Data {
        let json = """
        {
          "version": 1,
          "batchID": "batch-1",
          "outputDirectory": "\(outputDirectory.absoluteString)",
          "inputDirectoryURL": "file:///in/",
          "confirmedLabels": ["computer"],
          "selectionRequest": "",
          "outputMode": "vector+bitmap",
          "jobs": [
            {
              "id": "image-0001-abc",
              "sourceURL": "file://\(sourcePath)",
              "stagedSourceURL": "\(outputDirectory.absoluteString).engine-input/image-0001-abc-a.png",
              "status": "complete",
              "message": "Completed with 1 real layer",
              "layerCount": 1,
              "outputs": null,
              "excludedLabels": [],
              "selectionPolicies": []
            }
          ]
        }
        """
        return Data(json.utf8)
    }

    @Test func restoredSourceURLsAreInTheFormEveryConsumerUses() throws {
        // `loadFolder` standardizes, `excludedLabels(for:)` standardizes on
        // read, and the Triage guards compare against the standardized URL.
        // A manifest written with `/private/var/...` therefore produced a
        // card whose every Triage menu item was a silent no-op.
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("skew-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let stagedDirectory = directory.appendingPathComponent(".engine-input", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedDirectory, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: stagedDirectory.appendingPathComponent("image-0001-abc-a.png").path,
            contents: Data([0x89])
        )
        let nonStandard = "/private/tmp/./sources/a.png"
        try manifest(sourcePath: nonStandard, outputDirectory: directory.standardizedFileURL)
            .write(to: directory.appendingPathComponent("native-batch-state.json"))

        let restored = try RestoredBatch(directory: directory)

        let expected = URL(fileURLWithPath: nonStandard).standardizedFileURL
        #expect(restored.imageURLs == [expected])
        #expect(restored.status.jobs[0].sourceURL == expected)
    }

    @Test func aMovedBatchFolderSaysSoInsteadOfDenyingItIsABatch() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("moved-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // A manifest recording a different home: exactly what a moved folder
        // looks like, and security-scoped bookmarks follow the move.
        try manifest(
            sourcePath: "/in/a.png",
            outputDirectory: URL(fileURLWithPath: "/somewhere/else", isDirectory: true)
        ).write(to: directory.appendingPathComponent("native-batch-state.json"))

        #expect(throws: BatchRestoreError.movedFromRecordedLocation) {
            _ = try RestoredBatch(directory: directory)
        }
    }
}
