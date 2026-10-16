import Foundation
import Testing
@testable import SkiagrafiaMac

/// Cover the protocol fields that carry information the local core already
/// produces but the app used to discard.
struct EngineCapabilityTests {

    /// Catches: a candidate payload without `children` failing to decode.
    /// The field is additive in protocol v1, so a helper that predates it must
    /// still be readable rather than failing the whole scan.
    @Test func aCandidateWithoutChildrenStillDecodes() throws {
        let line = """
        {"version":"1","id":"6E4B0F1A-0000-1111-2222-333344445555","kind":"candidates",
         "message":"scan","candidates":[{"id":"monitor","label":"monitor",
         "confidence":0.8,"boundingBox":null}]}
        """
        let event = try JSONDecoder().decode(EngineEvent.self, from: Data(line.utf8))
        #expect(event.candidates.first?.children == [])
    }

    /// Catches: child parts being dropped on the way through the protocol.
    /// `discover_parts` is on by default in the core, so a scan identifies the
    /// parts of a parent; without this the native review step never sees them.
    @Test func aCandidateCarriesTheChildPartsTheCoreFound() throws {
        let line = """
        {"version":"1","id":"6E4B0F1A-0000-1111-2222-333344445555","kind":"candidates",
         "message":"scan","candidates":[{"id":"monitor","label":"monitor",
         "confidence":0.8,"boundingBox":null,"children":["screen","stand"]}]}
        """
        let event = try JSONDecoder().decode(EngineEvent.self, from: Data(line.utf8))
        #expect(event.candidates.first?.children == ["screen", "stand"])
    }

    /// Catches: the all-objects composite arriving indistinguishable from a
    /// per-layer export. It already travels inside `tiffURLs`; naming it is
    /// what lets the app treat the whole-subject sidecar as what it is.
    @Test func completionNamesTheAllObjectsComposite() throws {
        let line = """
        {"version":"1","id":"6E4B0F1A-0000-1111-2222-333344445555","kind":"completed",
         "message":"done","outputs":{"outputDirectory":"file:///tmp/run",
         "svgURL":"file:///tmp/run/image.svg",
         "tiffURLs":["file:///tmp/run/image_layer-001.tiff","file:///tmp/run/image_all-objects.tiff"],
         "allObjectsTIFFURL":"file:///tmp/run/image_all-objects.tiff"}}
        """
        let event = try JSONDecoder().decode(EngineEvent.self, from: Data(line.utf8))
        #expect(event.outputs?.allObjectsTIFFURL?.lastPathComponent == "image_all-objects.tiff")
        #expect(event.outputs?.tiffURLs.count == 2)
    }

    /// Catches: a Domain Guide chosen beside the image never reaching the
    /// engine. The batch path has always honoured one; the single-image path
    /// had no way to send it at all.
    @Test func scanAndProcessCanCarryADomainGuide() throws {
        let guideURL = URL(fileURLWithPath: "/tmp/shoot/skiagrafia_guide.toml")
        let scan = ScanRequest(
            sourceURL: URL(fileURLWithPath: "/tmp/shoot/product.png"),
            confirmedLabels: ["product"],
            knowledgePackURL: guideURL
        )
        let process = ProcessRequest(
            sourceURL: URL(fileURLWithPath: "/tmp/shoot/product.png"),
            confirmedLabels: ["product"],
            knowledgePackURL: guideURL,
            outputDirectory: URL(fileURLWithPath: "/tmp/run")
        )
        #expect(scan.knowledgePackURL == guideURL)
        #expect(process.knowledgePackURL == guideURL)
    }
}

import AppKit

@MainActor
struct DomainGuideAdoptionTests {

    private func imageFolder(withGuide: Bool) throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("guide-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let representation = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )
        let png = try #require(representation?.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("product.png"))
        if withGuide {
            try "[domain]\nname = 'Test'\n".write(
                to: directory.appendingPathComponent("skiagrafia_guide.toml"),
                atomically: true, encoding: .utf8
            )
        }
        return directory
    }

