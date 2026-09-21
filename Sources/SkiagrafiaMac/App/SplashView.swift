import AppKit
import SwiftUI

/// What this is, what its name means, and what it will not do.
///
/// Shown once at launch and reachable afterwards from the application menu.
///
/// The key art is the **separation itself**: real layers this pipeline cut out
/// of one photograph, set down again with air between them. Not a decoration
/// made in another program — the program's own output, which is the only
/// honest thing to put on the front of it.
struct SplashView: View {
    /// Dismisses the window. Supplied by whatever presented it.
    var close: () -> Void

    @Environment(\.openURL) private var openURL

    /// **Loaded by URL rather than by asset name.** `Image("name", bundle:)`
    /// against a SwiftPM resource returns an empty image with no error: the
    /// splash renders as a grey rectangle and every layout assertion still
    /// passes. `resource(_:_:)` returns a real `NSImage` or nothing, and
    /// `SplashArtTests` fails if it is nothing.
    static func resource(_ name: String, _ ext: String) -> NSImage? {
        guard
            let url = Bundle.module.url(forResource: "Resources/\(name)", withExtension: ext)
                ?? Bundle.module.url(forResource: name, withExtension: ext)
        else { return nil }
        return NSImage(contentsOf: url)
    }

    static let keyArtImage = resource("SplashKeyArt", "png") ?? NSImage()
    // A PNG, not the PDF it was drawn as: `Image(nsImage:).resizable()` does
    // not reliably draw a PDF-backed NSImage, and the failure is silent --
    // the lockup renders with the type and no mark beside it.
    static let logoImage = resource("TVDLogo", "png") ?? NSImage()

    private static let titleSize: CGFloat = 38
    private static let subtitleSize: CGFloat = 13

    /// Cap height of the title down to the baseline of the subtitle.
    ///
    /// The mark reads as the same object as the words beside it, so it matches
    /// the block the type actually occupies -- not the line box, which hangs
    /// empty space above the capitals and below the last baseline. Measured
    /// from the fonts rather than guessed, so it stays right if either size
    /// changes.
    static let logoHeight: CGFloat = {
        let title = NSFont.systemFont(ofSize: titleSize, weight: .semibold)
        let subtitle = NSFont.systemFont(ofSize: subtitleSize)
        let titleCapInset = title.ascender - title.capHeight
        let titleLine = title.ascender - title.descender
        return (titleLine + subtitle.ascender) - titleCapInset
    }()

