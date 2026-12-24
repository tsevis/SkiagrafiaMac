import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceView: View {
    @EnvironmentObject private var workspace: WorkspaceModel

    var body: some View {
        NavigationSplitView {
            ControlsSidebar()
                .aboveStatusBar()
                .navigationSplitViewColumnWidth(min: 250, ideal: 280, max: 340)
        } content: {
            ImageCanvasView()
                .aboveStatusBar()
                .navigationSplitViewColumnWidth(min: 520, ideal: 760)
        } detail: {
            LayersSidebar()
                .belowTitleBar()
                .aboveStatusBar()
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 380)
        }
        .task {
            workspace.refreshEngineStatus()
        }
        // ONE importer, two destinations: an image to work on and the folder
        // finished work is written to. A second modifier on this view would
        // never be presented.
        .fileImporter(
            isPresented: Binding(
                get: { workspace.isImporting },
                set: { if !$0 { workspace.importPanelDidDismiss() } }
            ),
            allowedContentTypes: workspace.pendingImport?.allowsFolders == true ? [.folder] : [.image],
            allowsMultipleSelection: false
        ) { result in
            workspace.completeImport(with: result)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Open Image…", systemImage: "plus") {
                    workspace.requestImageImport()
                }

                Button("Scan", systemImage: "viewfinder") {
                    workspace.scan()
                }
                .disabled(!workspace.canScan)

                Button("Process", systemImage: "wand.and.stars") {
                    workspace.process()
                }
                .disabled(!workspace.canProcess)

                if workspace.canCancel {
                    Button("Cancel", systemImage: "xmark") {
                        workspace.cancelActiveOperation()
                    }
                }
            }
        }
    }
}

private struct ControlsSidebar: View {
    @EnvironmentObject private var workspace: WorkspaceModel