    /// Catches: an image imported from a folder that carries the conventional
    /// Domain Guide being processed as though no guide existed. The batch path
    /// has always honoured one; the single-image path ignored it entirely.
    @Test func animageBesideAGuideAdoptsIt() throws {
        let directory = try imageFolder(withGuide: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = WorkspaceModel(engine: UnavailableEngineClient(reason: "test"))

        workspace.loadImage(from: directory.appendingPathComponent("product.png"))

        #expect(workspace.knowledgePackURL?.lastPathComponent == "skiagrafia_guide.toml")
    }

    /// Catches: a guide being invented for a folder that has none.
    @Test func anImageWithoutAGuideAdoptsNothing() throws {
        let directory = try imageFolder(withGuide: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = WorkspaceModel(engine: UnavailableEngineClient(reason: "test"))

        workspace.loadImage(from: directory.appendingPathComponent("product.png"))

        #expect(workspace.knowledgePackURL == nil)
    }
}

struct EngineOutputModeTests {
    /// Catches: a raw value drifting from what the engine accepts. These
    /// strings cross a language boundary, so a rename here would only surface
    /// as a rejected request at run time.
    @Test func rawValuesAreTheStringsTheEngineAccepts() {
        #expect(EngineOutputMode.allCases.map(\.rawValue) == ["vector+bitmap", "vector", "bitmap"])
    }

    /// Catches: a request losing the chosen mode on its way to the engine.
    @Test func processCarriesTheChosenOutputMode() {
        let request = ProcessRequest(
            sourceURL: URL(fileURLWithPath: "/tmp/shoot/product.png"),
            confirmedLabels: ["product"],
            outputMode: .vector,
            outputDirectory: URL(fileURLWithPath: "/tmp/run")
        )
        #expect(request.outputMode == .vector)
    }
}

struct EnginePresetTests {
    private func setupStatus(_ presets: String) throws -> EngineSetupStatus {
        let line = """
        {"version":"1","id":"7A1B2C3D-0000-1111-2222-333344445555","kind":"completed",
         "message":"ready","setupStatus":{"isReady":true,"components":[],"issues":[]\(presets)}}
        """
        let event = try JSONDecoder().decode(EngineEvent.self, from: Data(line.utf8))
        return try #require(event.setupStatus)
    }

    /// Catches: a preflight from a helper that predates presets failing to
    /// decode. The field is additive in protocol v1.
    @Test func aPreflightWithoutPresetsStillDecodes() throws {
        #expect(try setupStatus("").presets.isEmpty)
    }

    /// Catches: the bundled preset the core ships never reaching the app, so a
    /// user has to retype a vocabulary and a selection request that already
    /// exist locally.
    @Test func aPreflightCarriesTheBundledPresets() throws {
        let status = try setupStatus("""
        ,"presets":[{"id":"apple-the-first-50-years","title":"Apple — The First 50 Years",
        "selectionRequest":"Select all clearly visible Apple products"}]
        """)
        #expect(status.presets.count == 1)
        #expect(status.presets.first?.id == "apple-the-first-50-years")
        #expect(status.presets.first?.selectionRequest.hasPrefix("Select all") == true)
    }

    /// Catches: a chosen preset being dropped on the way to the engine.
    @Test func requestsCarryTheChosenPreset() {
        let scan = ScanRequest(
            sourceURL: URL(fileURLWithPath: "/tmp/shoot/product.png"),
            confirmedLabels: [],
            presetID: "apple-the-first-50-years"
        )
        #expect(scan.presetID == "apple-the-first-50-years")
    }
}

struct EngineVLMBackendSettingTests {
    /// Catches: a native choice of semantic backend not reaching the helper.
    /// The adapter never edits the Tkinter application's preferences, so the
    /// only way to select one is a per-launch override.
    @Test func aChosenSemanticBackendReachesTheHelper() throws {
        let defaults = try #require(UserDefaults(suiteName: "vlm-backend-\(UUID().uuidString)"))
        defer { defaults.removeSuite(named: defaults.description) }
        defaults.set("local", forKey: "developmentVLMBackend")

        let environment = EngineClientFactory.helperEnvironment(
            environment: [:],
            defaults: defaults,
            isBundledDevelopmentHelper: false
        )
        #expect(environment["SKIAGRAFIA_ENGINE_VLM_BACKEND"] == "local")
    }

    /// Catches: "automatic" being sent as if it were a backend name. The
    /// engine only knows the three the core's factory can build.
    @Test func theAutomaticChoiceSendsNothing() throws {
        let defaults = try #require(UserDefaults(suiteName: "vlm-auto-\(UUID().uuidString)"))
        defer { defaults.removeSuite(named: defaults.description) }
        defaults.set("automatic", forKey: "developmentVLMBackend")

        let environment = EngineClientFactory.helperEnvironment(
            environment: [:],
            defaults: defaults,
            isBundledDevelopmentHelper: false
        )
        #expect(environment["SKIAGRAFIA_ENGINE_VLM_BACKEND"] == nil)
    }
}

struct EngineProcessingOptionsTests {
    /// Catches: unset options being sent as null. The engine reads an object
    /// of settings, and a request that chose nothing must not arrive carrying
    /// nine explicit nulls.
    @Test func choosingNothingEncodesAnEmptyObject() throws {
        let encoded = try JSONEncoder().encode(EngineProcessingOptions())
        #expect(String(decoding: encoded, as: UTF8.self) == "{}")
    }

    /// Catches: a chosen setting being dropped, and a raw value drifting from
    /// what the engine accepts. These strings cross a language boundary.
    @Test func chosenSettingsSurviveEncoding() throws {
        var options = EngineProcessingOptions()
        options.qualityProfile = .detailed
        options.speckle = 6
        options.solidMasks = true
        options.verifyObjects = true
        options.refineEdges = true
        let object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(options)) as? [String: Any]
        )
        #expect(object.count == 5)
        #expect(object["qualityProfile"] as? String == "detailed")
        #expect(object["speckle"] as? Int == 6)
        #expect(object["solidMasks"] as? Bool == true)
        #expect(object["verifyObjects"] as? Bool == true)
        #expect(object["refineEdges"] as? Bool == true)
    }

