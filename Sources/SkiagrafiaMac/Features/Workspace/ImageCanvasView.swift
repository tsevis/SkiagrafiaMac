import SwiftUI
import UniformTypeIdentifiers

struct ImageCanvasView: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    @State private var isDropTargeted = false
    @State private var displayMode: CanvasDisplayMode = .composite
    @State private var zoom: CGFloat = 1
    @State private var pan = CGSize.zero

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color(nsColor: .windowBackgroundColor)

                if let imported = workspace.importedImage {
                    ImportedImageCanvas(
                        imported: imported,
                        displayMode: displayMode,
                        zoom: $zoom,
                        pan: $pan,
                        manualBoxLabel: workspace.activeManualBoxLabel,
                        manualDetections: workspace.manualDetections,
                        onManualBoxFinished: workspace.addManualDetection
                    )
                    .padding(28)

                    if let label = workspace.activeManualBoxLabel {
                        ManualBoxInstruction(label: label, cancel: workspace.cancelManualBox)
                            .padding(16)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }

                    CanvasViewportControls(
                        displayMode: $displayMode,
                        zoom: zoom,
                        zoomOut: { updateZoom(by: 1 / 1.25) },
                        zoomIn: { updateZoom(by: 1.25) },
                        fit: resetViewport
                    )
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                } else {
                    ContentUnavailableView(
                        "Drop an image here",
                        systemImage: "photo.badge.plus",
                        description: Text("PNG, JPEG, TIFF, BMP, and WebP can be opened locally."))
                }

                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(.tint, style: StrokeStyle(lineWidth: 3, dash: [8]))
                        .padding(18)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .onChange(of: workspace.importedImage?.id) { _, _ in
            resetViewport()
        }
        .onChange(of: workspace.activeManualBoxLabel) { _, label in
            if label != nil {
                displayMode = .original
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: acceptDrop)
    }

    private func updateZoom(by factor: CGFloat) {
        zoom = CanvasViewportTransform.clampedZoom(zoom * factor)
    }

    private func resetViewport() {
        zoom = 1
        pan = .zero
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else {
            return false
        }

        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else {
                return
            }
            DispatchQueue.main.async {
                workspace.loadImage(from: url)
            }
        }
        return true
    }
}

