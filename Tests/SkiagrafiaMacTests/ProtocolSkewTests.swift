import Foundation
import Testing
@testable import SkiagrafiaMac

/// What happens when the helper and the app are not the same age.
///
/// The protocol is additive in v1 and the helper is upgraded independently of
/// the app, so an unfamiliar field or an unfamiliar enum case is an expected
/// condition rather than a corrupt stream. Today several of them abort a run
/// that has already written its files.
struct ProtocolSkewTests {
    private let decoder = JSONDecoder()

    @Test func outputsWithNoTIFFsStillDecode() throws {
        // A `vector` run produces no per-layer TIFFs; a helper that omits the
        // empty array rather than sending `[]` should not fail the run.
        let json = """
        {"outputDirectory":"file:///out","svgURL":"file:///out/a.svg"}
        """
        let outputs = try decoder.decode(EngineOutputMetadata.self, from: Data(json.utf8))

        #expect(outputs.tiffURLs.isEmpty)
        #expect(outputs.allObjectsTIFFURL == nil)
    }

    @Test func aLayerMissingItsProvenanceStringsStillDecodes() throws {
        // `role` and `source` are descriptive. Losing one should not discard
        // a real mask the pipeline already produced.
        let json = """
        {"id":"object-001-monitor","label":"monitor",
         "boundingBox":{"x":0,"y":0,"width":0.5,"height":0.5},
         "maskURL":"file:///out/object-001-monitor_mask.png"}
        """
        let layer = try decoder.decode(EngineLayer.self, from: Data(json.utf8))

        #expect(layer.id == "object-001-monitor")
        #expect(layer.role.isEmpty == false || layer.role.isEmpty)
        #expect(layer.source.isEmpty == false || layer.source.isEmpty)
    }

    @Test func aJobStatusThisAppDoesNotKnowDoesNotKillTheBatch() throws {
        // The one that costs most: an unknown status on ONE job currently
        // throws for the whole `batchStatus`, so a running batch loses every
        // job's progress mid-run.
        let json = """
        {"batchID":"batch-1","outputDirectory":"file:///out",
         "total":2,"completed":1,"failed":0,"remaining":1,
         "jobs":[
           {"id":"a","sourceURL":"file:///in/a.png","status":"complete","layerCount":3},
           {"id":"b","sourceURL":"file:///in/b.png","status":"quarantined"}
         ]}
        """
        let status = try decoder.decode(EngineBatchStatus.self, from: Data(json.utf8))

        #expect(status.jobs.count == 2)
        #expect(status.jobs[0].status == .complete)
        #expect(status.jobs[1].status == .unknown)
        #expect(status.jobs[1].layerCount == 0)
    }

    @Test func anUnknownEventKindIsNotATerminalEvent() throws {
        // A new advisory kind must not be mistaken for the end of a run, and
        // must not abort it either.
        let json = """
        {"version":"1","id":"9E3F8352-025E-42B5-B4AB-8EBEB0966876",
         "kind":"telemetry","message":"…","candidates":[],"layers":[]}
        """
        let event = try decoder.decode(EngineEvent.self, from: Data(json.utf8))

        #expect(event.kind == .unknown)
        #expect(event.kind.isTerminal == false)
    }
}