    /// Catches: the app's ranges drifting from the ones the core documents.
    @Test func rangesMatchTheCoreDocumentedBounds() {
        #expect(EngineProcessingOptions.cornerThresholdRange == 30...90)
        #expect(EngineProcessingOptions.speckleRange == 2...20)
        #expect(EngineQualityProfile.allCases.map(\.rawValue) == ["fast", "balanced", "detailed"])
        #expect(EngineInterrogationProfile.allCases.map(\.rawValue) == ["fast", "balanced", "deep"])
    }
}

@MainActor
struct BatchTemplateAdoptionTests {
    private func template(unsupported: [EngineTemplateUnsupportedSetting] = []) throws -> EngineTemplate {
        let reported = try JSONEncoder().encode(unsupported)
        let line = """
        {"id":"apple-run","name":"Apple run","createdAt":"2026-02-14T10:00:00+02:00",
         "sourceImage":"product.png","confirmedLabels":["Apple computer","logo"],
         "selectionRequest":"Only the leftmost machine.","outputMode":"vector",
         "processingOptions":{"qualityProfile":"detailed","speckle":6,"interrogationProfile":"deep"},
         "guideName":"Apple — The First 50 Years",
         "unsupported":\(String(decoding: reported, as: UTF8.self))}
        """
        return try JSONDecoder().decode(EngineTemplate.self, from: Data(line.utf8))
    }

    /// Catches: a template being offered but not actually applied. It carries
    /// the labels, the request, the output mode and the settings, and all four
    /// have to land or adopting it means nothing.
    @Test func adoptingATemplateAppliesEverythingItCarries() throws {
        let batch = BatchModel(engineProvider: { UnavailableEngineClient(reason: "test") })
        batch.adopt(try template())

        #expect(batch.confirmedLabels == ["Apple computer", "logo"])
        #expect(batch.selectionRequest == "Only the leftmost machine.")
        #expect(batch.outputMode == .vector)
        #expect(batch.processingOptions.qualityProfile == .detailed)
        #expect(batch.processingOptions.speckle == 6)
        #expect(batch.processingOptions.interrogationProfile == .deep)
    }

