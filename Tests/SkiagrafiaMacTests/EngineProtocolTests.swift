import Foundation
import Testing
@testable import SkiagrafiaMac

struct EngineProtocolTests {
    @Test func setupStatusRequestAndTypedResultRoundTrip() throws {
        let request = EngineWireRequest(
            id: UUID(uuidString: "E0D541E1-5309-4AA8-9BF9-D700D05D465D")!,
            method: .setupStatus,
            params: SetupStatusRequest()
        )
        let decodedRequest = try JSONDecoder().decode(
            EngineWireRequest.self,
            from: JSONEncoder().encode(request)
        )
        let event = EngineEvent(
            id: request.id,
            kind: .completed,
            message: "Local engine needs attention",
            fractionCompleted: 1,
            setupStatus: EngineSetupStatus(
                isReady: false,
                legacySourceURL: URL(fileURLWithPath: "/tmp/skiagrafia", isDirectory: true),
                pythonVersion: "3.12.11",
                configuredSegmentationBackend: "mlx-sam3",
                effectiveSegmentationBackend: "mlx-sam3",
                issues: [
                    EngineSetupIssue(
                        id: "mlx-python-version",
                        severity: .error,
                        message: "Python 3.13+ is required",
                        remediation: "Select SAM 2.1"
                    ),
                ]
            )
        )
        let decodedEvent = try JSONDecoder().decode(EngineEvent.self, from: JSONEncoder().encode(event))

        #expect(decodedRequest == request)
        #expect(decodedRequest.setupStatusRequest != nil)
        #expect(decodedEvent.setupStatus?.isReady == false)
        #expect(decodedEvent.setupStatus?.issues.first?.severity == .error)
    }

    @Test func setupStatusComponentsRoundTripWithoutChangingV1Envelope() throws {
        let status = EngineSetupStatus(
            isReady: false,
            legacySourceURL: nil,
            pythonVersion: "3.12.11",
            configuredSegmentationBackend: "mlx-sam3",
            effectiveSegmentationBackend: "mlx-sam3",
            issues: [],
            components: [
                EngineSetupComponent(
                    id: "helper",
                    title: "Development helper",
                    state: .ready,
                    detail: "Bundled adapter is running.",
                    remediation: nil
                ),
                EngineSetupComponent(
                    id: "semantic-vlm",
                    title: "Semantic VLM runtime",
                    state: .warning,
                    detail: "Configured local service is intentionally not probed.",
                    remediation: "Start the local service before Scan."
                ),
                EngineSetupComponent(
                    id: "mlx-sam3",
                    title: "MLX SAM 3 requirements",
                    state: .error,
                    detail: "Python 3.13 is missing.",
                    remediation: "Configure a local Python 3.13 runtime."
                ),
            ]
        )

        let decoded = try JSONDecoder().decode(
            EngineSetupStatus.self,
            from: JSONEncoder().encode(status)
        )

        #expect(decoded.components.map(\.id) == ["helper", "semantic-vlm", "mlx-sam3"])
        #expect(decoded.components.last?.state == .error)
    }

    @Test func scanRequestUsesVersionOneAndRoundTrips() throws {
        let request = EngineWireRequest(
            id: UUID(uuidString: "16B4686A-08D3-4C11-8EE0-E31BEEA10C93")!,
            method: .scan,
            params: ScanRequest(
                sourceURL: URL(fileURLWithPath: "/tmp/portrait.png"),
                confirmedLabels: ["face", "hair"],
                selectionRequest: "Only the leftmost portrait; exclude labels."
            )
        )

        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(EngineWireRequest.self, from: data)

        #expect(decoded == request)
        #expect(decoded.version == "1")
        #expect(decoded.scanRequest?.selectionRequest == "Only the leftmost portrait; exclude labels.")
    }

