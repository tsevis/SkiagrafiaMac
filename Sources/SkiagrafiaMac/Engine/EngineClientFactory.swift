import Foundation

enum EngineClientFactory {
    enum HelperSource: Equatable {
        case environmentOverride
        case settingsOverride
        case bundledDevelopment
    }

    struct HelperResolution: Equatable {
        let url: URL?
        let source: HelperSource?
        let unavailableReason: String?
    }

    /// Resolve the helper deterministically. Explicit overrides intentionally
    /// win over the development bundle so a bad override is reported instead
    /// of silently running a different helper than the developer selected.
    /// The environment a helper launch is given.
    ///
    /// Every entry is a development-only per-launch override. None of them
    /// edits `~/.config/skiagrafia/preferences.json`, which belongs to the
    /// Tkinter application; a backend chosen here applies to this launch only.
    static func helperEnvironment(
        environment: [String: String],
        defaults: UserDefaults,
        isBundledDevelopmentHelper: Bool
    ) -> [String: String] {
        var configured: [String: String] = [:]

        // "automatic" is the app's own word for "do not override", not a name
        // the engine knows, so it is never sent.
        let selections: [(key: String, defaultsKey: String)] = [
            ("SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND", "developmentSegmentationBackend"),
            ("SKIAGRAFIA_ENGINE_VLM_BACKEND", "developmentVLMBackend"),
        ]
        for selection in selections {
            let chosen = environment[selection.key] ?? defaults.string(forKey: selection.defaultsKey)
            if let chosen, !chosen.isEmpty, chosen != "automatic" {
                configured[selection.key] = chosen
            }
        }

        let paths: [(key: String, defaultsKey: String)] = [
            ("SKIAGRAFIA_MLX_PYTHON", "mlxPythonPath"),
            ("SKIAGRAFIA_ENGINE_MODELS_DIRECTORY", "modelsDirectory"),
            // Where the local Python core lives. The bundled launcher finds it
            // by walking up for a sibling checkout, which works from
            // `.build/Skiagrafia.app` and cannot work from `/Applications` --
            // there is no sibling there. Passing it explicitly is what makes an
            // installed copy usable, and it stays an override like the rest:
            // unset means "walk up and find it", exactly as before.
            ("SKIAGRAFIA_LEGACY_SOURCE", "legacySourcePath"),
        ]
        for path in paths {
            let value = environment[path.key] ?? defaults.string(forKey: path.defaultsKey)
            if let value, !value.isEmpty {
                configured[path.key] = value
            }
        }

        if isBundledDevelopmentHelper {
            configured["SKIAGRAFIA_BUNDLED_DEVELOPMENT_HELPER"] = "1"
        }
        return configured
    }

    static func resolveHelper(
        environment: [String: String],
        settingsHelperPath: String?,
        bundledHelperURL: URL?
    ) -> HelperResolution {
        let candidates: [(String?, HelperSource, String)] = [
            (environment["SKIAGRAFIA_ENGINE_HELPER"], .environmentOverride, "SKIAGRAFIA_ENGINE_HELPER"),
            (settingsHelperPath, .settingsOverride, "the Settings helper override"),
        ]

        for (rawPath, source, description) in candidates {
            guard let rawPath = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty else {
                continue
            }
            let url = URL(fileURLWithPath: rawPath)
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                return HelperResolution(
                    url: nil,
                    source: source,
                    unavailableReason: "The helper selected by \(description) is not an executable local file: \(url.path)"
                )
            }
            return HelperResolution(url: url, source: source, unavailableReason: nil)
        }

        if let bundledHelperURL,
           FileManager.default.isExecutableFile(atPath: bundledHelperURL.path) {
            return HelperResolution(url: bundledHelperURL, source: .bundledDevelopment, unavailableReason: nil)
        }

        return HelperResolution(
            url: nil,
            source: nil,
            unavailableReason: "The bundled development helper is missing from this app bundle. Rebuild with Scripts/build-app.sh, or configure an explicit local helper override."
        )
    }

    static func make(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard,
        bundledHelperURL: URL? = Bundle.main.url(
            forResource: "run-development-engine",
            withExtension: "sh",
            subdirectory: "Engine"
        )
    ) -> any EngineClient {
        let resolution = resolveHelper(
            environment: environment,
            settingsHelperPath: defaults.string(forKey: "engineHelperPath"),
            bundledHelperURL: bundledHelperURL
        )

        guard let helperURL = resolution.url, let source = resolution.source else {
            return UnavailableEngineClient(reason: resolution.unavailableReason ?? "The local engine helper is unavailable.")
        }

        let configuredEnvironment = helperEnvironment(
            environment: environment,
            defaults: defaults,
            isBundledDevelopmentHelper: source == .bundledDevelopment
        )

        return JSONLinesEngineClient(
            helperURL: helperURL,
            environment: configuredEnvironment
        )
    }
}

struct UnavailableEngineClient: EngineClient {
    let reason: String

    func setupStatus(id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        unavailableStream()
    }

    func templates(id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        unavailableStream()
    }

    func scan(_ request: ScanRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        unavailableStream()
    }

    func process(_ request: ProcessRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        unavailableStream()
    }

    func batchStart(_ request: BatchStartRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        unavailableStream()
    }

    func batchResume(_ request: BatchResumeRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        unavailableStream()
    }

    func batchRetry(_ request: BatchRetryRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error> {
        unavailableStream()
    }

    func cancel(_ requestID: UUID) {}

    private func unavailableStream() -> AsyncThrowingStream<EngineEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: EngineClientError.unavailable(reason))
        }
    }
}