    /// How much of the mark's own bounds the drawn artwork fills.
    ///
    /// The PDF carries a margin and a registration mark, so a frame set to
    /// `logoHeight` draws a plate visibly shorter than the type beside it.
    /// What has to match the words is the ink, not the box. Measured from the
    /// artwork, so replacing the logo with one cropped differently corrects
    /// itself instead of drifting.
    static let logoInkFraction: CGFloat = {
        let image = logoImage
        guard image.size.height > 0,
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.height > 0,
              let data = cg.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data)
        else { return 1 }
        let rowBytes = cg.bytesPerRow
        let pixelBytes = cg.bitsPerPixel / 8
        let alphaOffset = pixelBytes - 1
        // The plate, not every mark on the artboard: a row counts only if it
        // is mostly inked, which the solid square is and a ® never is.
        let solidEnough = cg.width * 2 / 5
        var top: Int?
        var bottom: Int?
        for y in 0..<cg.height {
            var inked = 0
            for x in 0..<cg.width where bytes[y * rowBytes + x * pixelBytes + alphaOffset] > 8 {
                inked += 1
            }
            if inked >= solidEnough {
                if top == nil { top = y }
                bottom = y
            }
        }
        guard let top, let bottom, bottom >= top else { return 1 }
        let fraction = CGFloat(bottom - top + 1) / CGFloat(cg.height)
        return fraction > 0.5 ? fraction : 1
    }()

    static var logoFrameHeight: CGFloat { logoHeight / logoInkFraction }

    /// The mark's own proportions, so the frame reserves real width for it.
    /// A height-only frame leaves `scaledToFit` to be given a width by the
    /// parent, and an HStack that proposes zero draws nothing at all.
    static let logoAspect: CGFloat = {
        let size = logoImage.size
        guard size.height > 0 else { return 1 }
        return size.width / size.height
    }()

    /// The studio mark is composited into the key art itself, at 26pt from
    /// the left and 22pt from the bottom, 51pt tall.
    ///
    /// **Drawn into the bitmap rather than laid out beside the type.** Four
    /// attempts to place it as its own view -- baseline alignment, bottom
    /// alignment, a derived frame, a literal frame -- all rendered nothing at
    /// all, silently, while the type beside it laid out correctly. A picture
    /// that is part of the picture cannot fail to appear.
    ///
    /// This view is the click target over it, and nothing else: it is
    /// transparent, and its geometry is the one thing that has to stay in
    /// step with `Scripts/make-keyart.py`.
    static let markInset: CGFloat = 26
    static let markBottom: CGFloat = 22
    static let markHeight: CGFloat = 51
    static let markWidth: CGFloat = 52

    private var studioMarkHitTarget: some View {
        Color.clear
            .contentShape(Rectangle())
            .frame(width: Self.markWidth, height: Self.markHeight)
            .onTapGesture { openStudio() }
            .help("tsevis.com")
            .accessibilityLabel("Tsevis Studio — tsevis.com")
            .accessibilityAddTraits(.isLink)
            .padding(.leading, Self.markInset)
            .padding(.bottom, Self.markBottom)
    }

    private func openStudio() {
        guard let url = URL(string: "https://tsevis.com") else { return }
        openURL(url)
    }

    var body: some View {
        VStack(spacing: 0) {
            keyArt
            about
            Spacer(minLength: 0)
            footer
        }
        .frame(width: 660, height: 560)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// Key art across the top with the lockup in it, rather than an icon
    /// centred above a paragraph. The picture is the product, so it goes first
    /// and at full width; the type sits in it rather than beside it.
    private var keyArt: some View {
        ZStack(alignment: .bottomLeading) {
            Image(nsImage: Self.keyArtImage)
                .resizable()
                .scaledToFill()
                .frame(height: 260)
                .clipped()

            // Bottom-aligned with an explicit size rather than baseline
            // alignment: an Image has no text baseline, and in this stack it
            // was given a zero-width proposal and drawn as nothing at all --
            // silently, with the type still laid out correctly beside it.
            HStack(alignment: .bottom, spacing: 0) {
                // The width the mark occupies in the artwork, plus its gap, so
                // the type sits beside it rather than over it.
                Spacer().frame(width: Self.markInset + Self.markWidth + 13)

                VStack(alignment: .leading, spacing: 0) {
                    Text("Skiagrafia")
                        .font(.system(size: Self.titleSize, weight: .semibold))
                        .tracking(-0.8)
                    Text("Separates a photograph into real, editable layers.")
                        .font(.system(size: Self.subtitleSize))
                        .opacity(0.86)
                }

                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(.trailing, 26)
            .padding(.bottom, 22)
        }
        .frame(height: 260)
        .overlay(alignment: .bottomLeading) { studioMarkHitTarget }
    }

    private var about: some View {
        Text(Self.explanation)
            .font(.system(size: 12.5))
            .lineSpacing(3)
            // Ragged right, not justified: justification in a narrow measure
            // opens rivers, and this paragraph is 66 characters wide.
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            // The same 26pt gutter as the lockup above and the footer below,
            // so all three left edges line up down the window.
            .padding(.horizontal, 26)
            .padding(.top, 20)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                // The mark in the window's own bottom-left corner, on the same
                // 26pt gutter as everything above it. Drawn from the PNG here
                // rather than composited, because this sits on a plain
                // background where a view does lay out -- and it is checked by
                // `theFooterMarkIsTheSameArtworkAsTheLockup`.
                Image(nsImage: Self.logoImage)
                    .resizable()
                    .frame(width: 22, height: 22)
                    .onTapGesture { openStudio() }
                    .help("tsevis.com")
                    .accessibilityLabel("Tsevis Studio — tsevis.com")
                    .accessibilityAddTraits(.isLink)

                Text("Created by Charis Tsevis, with the help of Claude Code.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                link("tsevis.com", "https://tsevis.com")
                Spacer()
                Button("Continue", action: close)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 14)
        }
    }

    private func link(_ label: String, _ address: String) -> some View {
        Button(label) {
            guard let url = URL(string: address) else { return }
            openURL(url)
        }
        .buttonStyle(.link)
        .font(.system(size: 11))
    }

    static let explanation = """
        Skiagrafia — σκιαγραφία — is the Greek for outlining: drawing a thing \
        by its shadow. That is what this does. It reads one local photograph, \
        finds the objects in it, and writes each one out as its own mask, \
        matte and vector outline, so a picture becomes a stack you can edit \
        rather than a single flat image.

        Everything happens on this machine. No image is uploaded, no service \
        is called, and the layers it returns are the ones its own models \
        produced — it will tell you when a check did not run rather than \
        quietly giving you less than you asked for.

        The picture above is its own output: real layers cut from one \
        photograph of a letterpress collage, set down again with air between \
        them.
        """
}