    var body: some View {
        WorkspaceSidebar {
            Section("Local engine") {
                EngineReadinessView(readiness: workspace.engineReadiness)

                Button("Check Local Engine", systemImage: "arrow.clockwise") {
                    workspace.refreshEngineStatus()
                }
                .disabled(workspace.engineReadiness == .checking)

                if case .needsAttention = workspace.engineReadiness {
                    Text("Update the development helper or backend in Settings, then check again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Image") {
                if let image = workspace.importedImage {
                    LabeledContent("File", value: image.url.lastPathComponent)
                    LabeledContent(
                        "Pixels",
                        value: "\(Int(image.pixelSize.width)) × \(Int(image.pixelSize.height))"
                    )
                } else {
                    ContentUnavailableView(
                        "No image selected",
                        systemImage: "photo",
                        description: Text("Open or drop an image to begin."))
                }

                Button("Open Image…") {
                    workspace.requestImageImport()
                }
            }

            Section("Destination") {
                ResultsFolderControl(
                    resultsFolder: workspace.resultsFolder,
                    isDisabled: workspace.phase.isWorking,
                    choose: { workspace.requestResultsFolderImport() }
                )

                Text("This image's layers and exports are written to an Exports folder inside it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Scan") {
                Text(workspace.phase.title)
                    .foregroundStyle(workspace.phase.isWorking ? .secondary : .primary)

                if case let .scanning(progress) = workspace.phase, let progress {
                    ProgressView(value: progress)
                }

                if case let .processing(progress, _) = workspace.phase, let progress {
                    ProgressView(value: progress)
                }

                Button("Scan Image") {
                    workspace.scan()
                }
                .disabled(!workspace.canScan)
            }

            Section("Selection request") {
                TextField(
                    "e.g. only the leftmost red bag; exclude captions",
                    text: Binding(
                        get: { workspace.selectionRequest },
                        set: { request in
                            workspace.updateSelectionRequest(request)
                        }
                    ),
                    axis: .vertical
                )
                .lineLimit(2...4)
                .disabled(workspace.phase.isWorking)

                Text("Optional human intent guides the local semantic scan. Review and confirm labels before processing; it never creates a mask on its own.")
                    .font(.caption)
                    .foregroundStyle(.secondary)


                if !workspace.availablePresets.isEmpty {
                    Picker(
                        "Preset",
                        selection: Binding(
                            get: { workspace.selectedPresetID },
                            set: { workspace.selectPreset($0) }
                        )
                    ) {
                        Text("None").tag(String?.none)
                        ForEach(workspace.availablePresets) { preset in
                            Text(preset.title).tag(String?.some(preset.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(workspace.phase.isWorking)

                    // A preset fills the request above rather than acting
                    // behind it, and replaces a folder's own guide.
                    Text("A preset supplies the local core's own vocabulary and fills the request above, which you can still edit.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if workspace.selectedPresetID == nil, let guideURL = workspace.knowledgePackURL {
                    // A Domain Guide changes what the pipeline proposes and
                    // produces, so its use is never left implicit.
                    Label(
                        "Using the Domain Guide in \(guideURL.deletingLastPathComponent().lastPathComponent)",
                        systemImage: "book.closed"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(guideURL.path)
                }
            }

            Section("Confirmed labels") {
                HStack {
                    TextField("e.g. monitor", text: $workspace.labelDraft)
                        .onSubmit(workspace.addConfirmedLabel)
                    Button("Add", action: workspace.addConfirmedLabel)
                        .disabled(workspace.labelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if workspace.confirmedLabels.isEmpty {
                    Text("Optional labels from the review step will appear here.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(workspace.confirmedLabels, id: \.self) { label in
                        HStack {
                            Text(label)
                            Spacer()
                            Button("Remove", systemImage: "xmark.circle") {
                                workspace.removeConfirmedLabel(label)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                        }
                    }
                }
                Text("Use labels such as ‘letters’ or ‘digits’ when you need separate typography layers. The local core validates each proposed glyph against real detector geometry.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Manual boxes") {
                Text(workspace.manualBoxBackendDescription)
                    .foregroundStyle(.secondary)

                Menu("Draw Manual Box", systemImage: "rectangle.dashed") {
                    ForEach(workspace.confirmedLabels, id: \.self) { label in
                        Button(label) {
                            workspace.beginManualBox(for: label)
                        }
                    }
                }
                .disabled(!workspace.canDrawManualBox)

                if let activeLabel = workspace.activeManualBoxLabel {
                    Label("Drawing a box for ‘\(activeLabel)’", systemImage: "pencil.tip")
                        .foregroundStyle(.orange)
                    Button("Cancel Manual Box") {
                        workspace.cancelManualBox()
                    }
                }

                if workspace.manualDetections.isEmpty {
                    Text("No manual prompts yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(workspace.manualDetections) { detection in
                        ManualDetectionRow(detection: detection) {
                            workspace.removeManualDetection(detection)
                        }
                    }
                }
            }

            Section("Process") {

                Picker("Output", selection: $workspace.outputMode) {
                    ForEach(EngineOutputMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .disabled(workspace.phase.isWorking)

                Text(workspace.outputMode.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ProcessingOptionsControls(
                    options: $workspace.processingOptions,
                    isDisabled: workspace.phase.isWorking
                )

                Text("Confirm one or more labels, then create real local masks and exports.")
                    .foregroundStyle(.secondary)

                Button("Process Confirmed Labels", systemImage: "wand.and.stars") {
                    workspace.process()
                }
                .disabled(!workspace.canProcess)

                if workspace.canCancel {
                    Button("Cancel Processing", role: .destructive) {
                        workspace.cancelActiveOperation()
                    }
                }
            }
        }
    }
}

private struct ManualDetectionRow: View {
    let detection: ManualDetection
    let remove: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(detection.label)
                Text(
                    "Manual prompt · \(Int((detection.boundingBox.width * 100).rounded()))% × \(Int((detection.boundingBox.height * 100).rounded()))%"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Remove", systemImage: "xmark.circle") {
                remove()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
    }
}

struct EngineReadinessView: View {
    let readiness: EngineReadiness
    /// Collapsed until asked for.
    ///
    /// Seven diagnostic rows carrying full paths filled the entire first
    /// screen of a 250-point sidebar. Every control that sets a run up --
    /// the input folder, where the output goes, triage, Start -- sat below
    /// the fold, and a control nobody scrolls to is a control nobody has.
    /// A run that needs attention still opens itself: there the detail is
    /// the point.
    @State private var isShowingComponents = false

    var body: some View {
        switch readiness {
        case .unknown, .checking:
            HStack(spacing: 8) {
                if case .checking = readiness {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(readiness.title)
                    .foregroundStyle(.secondary)
            }
        case let .ready(status):
            Label(readiness.title, systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            DisclosureGroup("Engine details", isExpanded: $isShowingComponents) {
                if let source = status.legacySourceURL {
                    Text(source.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                SetupComponents(components: status.components)
            }
            .font(.caption)
            // Outside the disclosure: an issue is not a detail.
            SetupIssues(issues: status.issues)
        case let .needsAttention(status):
            Label(readiness.title, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            SetupComponents(components: status.components)
            SetupIssues(issues: status.issues)
        case .unavailable:
            Label(readiness.title, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
        }
    }
}

private struct SetupComponents: View {
    let components: [EngineSetupComponent]

    var body: some View {
        ForEach(components) { component in
            VStack(alignment: .leading, spacing: 2) {
                Label(component.title, systemImage: symbol(for: component.state))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(color(for: component.state))
                Text(component.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if let remediation = component.remediation {
                    Text(remediation)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func symbol(for state: EngineSetupComponentState) -> String {
        switch state {
        case .ready:
            "checkmark.circle.fill"
        case .warning:
            "exclamationmark.circle.fill"
        case .error:
            "xmark.octagon.fill"
        case .notRequired:
            "minus.circle"
        }
    }

    private func color(for state: EngineSetupComponentState) -> Color {
        switch state {
        case .ready:
            .green
        case .warning:
            .orange
        case .error:
            .red
        case .notRequired:
            .secondary
        }
    }
}

private struct SetupIssues: View {
    let issues: [EngineSetupIssue]

    var body: some View {
        ForEach(issues) { issue in
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.message)
                    .font(.caption)
                    .foregroundStyle(color(for: issue.severity))
                if let remediation = issue.remediation {
                    Text(remediation)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func color(for severity: EngineSetupIssueSeverity) -> Color {
        switch severity {
        case .info:
            .secondary
        case .warning:
            .orange
        case .error:
            .red
        }
    }
}

private struct LayersSidebar: View {
    @EnvironmentObject private var workspace: WorkspaceModel

    var body: some View {
        List {
            if workspace.candidates.isEmpty {
                ContentUnavailableView(
                    "No scan suggestions yet",
                    systemImage: "square.3.layers.3d",
                    description: Text("Scan, confirm labels, then process to create actual layers."))
            } else {
                Section("Scan suggestions") {
                    ForEach(workspace.candidates) { candidate in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(candidate.label)
                                if let confidence = candidate.confidence {
                                    Text("\(Int(confidence * 100))% confidence")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Confirm") {
                                workspace.confirmCandidate(candidate)
                            }
                            .buttonStyle(.borderless)
                            .disabled(workspace.confirmedLabels.contains(candidate.label.lowercased()))
                        }
                    }
                }
            }

            if !workspace.processedLayers.isEmpty {
                Section("Processed layers") {
                    ForEach(workspace.processedLayers) { layer in
                        ProcessedLayerRow(
                            layer: layer,
                            isVisible: !workspace.hiddenLayerIDs.contains(layer.id)
                        ) {
                            workspace.toggleLayerVisibility(layer)
                        }
                    }
                }
            }

            if !workspace.runWarnings.isEmpty {
                Section("What this run could not do") {
                    ForEach(workspace.runWarnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let status = workspace.exportStatus, let outputs = workspace.outputs {
                Section("Local export") {
                    Label(
                        status,
                        systemImage: workspace.exportProducedFiles
                            ? "checkmark.circle.fill"
                            : "exclamationmark.triangle"
                    )
                    .foregroundStyle(workspace.exportProducedFiles ? .green : .orange)
                    Text(outputs.outputDirectory.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Button("Show in Finder", systemImage: "folder") {
                        workspace.revealOutputs()
                    }
                }
            }
        }
    }
}

private struct ProcessedLayerRow: View {
    let layer: EngineLayer
    let isVisible: Bool
    let toggleVisibility: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            MaskThumbnail(url: layer.maskURL)
                .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                Text(layer.label)
                Text(layer.role.capitalized + (layer.alphaURL == nil ? " · mask only" : " · alpha TIFF"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(isVisible ? "Hide" : "Show", systemImage: isVisible ? "eye" : "eye.slash") {
                toggleVisibility()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
    }
}

private struct MaskThumbnail: View {
    /// The 38-point row icon at Retina scale.
    private static let maxPixelSize = 76

    let url: URL

    var body: some View {
        ZStack {
            Checkerboard()
            LocalImage(url: url, maxPixelSize: Self.maxPixelSize) { image in
                image
                    .resizable()
                    .interpolation(.none)
                    .aspectRatio(contentMode: .fit)
                    .padding(2)
            } missing: {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}

private struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            let square: CGFloat = 6
            for row in 0...Int(size.height / square) {
                for column in 0...Int(size.width / square) where (row + column).isMultiple(of: 2) {
                    context.fill(
                        Path(CGRect(x: CGFloat(column) * square, y: CGFloat(row) * square, width: square, height: square)),
                        with: .color(.gray.opacity(0.24))
                    )
                }
            }
        }
        .background(.gray.opacity(0.11))
    }
}