private struct ImportedImageCanvas: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    let imported: ImportedImage
    let displayMode: CanvasDisplayMode
    @Binding var zoom: CGFloat
    @Binding var pan: CGSize
    let manualBoxLabel: String?
    let manualDetections: [ManualDetection]
    let onManualBoxFinished: (String, NormalizedRect) -> Void
    @State private var magnificationStart: CGFloat?
    @State private var dragStart: CGSize?
    @State private var manualBoxStart: CGPoint?
    @State private var manualBoxPreview: NormalizedRect?

    var body: some View {
        GeometryReader { geometry in
            let fittedSize = CanvasViewportTransform.fittedSize(
                image: imported.pixelSize,
                in: geometry.size
            )

            ZStack {
                CanvasImageContents(
                    imported: imported,
                    displayMode: displayMode,
                    manualDetections: manualDetections,
                    manualBoxPreview: manualBoxPreview,
                    manualBoxLabel: manualBoxLabel
                )
                    .frame(width: fittedSize.width, height: fittedSize.height)
                    .scaleEffect(zoom)
                    .offset(pan)
                    .shadow(color: .black.opacity(displayMode == .masks ? 0 : 0.18), radius: 12, y: 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .clipped()
            .gesture(dragGesture(fittedSize: fittedSize, containerSize: geometry.size))
            .simultaneousGesture(magnifyGesture(fittedSize: fittedSize, containerSize: geometry.size))
            .onChange(of: zoom) { _, newZoom in
                pan = CanvasViewportTransform.clampedPan(
                    pan,
                    imageSize: fittedSize,
                    containerSize: geometry.size,
                    zoom: newZoom
                )
            }
            .onChange(of: manualBoxLabel) { _, _ in
                manualBoxStart = nil
                manualBoxPreview = nil
            }
            .accessibilityLabel("Image viewport")
        }
    }

    private func dragGesture(fittedSize: CGSize, containerSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                if manualBoxLabel != nil {
                    let point = normalizedPoint(
                        value.location,
                        fittedSize: fittedSize,
                        containerSize: containerSize
                    )
                    if manualBoxStart == nil {
                        manualBoxStart = normalizedPoint(
                            value.startLocation,
                            fittedSize: fittedSize,
                            containerSize: containerSize
                        )
                    }
                    if let start = manualBoxStart {
                        manualBoxPreview = normalizedRect(from: start, to: point)
                    }
                    return
                }

                if dragStart == nil {
                    dragStart = pan
                }
                let start = dragStart ?? .zero
                pan = CanvasViewportTransform.clampedPan(
                    CGSize(
                        width: start.width + value.translation.width,
                        height: start.height + value.translation.height
                    ),
                    imageSize: fittedSize,
                    containerSize: containerSize,
                    zoom: zoom
                )
            }
            .onEnded { _ in
                if let label = manualBoxLabel {
                    let completedBox = manualBoxPreview
                    manualBoxStart = nil
                    manualBoxPreview = nil
                    if let completedBox, completedBox.isUsable {
                        onManualBoxFinished(label, completedBox)
                    }
                    return
                }
                dragStart = nil
            }
    }

    private func normalizedPoint(
        _ location: CGPoint,
        fittedSize: CGSize,
        containerSize: CGSize
    ) -> CGPoint {
        let scaledSize = CGSize(width: fittedSize.width * zoom, height: fittedSize.height * zoom)
        guard scaledSize.width > 0, scaledSize.height > 0 else {
            return .zero
        }
        let origin = CGPoint(
            x: (containerSize.width - scaledSize.width) / 2 + pan.width,
            y: (containerSize.height - scaledSize.height) / 2 + pan.height
        )
        return CGPoint(
            x: min(max((location.x - origin.x) / scaledSize.width, 0), 1),
            y: min(max((location.y - origin.y) / scaledSize.height, 0), 1)
        )
    }

    private func normalizedRect(from start: CGPoint, to end: CGPoint) -> NormalizedRect {
        let x = min(start.x, end.x)
        let y = min(start.y, end.y)
        return NormalizedRect(
            x: Double(x),
            y: Double(y),
            width: Double(abs(end.x - start.x)),
            height: Double(abs(end.y - start.y))
        )
    }

    private func magnifyGesture(fittedSize: CGSize, containerSize: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if magnificationStart == nil {
                    magnificationStart = zoom
                }
                zoom = CanvasViewportTransform.clampedZoom((magnificationStart ?? zoom) * value.magnification)
                pan = CanvasViewportTransform.clampedPan(
                    pan,
                    imageSize: fittedSize,
                    containerSize: containerSize,
                    zoom: zoom
                )
            }
            .onEnded { _ in
                magnificationStart = nil
            }
    }
}

private struct CanvasImageContents: View {
    @EnvironmentObject private var workspace: WorkspaceModel
    let imported: ImportedImage
    let displayMode: CanvasDisplayMode
    let manualDetections: [ManualDetection]
    let manualBoxPreview: NormalizedRect?
    let manualBoxLabel: String?

