import Foundation
import Testing
@testable import SkiagrafiaMac

/// What a batch job tells the operator about work it completed imperfectly.
///
/// The helper computes these and, until recently, threw them away; now it
/// sends them per job. A run of 231 images produced 2790 events and not one
/// warning, so nothing on this side had ever been asked to carry them.
struct BatchWarningTests {
    private func job(warningsJSON: String) -> String {
        """
        {
          "id": "image-0001-abc123",
          "sourceURL": "file:///input/product.png",
          "status": "complete",
          "message": "Completed with 3 real layers",
          "layerCount": 3,
          "outputs": null
          \(warningsJSON)
        }
        """
    }

    @Test func aJobCarriesTheWarningsTheHelperSent() throws {
        let decoded = try JSONDecoder().decode(
            EngineBatchJob.self,
            from: Data(job(warningsJSON: """
            , "warnings": ["Empty or tiny mask for 'button' (x10)", "Stopped at 64 object instances"]
            """).utf8)
        )

        #expect(decoded.warnings == [
            "Empty or tiny mask for 'button' (x10)",
            "Stopped at 64 object instances",
        ])
    }

    @Test func aHelperThatPredatesBatchWarningsStillDecodes() throws {
        // Additive in protocol v1, exactly as `children` is for a candidate.
        let decoded = try JSONDecoder().decode(
            EngineBatchJob.self,
            from: Data(job(warningsJSON: "").utf8)
        )

        #expect(decoded.warnings.isEmpty)
    }

    @Test func aBatchSummarisesHowManyImagesReportedSomething() throws {
        // One line the operator can act on, rather than making them open
        // every row of a 231-image run to find the three that said anything.
        let status = EngineBatchStatus(
            batchID: "batch-abc123",
            outputDirectory: URL(fileURLWithPath: "/out", isDirectory: true),
            total: 3,
            completed: 3,
            failed: 0,
            remaining: 0,
            jobs: [
                EngineBatchJob(
                    id: "a", sourceURL: URL(fileURLWithPath: "/in/a.png"),
                    status: .complete, message: nil, layerCount: 1, outputs: nil,
                    warnings: ["Stopped at 64 object instances"]
                ),
                EngineBatchJob(
                    id: "b", sourceURL: URL(fileURLWithPath: "/in/b.png"),
                    status: .complete, message: nil, layerCount: 1, outputs: nil,
                    warnings: []
                ),
                EngineBatchJob(
                    id: "c", sourceURL: URL(fileURLWithPath: "/in/c.png"),
                    status: .complete, message: nil, layerCount: 1, outputs: nil,
                    warnings: ["Glyphs could not be validated", "Could not locate 'computer'"]
                ),
            ]
        )

        #expect(status.warningCount == 3)
        #expect(status.imagesWithWarnings == 2)
    }

    @Test func reopeningABatchFolderKeepsTheWarningsItRecorded() throws {
        // The manifest is the only record once the helper has exited, so a
        // restored job that drops them reports a clean run that was not.
        let manifest = """
        {
          "id": "image-0001-abc123",
          "sourceURL": "file:///input/product.png",
          "status": "complete",
          "message": "Completed with 3 real layers",
          "layerCount": 3,
          "outputs": null,
          "warnings": ["Glyphs for 'letters' could not be validated individually"]
        }
        """
        let persisted = try JSONDecoder().decode(
            PersistedBatchJob.self,
            from: Data(manifest.utf8)
        )

        #expect(persisted.warnings == ["Glyphs for 'letters' could not be validated individually"])
    }

    @Test func aCleanBatchSummarisesNothing() throws {
        let status = EngineBatchStatus(
            batchID: "batch-abc123",
            outputDirectory: URL(fileURLWithPath: "/out", isDirectory: true),
            total: 1, completed: 1, failed: 0, remaining: 0,
            jobs: [
                EngineBatchJob(
                    id: "a", sourceURL: URL(fileURLWithPath: "/in/a.png"),
                    status: .complete, message: nil, layerCount: 1, outputs: nil,
                    warnings: []
                )
            ]
        )

        #expect(status.warningCount == 0)
        #expect(status.imagesWithWarnings == 0)
    }
}
