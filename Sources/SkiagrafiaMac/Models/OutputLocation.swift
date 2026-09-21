import Foundation

/// Where finished work is written.
///
/// Both workspaces used to build a path inside the application's own support
/// folder and write there without asking. Nothing in the interface named that
/// folder, so "Show in Finder" after a run was the only way to reach it.
/// Settings can now name a folder instead; this decides which of the two a
/// run uses, and checks it before the work starts rather than after.
enum OutputLocation {
    /// Batch and single-image runs keep separate shelves under whichever root
    /// they are given, so one chosen folder can hold both and stay readable.
    enum Shelf: String {
        case batch = "Batch"
        case exports = "Exports"
    }

    /// The application's own support folder: what a run uses when Settings
    /// names nothing. Unchanged from what runs did before a folder could be
    /// chosen, so an unset preference strands no existing work.
    static func defaultRoot(fileManager: FileManager = .default) throws -> URL {
        try fileManager
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Skiagrafia", isDirectory: true)
            .standardizedFileURL
    }

    /// The folder a run writes into.
    ///
    /// A chosen folder that cannot be used is reported rather than quietly
    /// swapped for the default: writing somewhere other than where someone
    /// asked is how finished work goes missing.
    static func resolve(configured: URL?, fileManager: FileManager = .default) throws -> URL {
        guard let configured else {
            return try defaultRoot(fileManager: fileManager)
        }
        try validate(configured, fileManager: fileManager)
        return configured.standardizedFileURL
    }

    /// Checks a folder before a run commits to it. Separate from `resolve` so
    /// Settings can say the same thing at the moment of choosing.
    static func validate(_ url: URL, fileManager: FileManager = .default) throws {
        let standardURL = url.standardizedFileURL
        guard standardURL.isFileURL else {
            throw OutputLocationError.notAFolder(standardURL)
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: standardURL.path, isDirectory: &isDirectory) else {
            throw OutputLocationError.missing(standardURL)
        }
        guard isDirectory.boolValue else {
            throw OutputLocationError.notAFolder(standardURL)
        }
        guard fileManager.isWritableFile(atPath: standardURL.path) else {
            throw OutputLocationError.notWritable(standardURL)
        }
    }

    /// Creates and returns one run's folder under `root`.
    static func directory(
        in root: URL,
        shelf: Shelf,
        named name: String,
        fileManager: FileManager = .default
    ) throws -> URL {
        let directory = root
            .appendingPathComponent(shelf.rawValue, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
            .standardizedFileURL
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

enum OutputLocationError: LocalizedError, Equatable {
    case missing(URL)
    case notAFolder(URL)
    case notWritable(URL)

    var errorDescription: String? {
        switch self {
        case let .missing(url):
            "The results folder is no longer there: \(url.path). Choose another in Settings."
        case let .notAFolder(url):
            "The results folder is not a folder: \(url.path). Choose another in Settings."
        case let .notWritable(url):
            "The results folder cannot be written to: \(url.path). Choose another in Settings."
        }
    }
}

/// Holds the authorization for the folder Settings names for finished work.
///
/// Both workspaces need it, and both must keep the token alive for as long as
/// a run writes rather than for the length of the lookup: dropping it would
/// end the authorization mid-run once this bundle is sandboxed.
@MainActor
final class ResultsFolderAccess {
    private let authorizations: FolderAuthorizationStore
    private var access: SecurityScopedFolderAccess?

    init(authorizations: FolderAuthorizationStore = FolderAuthorizationStore()) {
        self.authorizations = authorizations
    }

    /// The chosen folder, or nil when Settings names none.
    func current() -> URL? {
        access = authorizations.access(for: .resultsFolder)
        return access?.url
    }
}
