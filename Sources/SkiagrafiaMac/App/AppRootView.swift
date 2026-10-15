import AppKit
import SwiftUI

struct AppRootView: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @EnvironmentObject private var batch: BatchModel
    @AppStorage("workspaceMode") private var workspaceModeRawValue = AppWorkspaceMode.singleImage.rawValue

    private var workspaceMode: Binding<AppWorkspaceMode> {
        Binding(
            get: { AppWorkspaceMode(rawValue: workspaceModeRawValue) ?? .singleImage },
            set: { workspaceModeRawValue = $0.rawValue }
        )
    }

    var body: some View {
        // The split view must be the window's root content: stacked in a
        // VStack with anything, even below it, its columns reserve the toolbar
        // band a second time and the right column's first rows slide under
        // it. So the mode picker lives in the toolbar and the status bar is a
        // bottom inset rather than a sibling.
        Group {
            switch workspaceMode.wrappedValue {
            case .singleImage:
                WorkspaceView()
            case .batch:
                BatchView()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            statusBar
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Workspace mode", selection: workspaceMode) {
                    ForEach(AppWorkspaceMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 232)
            }
        }
    }

    /// The studio mark in the window's bottom-left corner, beside what the
    /// application is currently doing. Follows HipparchusMac: a bar across the
    /// foot of the window rather than an overlay, so it cannot sit on top of a
    /// sidebar control or be clipped by one.
    private var statusBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                MakersMark()

                Text(statusText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(.bar)
    }

    private var statusText: String {
        switch workspaceMode.wrappedValue {
        case .singleImage:
            workspace.phase.title
        case .batch:
            batch.phase.title
        }
    }
}

/// The studio mark, and the link to tsevis.com.
private struct MakersMark: View {
    @Environment(\.openURL) private var openURL

    /// Measured rather than guessed: matched to the status bar's own type, so
    /// it stays right if that type ever changes.
    private static let height: CGFloat = NSFont.preferredFont(
        forTextStyle: .callout
    ).capHeight + 8

    var body: some View {
        Image(nsImage: SplashView.logoImage)
            .resizable()
            .frame(width: Self.height, height: Self.height)
            .onTapGesture {
                guard let url = URL(string: "https://tsevis.com") else { return }
                openURL(url)
            }
            .help("tsevis.com")
            .accessibilityLabel("Charis Tsevis — tsevis.com")
            .accessibilityAddTraits(.isLink)
    }
}
