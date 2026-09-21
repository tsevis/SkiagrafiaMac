import SwiftUI

@main
struct SkiagrafiaMacApp: App {
    @StateObject private var workspace: WorkspaceModel
    @StateObject private var batch: BatchModel

    init() {
        let engineProvider: @Sendable () -> any EngineClient = { EngineClientFactory.make() }
        _workspace = StateObject(
            wrappedValue: WorkspaceModel(engineProvider: engineProvider)
        )
        _batch = StateObject(wrappedValue: BatchModel(engineProvider: engineProvider))
    }

    /// Shown once per launch, and afterwards only on request. Stored rather
    /// than shown unconditionally so a relaunch during work does not put a
    /// window in front of someone every time.
    @State private var isShowingSplash = true

    var body: some Scene {
        WindowGroup("Skiagrafia") {
            AppRootView()
                .environmentObject(workspace)
                .environmentObject(batch)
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
                    workspace.requestImageImport()
                }
                .keyboardShortcut("o")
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
                    batch.requestFolderImport()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                Button("Open Existing Batch…") {
                    batch.requestExistingBatchImport()
                }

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
        }
    }
}
