import AppKit
import Foundation

enum EngineReadiness: Equatable {
    case unknown
    case checking
    case ready(EngineSetupStatus)
    case needsAttention(EngineSetupStatus)
    case unavailable(String)

    var allowsProcessing: Bool {
        if case .ready = self {
            return true
        }
        return false
    }

    var usesMLXSAM3: Bool {
        switch self {
        case let .ready(status), let .needsAttention(status):
            return status.effectiveSegmentationBackend == "mlx-sam3"
        case .unknown, .checking, .unavailable:
            return false
        }
    }

    var title: String {
        return switch self {
        case .unknown:
            "Engine has not been checked"
        case .checking:
            "Checking local engine…"
        case let .ready(status):
            "Ready · \(status.effectiveSegmentationBackend ?? "default backend") · Python \(status.pythonVersion ?? "unknown")"
        case .needsAttention:
            "Local engine needs attention"
        case let .unavailable(message):
            message
        }
    }
}

enum CanvasDisplayMode: String, CaseIterable, Identifiable {
    case original
    case composite
    case masks

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original:
            "Original"
        case .composite:
            "Composite"
        case .masks:
            "Masks"
        }
    }
}

enum CanvasViewportTransform {
    static let minimumZoom: CGFloat = 0.25
    static let maximumZoom: CGFloat = 8

    static func fittedSize(image: CGSize, in container: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0, container.width > 0, container.height > 0 else {
            return .zero
        }
        let scale = min(container.width / image.width, container.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }

    static func clampedZoom(_ value: CGFloat) -> CGFloat {
        min(max(value, minimumZoom), maximumZoom)
    }

    static func clampedPan(
        _ proposed: CGSize,
        imageSize: CGSize,
        containerSize: CGSize,
        zoom: CGFloat
    ) -> CGSize {
        let scaledWidth = imageSize.width * zoom
        let scaledHeight = imageSize.height * zoom
        let horizontalLimit = max(0, (scaledWidth - containerSize.width) / 2)
        let verticalLimit = max(0, (scaledHeight - containerSize.height) / 2)
        return CGSize(
            width: min(max(proposed.width, -horizontalLimit), horizontalLimit),
            height: min(max(proposed.height, -verticalLimit), verticalLimit)
        )
    }
}

struct ImportedImage: Identifiable {
    let id = UUID()
    let url: URL
    let image: NSImage
    let pixelSize: CGSize
}

struct NormalizedRect: Codable, Equatable, Hashable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    func rect(in size: CGSize) -> CGRect {
        CGRect(
            x: size.width * x,
            y: size.height * y,
            width: size.width * width,
            height: size.height * height
        )
    }

    var isUsable: Bool {
        x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= 1 && y + height <= 1
    }
}

/// A user-drawn segmentation prompt. Its rectangle is normalized to the
/// imported image so the engine can convert it to exact source pixels without
/// relying on the current SwiftUI viewport size or zoom level.
struct ManualDetection: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: UUID
    let label: String
    let boundingBox: NormalizedRect

    init(id: UUID = UUID(), label: String, boundingBox: NormalizedRect) {
        self.id = id
        self.label = label
        self.boundingBox = boundingBox
    }
}

struct DetectionCandidate: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let label: String
    let confidence: Double?
    let boundingBox: NormalizedRect?
    /// Parts the local core identified as belonging to this candidate. They
    /// are review suggestions like the candidate itself, never confirmations.
    let children: [String]

    init(
        id: String,
        label: String,
        confidence: Double?,
        boundingBox: NormalizedRect?,
        children: [String] = []
    ) {
        self.id = id
        self.label = label
        self.confidence = confidence
        self.boundingBox = boundingBox
        self.children = children
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        label = try container.decode(String.self, forKey: .label)
        confidence = try container.decodeIfPresent(Double.self, forKey: .confidence)
        boundingBox = try container.decodeIfPresent(NormalizedRect.self, forKey: .boundingBox)
        // Additive in protocol v1: a helper that predates child parts must
        // still decode rather than failing the whole scan.
        children = try container.decodeIfPresent([String].self, forKey: .children) ?? []
    }
}

enum WorkspacePhase: Equatable {
    case empty
    case ready
    case scanning(progress: Double?)
    case processing(progress: Double?, message: String)
    case cancelling
    case processed(message: String)
    case cancelled
    case failed(message: String)

    var title: String {
        switch self {
        case .empty:
            "Choose an image to begin"
        case .ready:
            "Ready to scan"
        case let .scanning(progress):
            if let progress {
                "Scanning \(Int(progress * 100))%"
            } else {
                "Scanning"
            }
        case let .processing(progress, message):
            if let progress {
                "Processing \(Int(progress * 100))% — \(message)"
            } else {
                "Processing — \(message)"
            }
        case .cancelling:
            "Cancelling local engine…"
        case let .processed(message):
            message
        case .cancelled:
            "Processing cancelled"
        case let .failed(message):
            message
        }
    }

    var isWorking: Bool {
        switch self {
        case .scanning, .processing, .cancelling:
            true
        case .empty, .ready, .processed, .cancelled, .failed:
            false
        }
    }
}

/// What the single-image panel is being raised for.
///
/// It used to raise one panel for one thing, so a boolean was enough. A
/// second destination needs the difference carried, because one view presents
/// only one `fileImporter` and the two differ in what they may select.
enum WorkspaceImport: Equatable, Identifiable, Sendable {
    case image
    /// Where this run's finished work should be written.
    case resultsFolder

    var id: Self { self }

    var allowsFolders: Bool {
        switch self {
        case .image: false
        case .resultsFolder: true
        }
    }
}