    @Test func processRequestKeepsLocalOutputMetadataTyped() throws {
        let manualBox = ManualDetection(
            id: UUID(uuidString: "4CBF66D4-BC0B-46B4-9610-4AFA8C700AE5")!,
            label: "vase",
            boundingBox: NormalizedRect(x: 0.125, y: 0.25, width: 0.5, height: 0.375)
        )
        let request = EngineWireRequest(
            id: UUID(uuidString: "81B99EF1-265E-4D80-89A2-D5B75403775E")!,
            method: .process,
            params: ProcessRequest(
                sourceURL: URL(fileURLWithPath: "/tmp/source.png"),
                confirmedLabels: ["vase"],
                selectionRequest: "Select the largest vase only.",
                manualDetections: [manualBox],
                outputDirectory: URL(fileURLWithPath: "/tmp/Skiagrafia/Exports/run-1", isDirectory: true)
            )
        )

        let decoded = try JSONDecoder().decode(EngineWireRequest.self, from: JSONEncoder().encode(request))

        #expect(decoded.method == .process)
        #expect(decoded.processRequest?.confirmedLabels == ["vase"])
        #expect(decoded.processRequest?.selectionRequest == "Select the largest vase only.")
        #expect(decoded.processRequest?.manualDetections == [manualBox])
        #expect(decoded.processRequest?.outputDirectory.isFileURL == true)
        #expect(decoded.processRequest?.outputDirectory.lastPathComponent == "run-1")
    }

    @Test func layerEventDecodesActualMaskAndExportPaths() throws {
        let event = EngineEvent(
            id: UUID(uuidString: "51ACD445-7C7A-4327-816A-2CD05D4E4B0B")!,
            kind: .completed,
            message: "Local processing complete",
            fractionCompleted: 1,
            layers: [
                EngineLayer(
                    id: "layer-001-vase",
                    label: "vase",
                    role: "parent",
                    parentID: nil,
                    parentLabel: nil,
                    confidence: 0.91,
                    source: "grounded-sam",
                    boundingBox: NormalizedRect(x: 0.1, y: 0.2, width: 0.4, height: 0.5),
                    maskURL: URL(fileURLWithPath: "/tmp/layer-001-vase_mask.png"),
                    alphaURL: URL(fileURLWithPath: "/tmp/layer-001-vase.tiff")
                ),
            ],
            outputs: EngineOutputMetadata(
                outputDirectory: URL(fileURLWithPath: "/tmp/Skiagrafia/Exports/run-1", isDirectory: true),
                svgURL: URL(fileURLWithPath: "/tmp/run-1.svg"),
                tiffURLs: [URL(fileURLWithPath: "/tmp/layer-001-vase.tiff")]
            )
        )

        let decoded = try JSONDecoder().decode(EngineEvent.self, from: JSONEncoder().encode(event))

        #expect(decoded.layers.count == 1)
        #expect(decoded.layers[0].maskURL.pathExtension == "png")
        #expect(decoded.layers[0].boundingBox == NormalizedRect(x: 0.1, y: 0.2, width: 0.4, height: 0.5))
        #expect(decoded.outputs?.svgURL?.pathExtension == "svg")
        #expect(decoded.outputs?.tiffURLs.count == 1)
    }

