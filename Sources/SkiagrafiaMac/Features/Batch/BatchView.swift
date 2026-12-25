import SwiftUI
import UniformTypeIdentifiers

struct BatchView: View {
    @EnvironmentObject private var batch: BatchModel

    var body: some View {
        NavigationSplitView {
            BatchControlsSidebar()
                .aboveStatusBar()
                .navigationSplitViewColumnWidth(min: 250, ideal: 280, max: 340)
        } content: {
            BatchOverview()
                .belowTitleBar()
                .aboveStatusBar()
                .navigationSplitViewColumnWidth(min: 520, ideal: 760)
        } detail: {
            BatchJobsSidebar()
                .belowTitleBar()
                .aboveStatusBar()
                .navigationSplitViewColumnWidth(min: 280, ideal: 330, max: 400)
        }
        .task {
            batch.refreshEngineStatus()
            batch.refreshTemplates()
            batch.restoreLastAuthorizedInputFolderIfAvailable()
        }
        // ONE importer. Two of them on the same view meant SwiftUI presented
        // only one, and "Choose Folder…" silently did nothing.
        .fileImporter(
            isPresented: Binding(
                get: { batch.isChoosingFolder },
                set: { if !$0 { batch.folderPanelDidDismiss() } }
            ),
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            batch.completeFolderImport(with: result)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Choose Folder…", systemImage: "folder.badge.plus") {
                    batch.requestFolderImport()
                }
                .disabled(batch.phase.isWorking)

                Button("Open Existing Batch…", systemImage: "folder") {
                    batch.requestExistingBatchImport()
                }
                .disabled(batch.phase.isWorking)

                Button("Start Batch", systemImage: "play.fill") {
                    batch.start()
                }
                .disabled(!batch.canStart)

                if batch.canResume {
                    Button("Resume", systemImage: "arrow.clockwise") {
                        batch.resume()
                    }
                } else if batch.canValidateOutputs {
                    Button("Validate Outputs", systemImage: "checkmark.shield") {
                        batch.resume()
                    }
                }

                if batch.canRetry {
                    Button("Retry Failed", systemImage: "arrow.counterclockwise") {
                        batch.retryFailed()
                    }
                }

                if batch.canCancel {
                    Button("Cancel", systemImage: "xmark") {
                        batch.cancel()
                    }
                }
            }
        }
    }
}

private struct BatchControlsSidebar: View {
    @EnvironmentObject private var batch: BatchModel

