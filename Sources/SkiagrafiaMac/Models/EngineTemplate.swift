import Foundation

/// Something a saved template asks for that this app does not apply.
struct EngineTemplateUnsupportedSetting: Codable, Equatable, Hashable, Sendable {
    let setting: String
    let reason: String
}

/// A batch template saved in the local Python application.
///
/// It records more than this app's protocol carries, so `unsupported` lists
/// what adopting it would leave behind. That list is shown rather than
/// swallowed: a template applied in part, silently, would be worse than one
/// not offered at all.
struct EngineTemplate: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let createdAt: String
    let sourceImage: String
    let confirmedLabels: [String]
    let selectionRequest: String
    let outputMode: EngineOutputMode
    let processingOptions: EngineProcessingOptions
    let guideName: String?
    let unsupported: [EngineTemplateUnsupportedSetting]

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        sourceImage = try container.decodeIfPresent(String.self, forKey: .sourceImage) ?? ""
        confirmedLabels = try container.decodeIfPresent([String].self, forKey: .confirmedLabels) ?? []
        selectionRequest = try container.decodeIfPresent(String.self, forKey: .selectionRequest) ?? ""
        outputMode = try container.decodeIfPresent(EngineOutputMode.self, forKey: .outputMode)
            ?? .vectorAndBitmap
        processingOptions = try container.decodeIfPresent(
            EngineProcessingOptions.self, forKey: .processingOptions
        ) ?? EngineProcessingOptions()
        guideName = try container.decodeIfPresent(String.self, forKey: .guideName)
        unsupported = try container.decodeIfPresent(
            [EngineTemplateUnsupportedSetting].self, forKey: .unsupported
        ) ?? []
    }
}