    @Test func batchRequestsAndPerJobOutputMetadataRoundTrip() throws {
        let inputURL = URL(fileURLWithPath: "/tmp/reviewed-input", isDirectory: true)
        let outputURL = URL(fileURLWithPath: "/tmp/Skiagrafia/Batch/run-1", isDirectory: true)
        let request = EngineWireRequest(
            id: UUID(uuidString: "2D48DC2A-5BE5-4652-BD0B-6997A992F907")!,
            method: .batchStart,
            params: BatchStartRequest(
                inputDirectoryURL: inputURL,
                sourceURLs: [inputURL.appendingPathComponent("product.png")],
                confirmedLabels: ["product"],
                selectionRequest: "Select the largest product only.",
                knowledgePackURL: inputURL.appendingPathComponent("skiagrafia_guide.toml"),
                triageDecisions: [
                    BatchTriageDecision(
                        sourceURL: inputURL.appendingPathComponent("product.png"),
                        excludedLabels: [],
                        selectionPolicies: [
                            BatchLabelSelectionPolicy(label: "product", selection: .largest),
                        ]
                    ),
                ],
                outputDirectory: outputURL
            )
        )
        let status = EngineBatchStatus(
            batchID: "batch-123",
            outputDirectory: outputURL,
            total: 1,
            completed: 1,
            failed: 0,
            remaining: 0,
            jobs: [
                EngineBatchJob(
                    id: "image-0001-123",
                    sourceURL: inputURL.appendingPathComponent("product.png"),
                    status: .complete,
                    message: "Completed with 1 real layer",
                    layerCount: 1,
                    outputs: EngineOutputMetadata(
                        outputDirectory: outputURL.appendingPathComponent("jobs/image-0001-123", isDirectory: true),
                        svgURL: outputURL.appendingPathComponent("jobs/image-0001-123/product.svg"),
                        tiffURLs: [outputURL.appendingPathComponent("jobs/image-0001-123/product.tiff")]
                    )
                )
            ]
        )
        let event = EngineEvent(
            id: request.id,
            kind: .completed,
            message: "Local batch complete: 1 complete, 0 failed",
            fractionCompleted: 1,
            batchStatus: status
        )

        let decodedRequest = try JSONDecoder().decode(EngineWireRequest.self, from: JSONEncoder().encode(request))
        let decodedEvent = try JSONDecoder().decode(EngineEvent.self, from: JSONEncoder().encode(event))

        #expect(decodedRequest.batchStartRequest?.sourceURLs.count == 1)
        #expect(decodedRequest.batchStartRequest?.confirmedLabels == ["product"])
        #expect(decodedRequest.batchStartRequest?.selectionRequest == "Select the largest product only.")
        #expect(decodedRequest.batchStartRequest?.knowledgePackURL?.lastPathComponent == "skiagrafia_guide.toml")
        #expect(decodedRequest.batchStartRequest?.triageDecisions.first?.selectionPolicies == [
            BatchLabelSelectionPolicy(label: "product", selection: .largest),
        ])
        #expect(decodedEvent.batchStatus?.jobs.first?.status == .complete)
        #expect(decodedEvent.batchStatus?.jobs.first?.outputs?.tiffURLs.count == 1)

        let retryRequest = EngineWireRequest(
            id: UUID(uuidString: "07C5D38C-F02C-445B-B018-C45A5D71F014")!,
            method: .batchRetry,
            params: BatchRetryRequest(outputDirectory: outputURL, jobIDs: ["image-0001-123"])
        )
        let decodedRetry = try JSONDecoder().decode(EngineWireRequest.self, from: JSONEncoder().encode(retryRequest))
        #expect(decodedRetry.batchRetryRequest?.jobIDs == ["image-0001-123"])
    }

    @Test @MainActor func batchModelRestoresARealNativeManifestForResume() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let inputDirectory = root.appendingPathComponent("input", isDirectory: true)
        let outputDirectory = root.appendingPathComponent("output", isDirectory: true)
        let sourceURL = inputDirectory.appendingPathComponent("product.png")
        try fileManager.createDirectory(at: inputDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        try Data("local test image".utf8).write(to: sourceURL)
        defer { try? fileManager.removeItem(at: root) }

        let manifest: [String: Any] = [
            "version": 1,
            "batchID": "batch-test",
            "inputDirectoryURL": inputDirectory.absoluteString,
            "outputDirectory": outputDirectory.absoluteString,
            "confirmedLabels": ["product"],
            "selectionRequest": "Keep only the largest product; exclude captions.",
            "jobs": [
                [
                    "id": "image-0001-test",
                    "sourceURL": sourceURL.absoluteString,
                    "status": "pending",
                    "message": "Interrupted before completion; ready to resume",
                    "layerCount": 0,
                    "outputs": NSNull(),
                    "excludedLabels": [],
                    "selectionPolicies": [
                        ["label": "product", "selection": "largest"],
                    ],
                ],
            ],
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try manifestData.write(to: outputDirectory.appendingPathComponent("native-batch-state.json"))

        let batch = BatchModel(engineProvider: { UnavailableEngineClient(reason: "test") })
        batch.restoreBatch(from: outputDirectory)

        #expect(batch.inputDirectoryURL == inputDirectory)
        #expect(batch.imageURLs == [sourceURL])
        #expect(batch.confirmedLabels == ["product"])
        #expect(batch.selectionRequest == "Keep only the largest product; exclude captions.")
        #expect(batch.selection(for: "product", sourceURL: sourceURL) == .largest)
        #expect(batch.batchStatus?.remaining == 1)
        #expect(batch.outputDirectoryURL == outputDirectory)
        // A manifest whose jobs are all still pending was never started, so
        // it restores as `restored` rather than `cancelled`, which would
        // claim an event that did not happen. Both are resumable.
        if case let .restored(remaining) = batch.phase {
            #expect(remaining == 1)
        } else {
            Issue.record("A pending local batch should restore into its resumeable state.")
        }
        // canResume additionally requires a ready engine, which this offline
        // test does not provide; the phase is what is under test here.
        #expect(batch.batchStatus?.remaining == 1)
    }

    @Test func batchMetricsUseOnlyFinishedJobsAndMeasuredElapsedTime() {
        let status = EngineBatchStatus(
            batchID: "batch-test",
            outputDirectory: URL(fileURLWithPath: "/tmp/batch-test", isDirectory: true),
            total: 4,
            completed: 1,
            failed: 1,
            remaining: 2,
            jobs: []
        )
        let startedAt = Date(timeIntervalSinceReferenceDate: 100)
        let metrics = BatchLiveMetrics(
            status: status,
            startedAt: startedAt,
            now: Date(timeIntervalSinceReferenceDate: 160)
        )

        #expect(metrics?.finishedJobs == 2)
        #expect(metrics?.secondsPerJob == 30)
        #expect(metrics?.estimatedRemainingSeconds == 60)
        #expect(metrics?.throughputDescription == "2.0 finished images / min")
        #expect(metrics?.etaDescription == "Approx. 1m 0s remaining")
    }

    @Test @MainActor func batchFolderReviewSendsOnlyExplicitlyIncludedImages() throws {
        let fileManager = FileManager.default
        let inputDirectory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let firstSource = inputDirectory.appendingPathComponent("first.png")
        let secondSource = inputDirectory.appendingPathComponent("second.jpg")
        try fileManager.createDirectory(at: inputDirectory, withIntermediateDirectories: true)
        try Data("first".utf8).write(to: firstSource)
        try Data("second".utf8).write(to: secondSource)
        defer { try? fileManager.removeItem(at: inputDirectory) }

        let batch = BatchModel(engineProvider: { UnavailableEngineClient(reason: "test") })
        batch.loadFolder(from: inputDirectory)
        batch.toggleSourceSelection(firstSource)

        #expect(batch.imageURLs == [firstSource, secondSource])
        #expect(batch.selectedImageURLs == [secondSource])
        #expect(batch.selectedSourceURLs.count == 1)

        batch.toggleSourceSelection(secondSource)
        #expect(batch.selectedImageURLs.isEmpty)
        #expect(batch.phase == .ready(imageCount: 0))
    }

    @Test @MainActor func batchPerImageTriagePersistsOnlyExplicitHumanExclusions() throws {
        let fileManager = FileManager.default
        let inputDirectory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let firstSource = inputDirectory.appendingPathComponent("first.png")
        let secondSource = inputDirectory.appendingPathComponent("second.jpg")
        try fileManager.createDirectory(at: inputDirectory, withIntermediateDirectories: true)
        try Data("first".utf8).write(to: firstSource)
        try Data("second".utf8).write(to: secondSource)
        defer { try? fileManager.removeItem(at: inputDirectory) }

        let batch = BatchModel(engineProvider: { UnavailableEngineClient(reason: "test") })
        batch.loadFolder(from: inputDirectory)
        batch.labelDraft = "product"
        batch.addConfirmedLabel()
        batch.labelDraft = "person"
        batch.addConfirmedLabel()
        batch.toggleLabelExclusion("product", for: firstSource)
        batch.setSelection(.largest, for: "person", sourceURL: secondSource)

        #expect(batch.excludedLabels(for: firstSource) == Set(["product"]))
        #expect(batch.excludedLabels(for: secondSource).isEmpty)
        #expect(batch.selection(for: "person", sourceURL: secondSource) == .largest)
        #expect(
            batch.batchTriageDecisions == [
                BatchTriageDecision(sourceURL: firstSource, excludedLabels: ["product"]),
                BatchTriageDecision(
                    sourceURL: secondSource,
                    excludedLabels: [],
                    selectionPolicies: [
                        BatchLabelSelectionPolicy(label: "person", selection: .largest),
                    ]
                ),
            ]
        )

        batch.removeConfirmedLabel("product")
        #expect(batch.excludedLabels(for: firstSource).isEmpty)
        #expect(batch.selection(for: "person", sourceURL: secondSource) == .largest)
    }

    @Test @MainActor func batchDetectsOnlyTheConventionalLocalDomainGuide() throws {
        let fileManager = FileManager.default
        let inputDirectory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let source = inputDirectory.appendingPathComponent("product.png")
        let guide = inputDirectory.appendingPathComponent("skiagrafia_guide.toml")
        try fileManager.createDirectory(at: inputDirectory, withIntermediateDirectories: true)
        try Data("source".utf8).write(to: source)
        try Data("[domain]\nname = 'Test domain'\n".utf8).write(to: guide)
        defer { try? fileManager.removeItem(at: inputDirectory) }

        let batch = BatchModel(engineProvider: { UnavailableEngineClient(reason: "test") })
        batch.loadFolder(from: inputDirectory)

        #expect(batch.knowledgePackURL == guide)
    }

    @Test func skippedBatchJobsAreTerminalWithoutOutputMetadata() throws {
        let outputURL = URL(fileURLWithPath: "/tmp/Skiagrafia/Batch/run-1", isDirectory: true)
        let status = EngineBatchStatus(
            batchID: "batch-triage",
            outputDirectory: outputURL,
            total: 1,
            completed: 0,
            failed: 0,
            remaining: 0,
            jobs: [
                EngineBatchJob(
                    id: "image-0001-triage",
                    sourceURL: URL(fileURLWithPath: "/tmp/reviewed-input/ambiguous.png"),
                    status: .skipped,
                    message: "Skipped by per-image human triage",
                    layerCount: 0,
                    outputs: nil
                ),
            ]
        )

        let decoded = try JSONDecoder().decode(
            EngineBatchStatus.self,
            from: JSONEncoder().encode(status)
        )

        #expect(decoded.remaining == 0)
        #expect(decoded.jobs.first?.status == .skipped)
        #expect(decoded.jobs.first?.outputs == nil)
    }

    @Test @MainActor func restoredBatchNeverAdvertisesMissingOutputsAsComplete() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let inputDirectory = root.appendingPathComponent("input", isDirectory: true)
        let outputDirectory = root.appendingPathComponent("output", isDirectory: true)
        let sourceURL = inputDirectory.appendingPathComponent("product.png")
        let missingJobDirectory = outputDirectory.appendingPathComponent("jobs/image-0001", isDirectory: true)
        try fileManager.createDirectory(at: inputDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        try Data("local test image".utf8).write(to: sourceURL)
        defer { try? fileManager.removeItem(at: root) }

        let manifest: [String: Any] = [
            "version": 1,
            "batchID": "batch-test",
            "inputDirectoryURL": inputDirectory.absoluteString,
            "outputDirectory": outputDirectory.absoluteString,
            "confirmedLabels": ["product"],
            "jobs": [[
                "id": "image-0001",
                "sourceURL": sourceURL.absoluteString,
                "status": "complete",
                "message": "Completed with 1 real layer",
                "layerCount": 1,
                "outputs": [
                    "outputDirectory": missingJobDirectory.absoluteString,
                    "svgURL": NSNull(),
                    "tiffURLs": [],
                ],
            ]],
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try data.write(to: outputDirectory.appendingPathComponent("native-batch-state.json"))

        let batch = BatchModel(engineProvider: { UnavailableEngineClient(reason: "test") })
        batch.restoreBatch(from: outputDirectory)

        #expect(batch.batchStatus?.completed == 0)
        #expect(batch.batchStatus?.remaining == 1)
        #expect(batch.batchStatus?.jobs.first?.status == .pending)
        #expect(batch.batchStatus?.jobs.first?.outputs == nil)
        #expect(batch.selectionRequest.isEmpty)
    }

    @Test func cancellationIsATerminalOperationEvent() {
        #expect(EngineEventKind.cancelled.isTerminal)
        #expect(EngineEventKind.completed.isTerminal)
        #expect(EngineEventKind.failed.isTerminal)
        #expect(!EngineEventKind.progress.isTerminal)
    }

    @Test func missingHelperProducesUnavailableClient() {
        let client = EngineClientFactory.make(environment: [:], bundledHelperURL: nil)

        #expect(client is UnavailableEngineClient)
    }

    @Test func bundledDevelopmentHelperIsUsedWithoutASettingsPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let helper = root.appendingPathComponent("run-development-engine.sh")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("#!/bin/zsh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        defer { try? FileManager.default.removeItem(at: root) }

        let resolution = EngineClientFactory.resolveHelper(
            environment: [:],
            settingsHelperPath: nil,
            bundledHelperURL: helper
        )

        #expect(resolution.url == helper)
        #expect(resolution.source == .bundledDevelopment)
        #expect(resolution.unavailableReason == nil)
    }

    @Test func explicitInvalidHelperDoesNotSilentlyFallBackToTheBundle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bundledHelper = root.appendingPathComponent("bundled.sh")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("#!/bin/zsh\nexit 0\n".utf8).write(to: bundledHelper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundledHelper.path)
        defer { try? FileManager.default.removeItem(at: root) }

        let resolution = EngineClientFactory.resolveHelper(
            environment: ["SKIAGRAFIA_ENGINE_HELPER": root.appendingPathComponent("missing-helper").path],
            settingsHelperPath: nil,
            bundledHelperURL: bundledHelper
        )

        #expect(resolution.url == nil)
        #expect(resolution.source == .environmentOverride)
        #expect(resolution.unavailableReason?.contains("SKIAGRAFIA_ENGINE_HELPER") == true)
    }

    @Test func folderAuthorizationBookmarkCanBeSavedResolvedAndForgotten() throws {
        let suiteName = "SkiagrafiaMacTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = FolderAuthorizationStore(defaults: defaults)
        try store.save(directory, for: .lastBatchInputFolder, readOnly: true)

        #expect(store.hasAuthorization(for: .lastBatchInputFolder))
        let access = try #require(store.access(for: .lastBatchInputFolder))
        #expect(access.url == directory)

        store.clear(.lastBatchInputFolder)
        #expect(!store.hasAuthorization(for: .lastBatchInputFolder))
    }

    @Test func normalizedRectMapsToCanvasCoordinates() {
        let rect = NormalizedRect(x: 0.1, y: 0.2, width: 0.5, height: 0.25)

        #expect(rect.rect(in: CGSize(width: 1_000, height: 800)) == CGRect(x: 100, y: 160, width: 500, height: 200))
    }

    @Test func canvasViewportFitsAndKeepsPanInsideVisibleBounds() {
        let fitted = CanvasViewportTransform.fittedSize(
            image: CGSize(width: 4_000, height: 2_000),
            in: CGSize(width: 800, height: 600)
        )
        let pan = CanvasViewportTransform.clampedPan(
            CGSize(width: 1_000, height: -1_000),
            imageSize: fitted,
            containerSize: CGSize(width: 800, height: 600),
            zoom: 2
        )

        #expect(fitted == CGSize(width: 800, height: 400))
        #expect(CanvasViewportTransform.clampedZoom(20) == 8)
        #expect(pan == CGSize(width: 400, height: -100))
    }

    @Test @MainActor func confirmedLabelsAreNormalisedAndDeduplicated() {
        let workspace = WorkspaceModel(engine: UnavailableEngineClient(reason: "test"))
        workspace.labelDraft = "  Monitor  "
        workspace.addConfirmedLabel()
        workspace.labelDraft = "monitor"
        workspace.addConfirmedLabel()

        #expect(workspace.confirmedLabels == ["monitor"])
    }

    @Test @MainActor func selectionRequestIsHumanIntentNotAnImplicitLabel() {
        let workspace = WorkspaceModel(engine: UnavailableEngineClient(reason: "test"))
        workspace.updateSelectionRequest("  Only the leftmost red bag; exclude captions.  ")

        #expect(workspace.selectionRequest == "Only the leftmost red bag; exclude captions.")
        #expect(workspace.confirmedLabels.isEmpty)
    }

    @Test func mlxReadinessIdentifiesTheActiveBackend() {
        let status = EngineSetupStatus(
            isReady: true,
            legacySourceURL: URL(fileURLWithPath: "/tmp/skiagrafia", isDirectory: true),
            pythonVersion: "3.13.14",
            configuredSegmentationBackend: "auto",
            effectiveSegmentationBackend: "mlx-sam3",
            issues: []
        )

        #expect(EngineReadiness.ready(status).usesMLXSAM3)
        #expect(EngineReadiness.ready(status).allowsProcessing)
    }

    @Test @MainActor func manualBoxRequiresAConfirmedLabelAndIsClearedWithIt() {
        let workspace = WorkspaceModel(engine: UnavailableEngineClient(reason: "test"))
        workspace.addManualDetection(
            label: "spoon",
            boundingBox: NormalizedRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        )
        #expect(workspace.manualDetections.isEmpty)

        workspace.labelDraft = "cup"
        workspace.addConfirmedLabel()
        workspace.beginManualBox(for: "cup")
        workspace.addManualDetection(
            label: "cup",
            boundingBox: NormalizedRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        )

        #expect(workspace.manualDetections.count == 1)
        #expect(workspace.manualDetections.first?.label == "cup")
        #expect(workspace.activeManualBoxLabel == nil)

        workspace.removeConfirmedLabel("cup")

        #expect(workspace.manualDetections.isEmpty)
    }
}
