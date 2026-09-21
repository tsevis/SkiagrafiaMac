import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @AppStorage("modelsDirectory") private var modelsDirectory = ""
    @AppStorage("engineHelperPath") private var engineHelperPath = ""
    @AppStorage("developmentSegmentationBackend") private var developmentSegmentationBackend = "automatic"
    @AppStorage("developmentVLMBackend") private var developmentVLMBackend = "automatic"
    @AppStorage("mlxPythonPath") private var mlxPythonPath = ""
    /// What the path panel was opened for. Outlives the panel: SwiftUI clears
    /// an importer's presentation binding before delivering its result, so a
    /// single value read in the completion handler came back nil and the
    /// chosen path was dropped.
    @State private var pendingPathImport: SettingsPathImport?
    @State private var isChoosingPath = false
    @State private var selectionError: String?
    /// Where finished work is written, when one has been chosen. Held as a
    /// resolved URL rather than a path string because the authorization, not
    /// the spelling, is what a run needs.
    @State private var resultsFolderURL: URL?

    private let folderAuthorizations = FolderAuthorizationStore()

    var body: some View {
        Form {
            Section("Local engine") {
                LabeledContent("Model library") {
                    HStack {
                        TextField("Not configured", text: $modelsDirectory)
                        Button("Choose…") {
                            pendingPathImport = .modelsDirectory
                            isChoosingPath = true
                        }
                    }
                }
                LabeledContent("Helper override") {
                    HStack {
                        TextField("Use bundled development helper", text: $engineHelperPath)
                        Button("Choose…") {
                            pendingPathImport = .helperExecutable
                            isChoosingPath = true
                        }
                        if !engineHelperPath.isEmpty {
                            Button("Use Bundled") {
                                engineHelperPath = ""
                                selectionError = nil
                            }
                        }
                    }
                }

                Picker("Development segmentation backend", selection: $developmentSegmentationBackend) {
                    Text("Automatic").tag("automatic")
                    Text("SAM 2.1").tag("sam2")
                    Text("MLX SAM 3").tag("mlx-sam3")
                }

                Picker("Semantic VLM backend", selection: $developmentVLMBackend) {
                    Text("Automatic").tag("automatic")
                    Text("Ollama").tag("ollama")
                    Text("llama.cpp").tag("llamacpp")
                    Text("Managed local").tag("local")
                }

                Text("Automatic uses whatever the Python app has saved. The other choices apply to this app's helper only and never edit that file. Check Local Engine reports on whichever route is actually in use.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("MLX Python 3.13 runtime override (optional)", text: $mlxPythonPath)

                Text("A development app built with Scripts/build-app.sh uses its bundled helper automatically. This optional override is only for testing another local executable. Automatic preserves the legacy local preference. The selected model library and explicit backend are passed only to the development helper as in-memory overrides; they never edit the sibling Python checkout or its preferences.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("MLX SAM 3 automatically uses the existing local Skiagrafia Python 3.13 runtime. This field is only a verified local override. Check Local Engine verifies the runtime, MLX, source, and checkpoint; text detection and manual geometric boxes remain MLX-only when selected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let selectionError {
                    Label(selectionError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Results") {
                LabeledContent("Results folder") {
                    HStack {
                        Text(resultsFolderURL?.path ?? defaultResultsFolderDescription)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .foregroundStyle(resultsFolderURL == nil ? .secondary : .primary)
                            .textSelection(.enabled)

                        Button("Choose…") {
                            pendingPathImport = .resultsFolder
                            isChoosingPath = true
                        }

                        if resultsFolderURL != nil {
                            Button("Use Default") {
                                folderAuthorizations.clear(.resultsFolder)
                                resultsFolderURL = nil
                                selectionError = nil
                            }
                        }
                    }
                }

                Text("Batch runs are written to a Batch folder inside it, single images to an Exports folder. With nothing chosen both go to the application's own support folder, which is where every run before this one went.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task {
            resultsFolderURL = folderAuthorizations.access(for: .resultsFolder)?.url
        }
        .formStyle(.grouped)
        .padding()
        .frame(width: 560)
        // ONE importer: a second on the same view is never presented, so the
        // helper picker and the model-library picker could not both work.
        .fileImporter(
            isPresented: Binding(
                get: { isChoosingPath },
                set: { if !$0 { isChoosingPath = false } }
            ),
            allowedContentTypes: pendingPathImport?.allowsFolders == true ? [.folder] : [.item],
            allowsMultipleSelection: false
        ) { result in
            let requested = pendingPathImport
            pendingPathImport = nil
            isChoosingPath = false
            guard case let .success(urls) = result, let url = urls.first else { return }
            switch requested {
            case .helperExecutable:
                chooseHelper(url)
            case .modelsDirectory:
                chooseModelsDirectory(url)
            case .resultsFolder:
                chooseResultsFolder(url)
            case nil:
                break
            }
        }
    }

    /// The application's own support folder, named rather than left blank so
    /// the default is something a person can go and look at.
    private var defaultResultsFolderDescription: String {
        guard let root = try? OutputLocation.defaultRoot() else {
            return "Application Support (default)"
        }
        return "\(root.path) (default)"
    }

    /// Refuses a folder runs could not write into, at the moment of choosing
    /// rather than at the end of the first run that tried.
    private func chooseResultsFolder(_ url: URL) {
        do {
            try OutputLocation.validate(url)
            try folderAuthorizations.save(url, for: .resultsFolder, readOnly: false)
            resultsFolderURL = url.standardizedFileURL
            selectionError = nil
        } catch {
            selectionError = error.localizedDescription
        }
    }

    private func chooseHelper(_ url: URL) {
        guard url.isFileURL, FileManager.default.isExecutableFile(atPath: url.path) else {
            selectionError = "The selected helper must be a local executable file."
            return
        }
        engineHelperPath = url.path
        selectionError = nil
    }

    private func chooseModelsDirectory(_ url: URL) {
        guard url.isFileURL else {
            selectionError = "The selected model library must be a local folder."
            return
        }
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
        guard values?.isDirectory == true else {
            selectionError = "The selected model library must be a local folder."
            return
        }
        modelsDirectory = url.path
        selectionError = nil
    }
}
