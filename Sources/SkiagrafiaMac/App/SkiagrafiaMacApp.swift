import SwiftUI

@main
struct SkiagrafiaMacApp: App {
    @StateObject private var workspace: WorkspaceModel
    @StateObject private var batch: BatchModel
    /// One folder, shared. Both workspaces write into it and all three views
    /// can change it, so separate copies would disagree the moment any
    /// column did.
    @StateObject private var resultsFolder: ResultsFolderAccess

    init() {
        let engineProvider: @Sendable () -> any EngineClient = { EngineClientFactory.make() }
        let resultsFolder = ResultsFolderAccess()
        _resultsFolder = StateObject(wrappedValue: resultsFolder)
        _workspace = StateObject(
            wrappedValue: WorkspaceModel(engineProvider: engineProvider, resultsFolder: resultsFolder)
        )
        _batch = StateObject(
            wrappedValue: BatchModel(engineProvider: engineProvider, resultsFolder: resultsFolder)
        )
    }

    /// Shown once per launch, and afterwards only on request. Stored rather
    /// than shown unconditionally so a relaunch during work does not put a
    /// window in front of someone every time.
    @State private var isShowingSplash = true

    /// The same key `AppRootView` reads. A menu item has to switch to the
    /// workspace that owns its file panel: only the visible workspace carries
    /// a `fileImporter`, so asking the hidden one for a folder raised no
    /// panel at all.
    @AppStorage("workspaceMode") private var workspaceModeRawValue = AppWorkspaceMode.singleImage.rawValue

    var body: some Scene {
        WindowGroup("Skiagrafia") {
            AppRootView()
                .environmentObject(workspace)
                .environmentObject(batch)
                .environmentObject(resultsFolder)
                .frame(minWidth: 1_180, minHeight: 760)
                .sheet(isPresented: $isShowingSplash) {
                    SplashView { isShowingSplash = false }
                }
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Skiagrafia") {
                    isShowingSplash = true
                }
            }

            CommandGroup(replacing: .newItem) {
                Button("Open Image…") {
                    show(.singleImage)
                    workspace.requestImageImport()
                }
                .keyboardShortcut("o")
            }

            CommandGroup(before: .toolbar) {
                ForEach(Array(AppWorkspaceMode.allCases.enumerated()), id: \.element) { index, mode in
                    Button(mode.title) {
                        show(mode)
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                }
                Divider()
            }

            CommandMenu("Processing") {
                Button("Scan Image") {
                    workspace.scan()
                }
                .keyboardShortcut("r")
                .disabled(!workspace.canScan)

                Button("Process Confirmed Labels") {
                    workspace.process()
                }
                .keyboardShortcut("p")
                .disabled(!workspace.canProcess)

                Button("Cancel Current Operation") {
                    workspace.cancelActiveOperation()
                }
                .keyboardShortcut(".")
                .disabled(!workspace.canCancel)
            }

            CommandMenu("Batch") {
                Button("Choose Batch Folder…") {
                    show(.batch)
                    batch.requestFolderImport()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(batch.phase.isWorking)

                Button("Open Existing Batch…") {
                    show(.batch)
                    batch.requestExistingBatchImport()
                }
                .disabled(batch.phase.isWorking)

                Button("Start Local Batch") {
                    batch.start()
                }
                .disabled(!batch.canStart)

                Button("Resume or Validate Batch") {
                    batch.resume()
                }
                .disabled(!batch.canResume && !batch.canValidateOutputs)

                Button("Retry Failed Batch Images") {
                    batch.retryFailed()
                }
                .disabled(!batch.canRetry)

                Button("Cancel Batch") {
                    batch.cancel()
                }
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(!batch.canCancel)
            }
        }

        Settings {
            SettingsView()
                .environmentObject(resultsFolder)
        }
    }

    private func show(_ mode: AppWorkspaceMode) {
        workspaceModeRawValue = mode.rawValue
    }
}
