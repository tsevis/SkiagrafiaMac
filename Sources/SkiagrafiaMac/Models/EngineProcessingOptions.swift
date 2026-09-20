import Foundation

/// How thoroughly the local pipeline refines what it produces.
enum EngineQualityProfile: String, Codable, CaseIterable, Sendable {
    case fast, balanced, detailed

    var title: String {
        switch self {
        case .fast: "Fast"
        case .balanced: "Balanced"
        case .detailed: "Detailed"
        }
    }

    /// The core's own description of each profile.
    var detail: String {
        switch self {
        case .fast: "Binary alpha."
        case .balanced: "Object matte."
        case .detailed: "Full-resolution edges."
        }
    }
}

/// How hard the local semantic step works before it answers.
enum EngineInterrogationProfile: String, Codable, CaseIterable, Sendable {
    case fast, balanced, deep

    var title: String {
        switch self {
        case .fast: "Fast"
        case .balanced: "Balanced"
        case .deep: "Deep"
        }
    }
}

/// Per-run pipeline settings sent with a request.
///
/// Every one of these already reaches the pipeline through the Python
/// application's `preferences.json`, which this app never edits. Sending them
/// with the request is how a person chooses them here without touching that
/// file, and anything left unset keeps meaning "use whatever that file says".
///
/// Unset values are omitted rather than encoded as null, so choosing nothing
/// sends an empty object.
struct EngineProcessingOptions: Codable, Equatable, Sendable {
    var qualityProfile: EngineQualityProfile?
    var interrogationProfile: EngineInterrogationProfile?
    var preservePathDetail: Bool?
    var discoverParts: Bool?
    var cornerThreshold: Int?
    var speckle: Int?
    var lengthThreshold: Double?
    var boxThreshold: Double?
    var textThreshold: Double?

    /// The ranges the core documents for these same fields.
    static let cornerThresholdRange = 30...90
    static let speckleRange = 2...20
    static let lengthThresholdRange = 2.0...8.0

    var isEmpty: Bool {
        qualityProfile == nil && interrogationProfile == nil && preservePathDetail == nil
            && discoverParts == nil && cornerThreshold == nil && speckle == nil
            && lengthThreshold == nil && boxThreshold == nil && textThreshold == nil
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(qualityProfile, forKey: .qualityProfile)
        try container.encodeIfPresent(interrogationProfile, forKey: .interrogationProfile)
        try container.encodeIfPresent(preservePathDetail, forKey: .preservePathDetail)
        try container.encodeIfPresent(discoverParts, forKey: .discoverParts)
        try container.encodeIfPresent(cornerThreshold, forKey: .cornerThreshold)
        try container.encodeIfPresent(speckle, forKey: .speckle)
        try container.encodeIfPresent(lengthThreshold, forKey: .lengthThreshold)
        try container.encodeIfPresent(boxThreshold, forKey: .boxThreshold)
        try container.encodeIfPresent(textThreshold, forKey: .textThreshold)
    }
}