    var body: some View {
        ZStack {
            if displayMode == .masks {
                MaskCheckerboard()
            } else {
                Image(nsImage: imported.image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            }

            if displayMode != .original {
                ForEach(workspace.visibleLayers) { layer in
                    MaskOverlay(layer: layer, opacity: displayMode == .masks ? 0.78 : 0.56)
                }
            }

            if displayMode != .masks {
                GeometryReader { imageGeometry in
                    ForEach(workspace.candidates) { candidate in
                        if let box = candidate.boundingBox {
                            CandidateOverlay(candidate: candidate)
                                .frame(
                                    width: imageGeometry.size.width * box.width,
                                    height: imageGeometry.size.height * box.height
                                )
                                .position(
                                    x: imageGeometry.size.width * (box.x + box.width / 2),
                                    y: imageGeometry.size.height * (box.y + box.height / 2)
                                )
                        }
                    }

                    ForEach(manualDetections) { detection in
                        ManualBoxOverlay(
                            label: detection.label,
                            boundingBox: detection.boundingBox,
                            isPreview: false
                        )
                        .frame(
                            width: imageGeometry.size.width * detection.boundingBox.width,
                            height: imageGeometry.size.height * detection.boundingBox.height
                        )
                        .position(
                            x: imageGeometry.size.width * (detection.boundingBox.x + detection.boundingBox.width / 2),
                            y: imageGeometry.size.height * (detection.boundingBox.y + detection.boundingBox.height / 2)
                        )
                    }

                    if let manualBoxPreview, let manualBoxLabel {
                        ManualBoxOverlay(
                            label: manualBoxLabel,
                            boundingBox: manualBoxPreview,
                            isPreview: true
                        )
                        .frame(
                            width: imageGeometry.size.width * manualBoxPreview.width,
                            height: imageGeometry.size.height * manualBoxPreview.height
                        )
                        .position(
                            x: imageGeometry.size.width * (manualBoxPreview.x + manualBoxPreview.width / 2),
                            y: imageGeometry.size.height * (manualBoxPreview.y + manualBoxPreview.height / 2)
                        )
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}

private struct CanvasViewportControls: View {
    @Binding var displayMode: CanvasDisplayMode
    let zoom: CGFloat
    let zoomOut: () -> Void
    let zoomIn: () -> Void
    let fit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Picker("Canvas display", selection: $displayMode) {
                ForEach(CanvasDisplayMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 242)

            Divider()
                .frame(height: 18)

            Button(action: zoomOut) {
                Image(systemName: "minus.magnifyingglass")
            }
            .accessibilityLabel("Zoom out")

            Text("\(Int((zoom * 100).rounded()))%")
                .monospacedDigit()
                .frame(minWidth: 42)

            Button(action: zoomIn) {
                Image(systemName: "plus.magnifyingglass")
            }
            .accessibilityLabel("Zoom in")

            Button("Fit", action: fit)
        }
        .controlSize(.small)
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(.primary.opacity(0.12))
        }
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .accessibilityElement(children: .contain)
    }
}

private struct ManualBoxInstruction: View {
    let label: String
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "rectangle.dashed")
            Text("Draw a box for ‘\(label)’")
                .font(.callout.weight(.semibold))
            Text("The local engine will use it as an explicit segmentation prompt.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Cancel", action: cancel)
                .controlSize(.small)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(.orange.opacity(0.5))
        }
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
    }
}

private struct MaskCheckerboard: View {
    var body: some View {
        Canvas { context, size in
            let tile: CGFloat = 14
            let rows = Int((size.height / tile).rounded(.up))
            let columns = Int((size.width / tile).rounded(.up))
            for row in 0..<rows {
                for column in 0..<columns where (row + column).isMultiple(of: 2) {
                    context.fill(
                        Path(CGRect(
                            x: CGFloat(column) * tile,
                            y: CGFloat(row) * tile,
                            width: tile,
                            height: tile
                        )),
                        with: .color(.secondary.opacity(0.16))
                    )
                }
            }
        }
        .background(.black.opacity(0.035))
    }
}

private struct MaskOverlay: View {
    let layer: EngineLayer
    let opacity: Double

    var body: some View {
        // Every pixel: the canvas zooms in far enough to judge a mask's edge.
        LocalImage(url: layer.maskURL, maxPixelSize: nil) { mask in
            mask
                .resizable()
                .interpolation(.none)
                .aspectRatio(contentMode: .fill)
                .colorMultiply(color(for: layer.id))
                .opacity(opacity)
        } missing: {
            // A missing local preview must never be replaced with a fabricated
            // mask. The layers panel continues to show its actionable path.
            EmptyView()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func color(for id: String) -> Color {
        let palette: [Color] = [.cyan, .orange, .mint, .pink, .purple, .yellow]
        let index = id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % palette.count }
        return palette[index]
    }
}

private struct ManualBoxOverlay: View {
    let label: String
    let boundingBox: NormalizedRect
    let isPreview: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(
                .orange,
                style: StrokeStyle(lineWidth: isPreview ? 3 : 2, dash: isPreview ? [7, 4] : [5, 3])
            )
            .overlay(alignment: .topLeading) {
                Text(isPreview ? "Manual prompt · \(label)" : "Manual · \(label)")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(.orange.opacity(0.92), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.black)
                    .offset(x: 2, y: -24)
            }
            .accessibilityLabel("Manual box for \(label)")
            .accessibilityValue(
                "\(Int((boundingBox.width * 100).rounded())) percent by \(Int((boundingBox.height * 100).rounded())) percent"
            )
    }
}

private struct CandidateOverlay: View {
    let candidate: DetectionCandidate

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(.cyan, lineWidth: 2)
            .overlay(alignment: .topLeading) {
                Text(candidate.label)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(.cyan.opacity(0.9), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.black)
                    .offset(x: 2, y: -24)
            }
    }
}
