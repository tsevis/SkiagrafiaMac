import Foundation

/// Finds a folder's optional Domain Guide.
///
/// Both workflows use the same local convention: the batch path looks in the
/// reviewed folder, the single-image path beside the image itself.
enum DomainGuideDiscovery {
    /// What a lookup found. A guide that exists but cannot be read is not the
    /// same as no guide -- it changes what the pipeline produces -- and
    /// collapsing both into nil made them indistinguishable on screen.
    struct Lookup: Equatable {
        let url: URL?
        let unreadableReason: String?

        static let none = Lookup(url: nil, unreadableReason: nil)
    }

    /// Mirrors the current Python workflow: a Domain Guide is opt-in only
    /// when the reviewed folder contains its conventional local TOML file.
    static func lookup(in inputDirectory: URL) -> Lookup {
        let candidate = inputDirectory.appendingPathComponent("skiagrafia_guide.toml")
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            return .none
        }
        do {
            let values = try candidate.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey]
            )
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                return Lookup(
                    url: nil,
                    unreadableReason: "A Domain Guide is present but is not a regular local file, so it was not used."
                )
            }
            return Lookup(url: candidate.standardizedFileURL, unreadableReason: nil)
        } catch {
            return Lookup(
                url: nil,
                unreadableReason: "A Domain Guide is present but could not be read, so it was not used: "
                    + error.localizedDescription
            )
        }
    }

    static func discoveredKnowledgePack(in inputDirectory: URL) -> URL? {
        lookup(in: inputDirectory).url
    }
}
