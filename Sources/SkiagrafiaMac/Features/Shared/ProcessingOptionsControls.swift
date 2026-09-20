import SwiftUI

/// The per-run pipeline settings both workflows offer.
///
/// Only the four that change results most are shown. The other options the
/// protocol carries exist so a saved configuration can round-trip; putting
/// nine controls in front of someone would be surface rather than help.
struct ProcessingOptionsControls: View {
    @Binding var options: EngineProcessingOptions
    let isDisabled: Bool

    var body: some View {
        Picker("Output quality", selection: $options.qualityProfile) {
            Text("From preferences").tag(EngineQualityProfile?.none)
            ForEach(EngineQualityProfile.allCases, id: \.self) { profile in
                Text(profile.title).tag(EngineQualityProfile?.some(profile))
            }
        }
        .pickerStyle(.menu)
        .disabled(isDisabled)

        if let profile = options.qualityProfile {
            Text(profile.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Picker("Semantic effort", selection: $options.interrogationProfile) {
            Text("From preferences").tag(EngineInterrogationProfile?.none)
            ForEach(EngineInterrogationProfile.allCases, id: \.self) { profile in
                Text(profile.title).tag(EngineInterrogationProfile?.some(profile))
            }
        }
        .pickerStyle(.menu)
        .disabled(isDisabled)

        Toggle(
            "Discover child parts",
            isOn: Binding(
                get: { options.discoverParts ?? true },
                set: { options.discoverParts = $0 }
            )
        )
        .disabled(isDisabled)

        Toggle(
            "Preserve fine paths",
            isOn: Binding(
                get: { options.preservePathDetail ?? true },
                set: { options.preservePathDetail = $0 }
            )
        )
        .disabled(isDisabled)

        Text("Anything left on “From preferences” follows the Python application's settings; this app never edits that file.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
