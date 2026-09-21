import Foundation

/// The folder finished work is written to, and the authorization to write
/// there.
///
/// One instance, shared by both workspaces and by Settings. Separate copies
/// would disagree the moment either column changed the folder, and the point
/// of showing it beside the run is that it agrees with Settings.
///
/// The token is held for as long as the object lives rather than for the
/// length of a lookup: dropping it would end the authorization mid-run once
/// this bundle is sandboxed.
@MainActor
final class ResultsFolderAccess: ObservableObject {
    /// The chosen folder, or nil for the application's own support folder.
    @Published private(set) var url: URL?
    /// Why the last choice was refused, if it was. Cleared by a choice that
    /// succeeds and by returning to the default.
    @Published private(set) var refusal: String?

    private let authorizations: FolderAuthorizationStore
    private var access: SecurityScopedFolderAccess?

    init(authorizations: FolderAuthorizationStore = FolderAuthorizationStore()) {
        self.authorizations = authorizations
        access = authorizations.access(for: .resultsFolder)
        url = access?.url
    }

    /// Adopts a folder, or reports why it cannot be used.
    ///
    /// A refusal changes nothing: reporting the fault while quietly pointing
    /// runs at an unwritable folder would be worse than either alone.
    func choose(_ candidate: URL) {
        do {
            try OutputLocation.validate(candidate)
            try authorizations.save(candidate, for: .resultsFolder, readOnly: false)
            let renewed = authorizations.access(for: .resultsFolder)
            access = renewed
            url = renewed?.url ?? candidate.standardizedFileURL
            refusal = nil
        } catch {
            refusal = error.localizedDescription
        }
    }

    /// Returns runs to the application's own support folder.
    func useDefault() {
        authorizations.clear(.resultsFolder)
        access = nil
        url = nil
        refusal = nil
    }

    /// What a run about to start should write into, or nil for the default.
    func current() -> URL? {
        url
    }
}
