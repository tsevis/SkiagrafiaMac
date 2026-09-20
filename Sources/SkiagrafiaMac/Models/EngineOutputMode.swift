import Foundation

/// What a run is asked to produce.
///
/// The raw values are the exact strings the engine accepts; the core takes
/// `output_mode` as an orchestrator argument and keeps no preference for it,
/// so the choice travels with the request.
enum EngineOutputMode: String, Codable, CaseIterable, Sendable {
    case vectorAndBitmap = "vector+bitmap"
    case vector
    case bitmap

    var title: String {
        switch self {
        case .vectorAndBitmap: "SVG and TIFF"
        case .vector: "SVG only"
        case .bitmap: "TIFF only"
        }
    }

    var detail: String {
        switch self {
        case .vectorAndBitmap: "Every layer gets a matte and a TIFF beside the vector output."
        case .vector: "Skips the per-layer matte and TIFF work; the all-objects sidecar is still written."
        case .bitmap: "Layer mattes and TIFFs without tracing them to vector paths."
        }
    }
}