    var body: some View {
        WorkspaceSidebar {
            Section("Local engine") {
                EngineReadinessView(readiness: batch.engineReadiness)
                Button("Check Local Engine", systemImage: "arrow.clockwise") {
                    batch.refreshEngineStatus()
                }
                .disabled(batch.engineReadiness == .checking)
            }

            Section("1. Reviewed input") {
                if let folder = batch.inputDirectoryURL {
                    LabeledContent("Folder", value: folder.lastPathComponent)
                    LabeledContent("Selected", value: "\(batch.selectedSourceURLs.count) of \(batch.imageURLs.count)")
                    if let guide = batch.knowledgePackURL {
                        Label("Domain Guide: \(guide.lastPathComponent)", systemImage: "text.book.closed")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("The local guide will be validated and snapshotted into this batch before processing.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Choose a local folder. Only reviewed local image paths are sent to the engine.")
                        .foregroundStyle(.secondary)
                }
                Button("Choose Folder…", systemImage: "folder.badge.plus") {
                    batch.requestFolderImport()
                }
                .disabled(batch.phase.isWorking)
                Button("Open Existing Batch…", systemImage: "folder") {
                    batch.requestExistingBatchImport()
                }
                .disabled(batch.phase.isWorking)
                if batch.hasRestorableAuthorizedBatch {
                    Button("Restore Last Authorized Batch", systemImage: "arrow.clockwise.circle") {
                        batch.restoreLastAuthorizedBatchIfAvailable()
                    }
                    .disabled(batch.phase.isWorking)
                }
                if let guideWarning = batch.domainGuideWarning {
                    Label(guideWarning, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let templatesError = batch.templatesError {
                    Label(templatesError, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let message = batch.folderAuthorizationMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

            Section("2. Destination") {
                ResultsFolderControl(
                    resultsFolder: batch.resultsFolder,
                    // Frozen for the run: the output folder is written into
                    // the manifest when the batch starts.
                    isDisabled: batch.phase.isWorking,
                    choose: { batch.requestResultsFolderImport() }
                )

                Text("This batch is written to a Batch folder inside it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !batch.recentBatchOutputURLs.isEmpty {
                Section("Recent local batches") {
                    ForEach(batch.recentBatchOutputURLs, id: \.self) { outputDirectory in
                        HStack {
                            Button(outputDirectory.lastPathComponent, systemImage: "clock.arrow.circlepath") {
                                batch.openRecentBatch(outputDirectory)
                            }
                            .lineLimit(1)
                            .disabled(batch.phase.isWorking)
                            Spacer()
                            Button("Forget", systemImage: "xmark.circle") {
                                batch.forgetRecentBatch(outputDirectory)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            Section("3. Human triage") {
                if !batch.availableTemplates.isEmpty {
                    Menu("Use a saved template") {
                        ForEach(batch.availableTemplates) { template in
                            Button {
                                batch.adopt(template)
                            } label: {
                                Text("\(template.name) — \(template.confirmedLabels.count) labels")
                            }
                        }
                    }
                    .disabled(batch.phase.isWorking)

                    Text("A template proposes labels, a request and settings saved in the Python application. It never decides which images to include; that stays with Triage below.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !batch.appliedTemplateUnsupported.isEmpty {
                    // A template applied in part, silently, would be worse
                    // than one not offered at all.
                    VStack(alignment: .leading, spacing: 4) {
                        Label(
                            "This template also sets things this app does not apply:",
                            systemImage: "exclamationmark.triangle"
                        )
                        ForEach(batch.appliedTemplateUnsupported, id: \.setting) { item in
                            Text("• \(item.setting): \(item.reason)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Text("Batch labels are mandatory human choices. No scan suggestion is treated as approved automatically. Use each included image’s Triage menu to exclude a global label only for that image.")
                    .foregroundStyle(.secondary)
                TextField(
                    "Optional request, e.g. select product only; exclude captions",
                    text: Binding(
                        get: { batch.selectionRequest },
                        set: { request in
                            batch.updateSelectionRequest(request)
                        }
                    ),
                    axis: .vertical
                )
                .lineLimit(2...4)
                .disabled(batch.phase.isWorking)
                Text("This local semantic intent is frozen into a new batch. Per-image Include/Skip and Triage decisions remain authoritative.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !batch.availablePresets.isEmpty {
                    Picker(
                        "Preset",
                        selection: Binding(
                            get: { batch.selectedPresetID },
                            set: { batch.selectPreset($0) }
                        )
                    ) {
                        Text("None").tag(String?.none)
                        ForEach(batch.availablePresets) { preset in
                            Text(preset.title).tag(String?.some(preset.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(batch.phase.isWorking)

                    // A preset fills the request above rather than acting
                    // behind it, and replaces the folder's own guide.
                    Text("A preset supplies the local core's own vocabulary and fills the request above, which you can still edit.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    TextField("e.g. product", text: $batch.labelDraft)
                        .onSubmit(batch.addConfirmedLabel)
                    Button("Add", action: batch.addConfirmedLabel)
                        .disabled(batch.labelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || batch.phase.isWorking)
                }

                if batch.confirmedLabels.isEmpty {
                    Text("Add one or more labels before starting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(batch.confirmedLabels, id: \.self) { label in
                        HStack {
                            Text(label)
                            Spacer()
                            Button("Remove", systemImage: "xmark.circle") {
                                batch.removeConfirmedLabel(label)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .disabled(batch.phase.isWorking)
                        }
                    }
                }
            }

            Section("4. Local processing") {
                Picker("Output", selection: $batch.outputMode) {
                    ForEach(EngineOutputMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                // Frozen into the manifest when the run starts, so a resume
                // cannot change what a half-finished batch produces.
                .disabled(batch.phase.isWorking)

                Text(batch.outputMode.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ProcessingOptionsControls(
                    options: $batch.processingOptions,
                    isDisabled: batch.phase.isWorking
                )

                Text(batch.phase.title)
                    .foregroundStyle(batch.phase.isWorking ? .secondary : .primary)

                if case let .running(progress, _) = batch.phase, let progress {
                    ProgressView(value: progress)
                }

                Button("Start Local Batch", systemImage: "play.fill") {
                    batch.start()
                }
                .disabled(!batch.canStart)

                if batch.canResume {
                    Button("Resume Unfinished Images", systemImage: "arrow.clockwise") {
                        batch.resume()
                    }
                } else if batch.canValidateOutputs {
                    Button("Validate Existing Outputs", systemImage: "checkmark.shield") {
                        batch.resume()
                    }
                }

                if batch.canRetry {
                    Button("Retry Failed Images", systemImage: "arrow.counterclockwise") {
                        batch.retryFailed()
                    }
                }

                if batch.canCancel {
                    Button("Cancel Batch", role: .destructive) {
                        batch.cancel()
                    }
                }
            }
        }
    }
}

private struct BatchOverview: View {
    @EnvironmentObject private var batch: BatchModel
    private let columns = [GridItem(.adaptive(minimum: 126, maximum: 170), spacing: 12)]

    private var jobsBySource: [URL: EngineBatchJob] {
        Dictionary(
            (batch.batchStatus?.jobs ?? []).map { ($0.sourceURL, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    var body: some View {
        let jobsBySource = jobsBySource
        Group {
            if batch.imageURLs.isEmpty {
                ContentUnavailableView(
                    "Choose a local image folder",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text("Review the discovered files, add confirmed labels, then start a local batch."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        BatchStatusSummary(
                            status: batch.batchStatus,
                            phase: batch.phase,
                            metrics: batch.liveMetrics
                        )

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Reviewed local inputs")
                                .font(.title3.weight(.semibold))
                            Text("Only the \(batch.selectedSourceURLs.count) selected files are staged into the isolated batch workspace.")
                                .foregroundStyle(.secondary)
                        }

                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(batch.imageURLs, id: \.self) { sourceURL in
                                BatchSourceCard(
                                    sourceURL: sourceURL,
                                    job: jobsBySource[sourceURL],
                                    isIncluded: batch.selectedSourceURLs.contains(sourceURL),
                                    isSelectionEnabled: !batch.phase.isWorking,
                                    labels: batch.confirmedLabels,
                                    excludedLabels: batch.excludedLabels(for: sourceURL),
                                    toggleSelection: { batch.toggleSourceSelection(sourceURL) },
                                    toggleLabelExclusion: { label in
                                        batch.toggleLabelExclusion(label, for: sourceURL)
                                    },
                                    selectionForLabel: { label in
                                        batch.selection(for: label, sourceURL: sourceURL)
                                    },
                                    setSelection: { selection, label in
                                        batch.setSelection(selection, for: label, sourceURL: sourceURL)
                                    }
                                )
                            }
                        }
                    }
                    .padding(24)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct BatchStatusSummary: View {
    @EnvironmentObject private var batch: BatchModel
    let status: EngineBatchStatus?
    let phase: BatchPhase
    let metrics: BatchLiveMetrics?

    var body: some View {
        GroupBox {
            HStack(spacing: 22) {
                BatchMetric(title: "Complete", value: "\(status?.completed ?? 0)", tint: .green)
                BatchMetric(title: "Failed", value: "\(status?.failed ?? 0)", tint: .red)
                BatchMetric(title: "Skipped", value: "\(skippedCount)", tint: .orange)
                BatchMetric(title: "Remaining", value: "\(status?.remaining ?? 0)", tint: .secondary)
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Text(phase.title)
                        .font(.callout.weight(.medium))
                    if let status {
                        Text("Batch \(status.batchID)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if let metrics {
                        Text(metrics.throughputDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let eta = metrics.etaDescription {
                            Text(eta)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if phase.isWorking, status != nil {
                        Text("Calculating throughput and ETA after the first finished image.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    // A completed job is not necessarily a job that did
                    // everything asked of it. Without this line an operator
                    // would have to open every row of a long run to find the
                    // few images that reported anything.
                    if let warningSummary {
                        Label(warningSummary, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    // A job that has not yet been written to the manifest still
                    // reports as it happens; without this the live stream was
                    // silent until the run ended.
                    if let liveWarning = batch.runWarnings.last {
                        Text(liveWarning)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(4)
        }
    }

    private var skippedCount: Int {
        status?.jobs.filter { $0.status == .skipped }.count ?? 0
    }

    private var warningSummary: String? {
        guard let status, status.warningCount > 0 else { return nil }
        let warnings = "\(status.warningCount) warning\(status.warningCount == 1 ? "" : "s")"
        let images = "\(status.imagesWithWarnings) image\(status.imagesWithWarnings == 1 ? "" : "s")"
        return "\(warnings) across \(images)"
    }
}

private struct BatchMetric: View {
    let title: String
    let value: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.title2.weight(.semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(minWidth: 54, alignment: .leading)
    }
}

private struct BatchSourceCard: View {
    /// The widest card, 170 points, at Retina scale.
    private static let maxPreviewPixelSize = 340

    let sourceURL: URL
    let job: EngineBatchJob?
    let isIncluded: Bool
    let isSelectionEnabled: Bool
    let labels: [String]
    let excludedLabels: Set<String>
    let toggleSelection: () -> Void
    let toggleLabelExclusion: (String) -> Void
    let selectionForLabel: (String) -> BatchInstanceSelection
    let setSelection: (BatchInstanceSelection, String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.quaternary)
                LocalImage(url: sourceURL, maxPixelSize: Self.maxPreviewPixelSize) { image in
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(5)
                } missing: {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            .frame(height: 92)

            Text(sourceURL.lastPathComponent)
                .font(.caption.weight(.medium))
                .lineLimit(2)
                .truncationMode(.middle)
            if let job {
                Label(job.status.rawValue.capitalized, systemImage: statusIcon(job.status))
                    .font(.caption)
                    .foregroundStyle(statusColor(job.status))
            } else {
                Text("Reviewed input")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button(isIncluded ? "Included" : "Skipped", systemImage: isIncluded ? "checkmark.circle.fill" : "minus.circle") {
                toggleSelection()
            }
            .font(.caption)
            .buttonStyle(.borderless)
            .foregroundStyle(isIncluded ? .green : .secondary)
            .disabled(!isSelectionEnabled)

            if isIncluded, !labels.isEmpty {
                Menu {
                    ForEach(labels, id: \.self) { label in
                        Menu(label + " · " + selectionForLabel(label).title) {
                            Button(excludedLabels.contains(label) ? "Include label" : "Skip label") {
                                toggleLabelExclusion(label)
                            }
                            if !excludedLabels.contains(label) {
                                Divider()
                                ForEach(BatchInstanceSelection.allCases) { selection in
                                    Button(selection == selectionForLabel(label) ? "✓ " + selection.title : selection.title) {
                                        setSelection(selection, label)
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    Label(triageSummary, systemImage: "checklist")
                }
                .font(.caption)
                .menuStyle(.borderlessButton)
                .disabled(!isSelectionEnabled)
            }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private var triageSummary: String {
        let policyCount = labels.filter { selectionForLabel($0) != .all }.count
        if excludedLabels.count == labels.count {
            return "All labels skipped"
        }
        if !excludedLabels.isEmpty, policyCount > 0 {
            return "\(excludedLabels.count) skipped · \(policyCount) instance rule\(policyCount == 1 ? "" : "s")"
        }
        if !excludedLabels.isEmpty {
            return "\(excludedLabels.count) label\(excludedLabels.count == 1 ? "" : "s") skipped"
        }
        if policyCount > 0 {
            return "\(policyCount) instance rule\(policyCount == 1 ? "" : "s")"
        }
        return "All labels included"
    }
}

private struct BatchJobsSidebar: View {
    @EnvironmentObject private var batch: BatchModel

    var body: some View {
        List {
            if let status = batch.batchStatus {
                Section("Real local job status") {
                    ForEach(status.jobs) { job in
                        BatchJobRow(job: job)
                    }
                }
                Section("Local batch output") {
                    Text(status.outputDirectory.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Button("Show in Finder", systemImage: "folder") {
                        batch.revealOutputs()
                    }
                }
            } else if !batch.imageURLs.isEmpty {
                Section("Reviewed inputs") {
                    ForEach(batch.imageURLs, id: \.self) { url in
                        Text(url.lastPathComponent)
                            .lineLimit(1)
                    }
                }
            } else {
                ContentUnavailableView(
                    "No batch inputs yet",
                    systemImage: "tray",
                    description: Text("Choose a local image folder to review its files."))
            }
        }
    }
}

private struct BatchJobRow: View {
    @EnvironmentObject private var batch: BatchModel
    let job: EngineBatchJob

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: statusIcon(job.status))
                .foregroundStyle(statusColor(job.status))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.sourceURL.lastPathComponent)
                    .lineLimit(1)
                if let message = job.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                // Shown for every status, not only `complete`: a job that
                // failed late can still have said something useful about
                // what it managed first.
                ForEach(job.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if job.status == .complete {
                    Text("\(job.layerCount) real layer\(job.layerCount == 1 ? "" : "s")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if batch.canRevealOutputs(for: job) {
                        if let outputSummary {
                            Text(outputSummary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if job.outputs != nil {
                            Button("Show real outputs", systemImage: "folder") {
                                batch.revealOutputs(for: job)
                            }
                            .font(.caption)
                            .buttonStyle(.borderless)
                        }
                    } else if job.outputs != nil {
                        Text("Recorded outputs are unavailable; validate this batch before export.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private var outputSummary: String? {
        guard let outputs = job.outputs else { return nil }
        let svg = outputs.svgURL == nil ? "No SVG" : "SVG"
        let tiffCount = outputs.tiffURLs.count
        return svg + " · " + String(tiffCount) + " TIFF" + (tiffCount == 1 ? "" : "s")
    }
}

private func statusIcon(_ status: EngineBatchJobStatus) -> String {
    switch status {
    case .pending:
        "clock"
    case .running:
        "arrow.triangle.2.circlepath"
    case .complete:
        "checkmark.circle.fill"
    case .failed:
        "xmark.octagon.fill"
    case .skipped:
        "forward.fill"
    case .unknown:
        "questionmark.circle"
    }
}

private func statusColor(_ status: EngineBatchJobStatus) -> Color {
    switch status {
    case .pending:
        .secondary
    case .running:
        .blue
    case .complete:
        .green
    case .failed:
        .red
    case .skipped:
        .orange
    case .unknown:
        .secondary
    }
}
