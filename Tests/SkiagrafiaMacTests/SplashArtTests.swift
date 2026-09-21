import AppKit
import Testing
@testable import SkiagrafiaMac

/// The splash loads its artwork from the bundle by URL.
///
/// `Image("name", bundle:)` against a SwiftPM resource returns an empty image
/// with no error, so a missing file renders as a blank rectangle and every
/// layout assertion still passes. These fail instead.
struct SplashArtTests {
    @Test func theKeyArtIsInTheBundleAndHasPixels() {
        let art = SplashView.keyArtImage
        #expect(art.size.width > 1_000)
        #expect(art.size.height > 300)
    }

    @Test func theStudioMarkIsInTheBundleAndHasPixels() {
        let logo = SplashView.logoImage
        #expect(logo.size.width > 0)
        #expect(logo.size.height > 0)
    }

    @Test func theMarkIsMeasuredAgainstItsInkNotItsBox() {
        // A margin in the artwork means the drawn plate is shorter than the
        // frame. If this ever reads 1 the lockup has silently gone back to
        // matching the box, and the mark will sit short beside the type.
        #expect(SplashView.logoInkFraction > 0.5)
        #expect(SplashView.logoInkFraction <= 1.0)
        #expect(SplashView.logoFrameHeight >= SplashView.logoHeight)
    }

    @Test func theLockupHeightComesFromTheFontsNotAGuess() {
        // Cap height of the title to the baseline of the subtitle: smaller
        // than the full two-line box, larger than the title alone.
        #expect(SplashView.logoHeight > 38)
        #expect(SplashView.logoHeight < 80)
    }
}

/// The mark must reserve real width, or it draws as nothing.
struct SplashLockupTests {
    @Test func theFixedMarkFrameStillMatchesWhatTheArtworkMeasures() {
        // The frame is literal because a derived one collapsed on the first
        // layout pass. These check the literals have not drifted away from
        // the artwork they were taken from -- if the logo is replaced with one
        // cropped differently, this is what says so.
        #expect(abs(SplashView.markHeight - SplashView.logoFrameHeight) < 3)
        #expect(abs(SplashView.markWidth - SplashView.markHeight * SplashView.logoAspect) < 3)
        #expect(SplashView.logoAspect > 0.5)
        #expect(SplashView.logoAspect < 2.0)
    }
}
