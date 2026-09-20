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

        let selectedBackend = environment["SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND"]
            ?? defaults.string(forKey: "developmentSegmentationBackend")
        let helperEnvironment = selectedBackend.flatMap { backend -> [String: String]? in
            guard !backend.isEmpty, backend != "automatic" else { return nil }
            return ["SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND": backend]
        } ?? [:]

        let mlxPythonPath = environment["SKIAGRAFIA_MLX_PYTHON"]
            ?? defaults.string(forKey: "mlxPythonPath")
        var configuredEnvironment = helperEnvironment
        if let mlxPythonPath, !mlxPythonPath.isEmpty {
            configuredEnvironment["SKIAGRAFIA_MLX_PYTHON"] = mlxPythonPath
        }

        let modelsDirectory = environment["SKIAGRAFIA_ENGINE_MODELS_DIRECTORY"]
            ?? defaults.string(forKey: "modelsDirectory")
        if let modelsDirectory, !modelsDirectory.isEmpty {
            configuredEnvironment["SKIAGRAFIA_ENGINE_MODELS_DIRECTORY"] = modelsDirectory
        }

        if source == .bundledDevelopment {
            configuredEnvironment["SKIAGRAFIA_BUNDLED_DEVELOPMENT_HELPER"] = "1"
        }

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
