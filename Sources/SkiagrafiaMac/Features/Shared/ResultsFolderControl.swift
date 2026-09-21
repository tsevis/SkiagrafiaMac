import SwiftUI

/// Where a run's finished work is written.
///
/// Laid out as the sidebar lays out everything else: a labelled value, then
/// full-width buttons. A `LabeledContent` holding its own buttons fits the
/// Settings window and not a 250-point column, where it is squeezed to the
/// point of being missed.
struct ResultsFolderControl: View {
    @ObservedObject var resultsFolder: ResultsFolderAccess
    let isDisabled: Bool
    let choose: () -> Void

    var body: some View {
        Group {
            LabeledContent("Folder", value: resultsFolder.url?.lastPathComponent ?? "Application Support")

            Text(resultsFolder.url?.path ?? Self.defaultDescription)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.head)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            Button("Choose Destination Folder…", systemImage: "folder.badge.gearshape", action: choose)
                .disabled(isDisabled)

            if resultsFolder.url != nil {
                Button("Use Default Location", systemImage: "arrow.uturn.backward") {
                    resultsFolder.useDefault()
                }
                .disabled(isDisabled)
            }

            if let refusal = resultsFolder.refusal {
                Label(refusal, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Named rather than left blank, so the default is a place a person can
    /// go and look at.
    static var defaultDescription: String {
        (try? OutputLocation.defaultRoot().path) ?? "the application's own support folder"
    }
}
