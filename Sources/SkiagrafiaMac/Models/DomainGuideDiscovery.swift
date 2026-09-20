import Foundation

/// Finds a folder's optional Domain Guide.
///
/// Both workflows use the same local convention: the batch path looks in the
/// reviewed folder, the single-image path beside the image itself.
enum DomainGuideDiscovery {
    /// Mirrors the current Python workflow: a Domain Guide is opt-in only
    /// when the reviewed folder contains its conventional local TOML file.
    static func discoveredKnowledgePack(in inputDirectory: URL) -> URL? {
        let candidate = inputDirectory.appendingPathComponent("skiagrafia_guide.toml")
        do {
            let values = try candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                return nil
            }
            return candidate.standardizedFileURL
        } catch {
            return nil
        }
    }
}
