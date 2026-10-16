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

/// What the local semantic step does when its first answer is not enough.
enum EngineFallbackMode: String, Codable, CaseIterable, Sendable {
    case adaptiveAuto = "adaptive_auto"
    case alwaysEnrich = "always_enrich"
    case moondreamOnly = "moondream_only"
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
    var fallbackMode: EngineFallbackMode?
    var enableTiledFallback: Bool?
    var preservePathDetail: Bool?
    var discoverParts: Bool?
    /// Fill small holes and close edge notches: for solid objects whose mask
    /// has specks where the surface reflected light.
    var solidMasks: Bool?
    /// Ask the vision model whether each detected crop is the object itself
    /// rather than an icon or picture of it. One model call per instance.
    var verifyObjects: Bool?
    /// Redraw each whole object's edge with BiRefNet. Slower; needs the
    /// BiRefNet folder in the model library.
    var refineEdges: Bool?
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
        qualityProfile == nil && interrogationProfile == nil && fallbackMode == nil
            && enableTiledFallback == nil && preservePathDetail == nil
            && discoverParts == nil && solidMasks == nil && verifyObjects == nil
            && refineEdges == nil && cornerThreshold == nil
            && speckle == nil && lengthThreshold == nil && boxThreshold == nil && textThreshold == nil
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(qualityProfile, forKey: .qualityProfile)
        try container.encodeIfPresent(interrogationProfile, forKey: .interrogationProfile)
        try container.encodeIfPresent(fallbackMode, forKey: .fallbackMode)
        try container.encodeIfPresent(enableTiledFallback, forKey: .enableTiledFallback)
        try container.encodeIfPresent(preservePathDetail, forKey: .preservePathDetail)
        try container.encodeIfPresent(discoverParts, forKey: .discoverParts)
        try container.encodeIfPresent(solidMasks, forKey: .solidMasks)
        try container.encodeIfPresent(verifyObjects, forKey: .verifyObjects)
        try container.encodeIfPresent(refineEdges, forKey: .refineEdges)
        try container.encodeIfPresent(cornerThreshold, forKey: .cornerThreshold)
        try container.encodeIfPresent(speckle, forKey: .speckle)
        try container.encodeIfPresent(lengthThreshold, forKey: .lengthThreshold)
        try container.encodeIfPresent(boxThreshold, forKey: .boxThreshold)
        try container.encodeIfPresent(textThreshold, forKey: .textThreshold)
    }
}
