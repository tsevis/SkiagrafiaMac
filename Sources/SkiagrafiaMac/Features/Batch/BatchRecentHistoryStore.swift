import Foundation

/// The short list of local batch folders this app started.
///
/// It holds references only. Forgetting an entry removes the reference and
/// never any generated output, and a folder that no longer exists is
/// dropped on read rather than offered as though it did.
enum BatchRecentHistoryStore {
    private static let defaultsKey = "recentBatchOutputDirectories"
    static let maximumEntries = 8

    static func load() -> [URL] {
        let rawURLs = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
        var seen: Set<URL> = []
        return rawURLs.compactMap(URL.init(string:)).compactMap { url in
            let standardURL = url.standardizedFileURL
            guard standardURL.isFileURL,
                  FileManager.default.fileExists(atPath: standardURL.path),
                  !seen.contains(standardURL) else {
                return nil
            }
            seen.insert(standardURL)
            return standardURL
        }
    }

    static func save(_ urls: [URL]) {
        UserDefaults.standard.set(urls.map(\.absoluteString), forKey: defaultsKey)
    }
}
