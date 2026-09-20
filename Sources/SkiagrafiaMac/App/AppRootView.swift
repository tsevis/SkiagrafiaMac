import SwiftUI

struct AppRootView: View {
    @AppStorage("workspaceMode") private var workspaceModeRawValue = AppWorkspaceMode.singleImage.rawValue

    private var workspaceMode: Binding<AppWorkspaceMode> {
        Binding(
            get: { AppWorkspaceMode(rawValue: workspaceModeRawValue) ?? .singleImage },
            set: { workspaceModeRawValue = $0.rawValue }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Workspace mode", selection: workspaceMode) {
                ForEach(AppWorkspaceMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 232)
            .padding(.vertical, 8)

            Divider()

            switch workspaceMode.wrappedValue {
            case .singleImage:
                WorkspaceView()
            case .batch:
                BatchView()
            }
        }
    }
}