    /// Catches: the parts a template asks for that this app cannot apply being
    /// swallowed. A template applied in part, silently, is worse than one not
    /// offered at all.
    @Test func adoptingATemplateSurfacesWhatItCannotApply() throws {
        let batch = BatchModel(engineProvider: { UnavailableEngineClient(reason: "test") })
        #expect(batch.appliedTemplateUnsupported.isEmpty)

        batch.adopt(try template(unsupported: [
            .init(setting: "confirmedChildren", reason: "Parent labels only."),
            .init(setting: "preferredVLM", reason: "Chosen in Settings."),
        ]))

        #expect(batch.appliedTemplateUnsupported.count == 2)
        #expect(batch.appliedTemplateUnsupported.first?.setting == "confirmedChildren")
    }
}

struct RestoredBatchTests {
    private func batchDirectory(jobOutputsExist: Bool) throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("restore-\(UUID().uuidString)", isDirectory: true)
        let jobDirectory = directory.appendingPathComponent("jobs/image-0001", isDirectory: true)
        try FileManager.default.createDirectory(at: jobDirectory, withIntermediateDirectories: true)
        let svg = jobDirectory.appendingPathComponent("product.svg")
        if jobOutputsExist {
            try Data("<svg/>".utf8).write(to: svg)
        }
        let manifest = """
        {"version":1,"batchID":"batch-1",
         "inputDirectoryURL":"\(directory.appendingPathComponent("input").absoluteString)",
         "outputDirectory":"\(directory.absoluteString)",
         "confirmedLabels":["product"],"selectionRequest":"","knowledgePackURL":null,
         "jobs":[{"id":"image-0001",
           "sourceURL":"\(directory.appendingPathComponent("input/product.png").absoluteString)",
           "status":"complete","message":"done","layerCount":2,
           "outputs":{"outputDirectory":"\(jobDirectory.absoluteString)",
                      "svgURL":"\(svg.absoluteString)","tiffURLs":[]},
           "excludedLabels":null,"selectionPolicies":null}]}
        """
        try Data(manifest.utf8)
            .write(to: directory.appendingPathComponent("native-batch-state.json"))
        return directory
    }

    /// Catches: a job recorded as complete being presented as valid after its
    /// outputs have gone. The whole point of re-reading a batch is that a
    /// missing export is queued again rather than reported as finished.
    @Test func aCompletedJobWithMissingOutputsIsQueuedAgain() throws {
        let directory = try batchDirectory(jobOutputsExist: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let restored = try RestoredBatch(directory: directory)

        #expect(restored.status.jobs.first?.status == .pending)
        #expect(restored.status.jobs.first?.outputs == nil)
        #expect(restored.completed == 0)
    }

    /// Catches: the same job being needlessly re-run when its outputs are
    /// still there.
    @Test func aCompletedJobWithItsOutputsIsKept() throws {
        let directory = try batchDirectory(jobOutputsExist: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let restored = try RestoredBatch(directory: directory)

        #expect(restored.status.jobs.first?.status == .complete)
        #expect(restored.completed == 1)
    }

    /// Catches: a manifest describing some other directory being accepted,
    /// which would let one batch's folder present another batch's results.
    @Test func aManifestForAnotherDirectoryIsRefused() throws {
        let real = try batchDirectory(jobOutputsExist: true)
        let impostor = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("restore-impostor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: impostor, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: real)
            try? FileManager.default.removeItem(at: impostor)
        }
        // A real, decodable manifest -- but one that names the other folder.
        try FileManager.default.copyItem(
            at: real.appendingPathComponent("native-batch-state.json"),
            to: impostor.appendingPathComponent("native-batch-state.json")
        )

        #expect(throws: BatchRestoreError.self) {
            _ = try RestoredBatch(directory: impostor)
        }
    }
}
