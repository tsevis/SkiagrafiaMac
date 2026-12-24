import SwiftUI

/// A local image file, decoded off the main thread at the size it is shown.
///
/// Until the decode ends nothing is drawn. `missing` appears only once the
/// file has actually proved unreadable.
struct LocalImage<Loaded: View, Missing: View>: View {
    private struct Outcome {
        let request: LocalImageRequest
        let image: CGImage?
    }

    private let request: LocalImageRequest
    private let loaded: (Image) -> Loaded
    private let missing: () -> Missing
    @State private var outcome: Outcome?

    init(
        url: URL,
        maxPixelSize: Int?,
        @ViewBuilder loaded: @escaping (Image) -> Loaded,
        @ViewBuilder missing: @escaping () -> Missing
    ) {
        request = LocalImageRequest(url: url, maxPixelSize: maxPixelSize)
        self.loaded = loaded
        self.missing = missing
    }

    var body: some View {
        // An outcome counts only for the request that produced it, so a reused
        // view never shows the previous file's pixels under a new name.
        let current = outcome.flatMap { $0.request == request ? $0 : nil }
        ZStack {
            if let image = current?.image ?? LocalImageLoader.shared.cachedImage(for: request) {
                loaded(Image(decorative: image, scale: 1))
            } else if current != nil {
                missing()
            } else {
                Color.clear
            }
        }
        .task(id: request) {
            let image = await LocalImageLoader.shared.image(for: request)
            guard !Task.isCancelled else { return }
            outcome = Outcome(request: request, image: image)
        }
    }
}
