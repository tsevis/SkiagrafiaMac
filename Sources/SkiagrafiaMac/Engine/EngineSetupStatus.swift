import Foundation

enum EngineSetupIssueSeverity: String, Codable, Equatable, Sendable {
    case info
    case warning
    case error
}

/// A named prerequisite checked by `setupStatus`. Components make the
/// development preflight actionable without inferring that a missing model or
/// Python runtime can be substituted by another backend.
enum EngineSetupComponentState: String, Codable, Equatable, Sendable {
    case ready
    case warning
    case error
    case notRequired
}

struct EngineSetupComponent: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let state: EngineSetupComponentState
    let detail: String
    let remediation: String?
}

struct EngineSetupIssue: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let severity: EngineSetupIssueSeverity
    let message: String
    let remediation: String?
}

/// Read-only local readiness information. This does not download models,
/// contact a service, or start the ML pipeline.
/// A Domain Guide the local core ships, offered instead of a folder's own.
struct EnginePreset: Codable, Equatable, Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    /// The wording the preset suggests. It is a starting point the person can
    /// edit, never a confirmation on their behalf.
    let selectionRequest: String
}

struct EngineSetupStatus: Codable, Equatable, Sendable {
    let isReady: Bool
    let legacySourceURL: URL?
    let pythonVersion: String?
    let configuredSegmentationBackend: String?
    let effectiveSegmentationBackend: String?
    let issues: [EngineSetupIssue]
    /// Additive v1 preflight detail. Older helpers omit it, in which case the
    /// app still renders the protocol's existing issue list.
    let components: [EngineSetupComponent]
    /// Bundled presets the local core ships. Additive in protocol v1.
    let presets: [EnginePreset]

    init(
        isReady: Bool,
        legacySourceURL: URL?,
        pythonVersion: String?,
        configuredSegmentationBackend: String?,
        effectiveSegmentationBackend: String?,
        issues: [EngineSetupIssue],
        components: [EngineSetupComponent] = [],
        presets: [EnginePreset] = []
    ) {
        self.isReady = isReady
        self.legacySourceURL = legacySourceURL
        self.pythonVersion = pythonVersion
        self.configuredSegmentationBackend = configuredSegmentationBackend
        self.effectiveSegmentationBackend = effectiveSegmentationBackend
        self.issues = issues
        self.components = components
        self.presets = presets
    }

    private enum CodingKeys: String, CodingKey {
        case isReady, legacySourceURL, pythonVersion, configuredSegmentationBackend
        case effectiveSegmentationBackend, issues, components, presets
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isReady = try container.decode(Bool.self, forKey: .isReady)
        legacySourceURL = try container.decodeIfPresent(URL.self, forKey: .legacySourceURL)
        pythonVersion = try container.decodeIfPresent(String.self, forKey: .pythonVersion)
        configuredSegmentationBackend = try container.decodeIfPresent(String.self, forKey: .configuredSegmentationBackend)
        effectiveSegmentationBackend = try container.decodeIfPresent(String.self, forKey: .effectiveSegmentationBackend)
        issues = try container.decodeIfPresent([EngineSetupIssue].self, forKey: .issues) ?? []
        components = try container.decodeIfPresent([EngineSetupComponent].self, forKey: .components) ?? []
        presets = try container.decodeIfPresent([EnginePreset].self, forKey: .presets) ?? []
    }
}
