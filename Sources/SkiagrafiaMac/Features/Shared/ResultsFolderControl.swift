import SwiftUI

/// Where a run's finished work is written, shown beside the controls that
/// decide what it produces.
///
/// The same choice Settings makes, over the same object: whichever column
/// names the folder, every column shows it. The sidebar is narrow, so the
/// row carries the folder's name and keeps the whole path for the tooltip.
struct ResultsFolderControl: View {
    @ObservedObject var resultsFolder: ResultsFolderAccess
    let isDisabled: Bool
    let choose: () -> Void

    var body: some View {
        Group {
            LabeledContent("Results folder") {
                HStack {
                    Text(resultsFolder.url?.lastPathComponent ?? "Application Support")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(resultsFolder.url == nil ? .secondary : .primary)
                        .help(resultsFolder.url?.path ?? Self.defaultDescription)

                    Spacer(minLength: 4)

                    Button("Choose…", action: choose)
                        .disabled(isDisabled)

                    if resultsFolder.url != nil {
                        Button("Default") {
                            resultsFolder.useDefault()
                        }
                        .disabled(isDisabled)
                    }
                }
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
