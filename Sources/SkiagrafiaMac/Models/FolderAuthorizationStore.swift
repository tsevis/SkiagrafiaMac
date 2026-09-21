import Foundation

/// Keeps a security-scoped folder access token alive for as long as a model
/// needs it. `startAccessingSecurityScopedResource()` is harmless for the
/// current unsandboxed development build (it returns false), but becomes the
/// authorization lifetime when a future bundle is sandboxed.
final class SecurityScopedFolderAccess {
    let url: URL
    private let didStartAccessing: Bool

    init(_ url: URL) {
        let standardURL = url.standardizedFileURL
        self.url = standardURL
        didStartAccessing = standardURL.startAccessingSecurityScopedResource()
    }

    deinit {
        if didStartAccessing {
            url.stopAccessingSecurityScopedResource()
        }
    }
}

/// Persistent references are deliberately limited to the folders whose
/// authorization can be useful across launches. Image files themselves and
/// generated batch manifests are never copied into UserDefaults.
final class FolderAuthorizationStore {
    enum Key: String {
        case lastBatchInputFolder
        case lastRestoredBatchFolder
        /// Where finished work is written, when Settings names a folder.
        /// Unlike the input folder this is saved read-write: runs write into
        /// it.
        case resultsFolder
    }

    private let defaults: UserDefaults
    private let keyPrefix = "securityScopedFolderBookmark."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func save(_ url: URL, for key: Key, readOnly: Bool) throws {
        guard Self.isLocalDirectory(url) else {
            throw FolderAuthorizationError.notALocalDirectory
        }
        var options: URL.BookmarkCreationOptions = [.withSecurityScope]
        if readOnly {
            options.insert(.securityScopeAllowOnlyReadAccess)
        }
        let data = try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(data, forKey: defaultsKey(for: key))
    }

    func access(for key: Key) -> SecurityScopedFolderAccess? {
        guard let data = defaults.data(forKey: defaultsKey(for: key)) else {
            return nil
        }
        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            guard Self.isLocalDirectory(url) else {
                clear(key)
                return nil
            }
            // A renewed bookmark is best-effort. The resolved URL remains
            // valid for this session even if a volume does not permit a new
            // bookmark to be written at this moment.
            if isStale {
                try? save(url, for: key, readOnly: key == .lastBatchInputFolder)
            }
            return SecurityScopedFolderAccess(url)
        } catch {
            clear(key)
            return nil
        }
    }

    func hasAuthorization(for key: Key) -> Bool {
        defaults.data(forKey: defaultsKey(for: key)) != nil
    }

    func clear(_ key: Key) {
        defaults.removeObject(forKey: defaultsKey(for: key))
    }

    private func defaultsKey(for key: Key) -> String {
        keyPrefix + key.rawValue
    }

    private static func isLocalDirectory(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

enum FolderAuthorizationError: LocalizedError {
    case notALocalDirectory

    var errorDescription: String? {
        switch self {
        case .notALocalDirectory:
            "Only an existing local folder can be authorized."
        }
    }
}
