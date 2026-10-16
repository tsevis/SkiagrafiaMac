import SwiftUI

/// The per-run pipeline settings both workflows offer.
///
/// Only the seven that change results most are shown. The other options the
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

        // Pickers rather than toggles, for the same reason the two above are:
        // nil means "use whatever preferences.json says", and a Toggle has no
        // position for that. Rendering nil as `?? true` showed an unset value
        // as a definite ON that may not be what the pipeline does, and once
        // touched there was no way back to unset.
        Picker("Discover child parts", selection: $options.discoverParts) {
            Text("From preferences").tag(Bool?.none)
            Text("On").tag(Bool?.some(true))
            Text("Off").tag(Bool?.some(false))
        }
        .pickerStyle(.menu)
        .disabled(isDisabled)

        Picker("Preserve fine paths", selection: $options.preservePathDetail) {
            Text("From preferences").tag(Bool?.none)
            Text("On").tag(Bool?.some(true))
            Text("Off").tag(Bool?.some(false))
        }
        .pickerStyle(.menu)
        .disabled(isDisabled)

        Picker("Solid masks", selection: $options.solidMasks) {
            Text("From preferences").tag(Bool?.none)
            Text("On").tag(Bool?.some(true))
            Text("Off").tag(Bool?.some(false))
        }
        .pickerStyle(.menu)
        .disabled(isDisabled)

        if options.solidMasks == true {
            Text("Fills small holes and closes narrow notches. Leave off for objects with real holes, such as lettering or wire.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Picker("Verify objects", selection: $options.verifyObjects) {
            Text("From preferences").tag(Bool?.none)
            Text("On").tag(Bool?.some(true))
            Text("Off").tag(Bool?.some(false))
        }
        .pickerStyle(.menu)
        .disabled(isDisabled)

        if options.verifyObjects == true {
            Text("Asks the vision model about each object found, and drops icons or pictures of it. Adds about a second per object.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Picker("Refine edges", selection: $options.refineEdges) {
            Text("From preferences").tag(Bool?.none)
            Text("On").tag(Bool?.some(true))
            Text("Off").tag(Bool?.some(false))
        }
        .pickerStyle(.menu)
        .disabled(isDisabled)

        if options.refineEdges == true {
            Text("Redraws each object's outline with BiRefNet for a closer edge. Slower.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Text("Anything left on “From preferences” follows the Python application's settings; this app never edits that file.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
