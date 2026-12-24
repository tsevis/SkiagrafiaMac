import SwiftUI

/// The left column of both workspaces: the mode picker, fixed, above the
/// steps of a run.
///
/// The picker being a sibling of the form is what keeps the form out of the
/// title bar. A scrolling view that touches the top of the window extends
/// under it, and the scrolled rows showed through behind the window buttons.
struct WorkspaceSidebar<Steps: View>: View {
    @ViewBuilder let steps: () -> Steps

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceModePicker()
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            Form(content: steps)
                .formStyle(.grouped)
        }
    }
}
