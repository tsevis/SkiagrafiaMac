import SwiftUI

/// Single Image / Batch, at the head of each sidebar. It used to sit in the
/// window toolbar, where macOS gives a segmented picker its own row under the
/// title and the split view's columns left an empty band beneath that row.
struct WorkspaceModePicker: View {
    @AppStorage("workspaceMode") private var workspaceModeRawValue = AppWorkspaceMode.singleImage.rawValue

    var body: some View {
        Picker("Workspace mode", selection: $workspaceModeRawValue) {
            ForEach(AppWorkspaceMode.allCases) { mode in
                Text(mode.title).tag(mode.rawValue)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .help("Switch between one image and a folder of images (⌘1, ⌘2)")
    }
}
