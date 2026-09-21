import Foundation

/// Containment checks for the local paths a batch reports.
///
/// These are pure functions over URLs with no access to model state, and
/// they decide whether a path recorded in a batch manifest may be shown or
/// opened. That is worth its own named home rather than sitting among the
/// model's own concerns.
enum BatchOutputSafety {
    static func hasAccessibleRecordedOutputs(
        _ outputs: EngineOutputMetadata?,
        within batchRoot: URL
    ) -> Bool {
        guard let outputs,
              isAccessibleLocalDirectory(outputs.outputDirectory, within: batchRoot) else {
            return false
        }
        if let svgURL = outputs.svgURL,
           !isAccessibleLocalFile(svgURL, within: outputs.outputDirectory) {
            return false
        }
        // An outputs record naming no files at all satisfies allSatisfy
        // vacuously, so a job with 12 recorded layers and an empty file list
        // counted as having validated outputs.
        guard outputs.svgURL != nil || !outputs.tiffURLs.isEmpty else {
            return false
        }
        return outputs.tiffURLs.allSatisfy {
            isAccessibleLocalFile($0, within: outputs.outputDirectory)
        }
    }
    static func isAccessibleLocalFile(_ candidate: URL, within directory: URL) -> Bool {
        guard candidate.isFileURL,
              isContained(candidate, in: directory) else {
            return false
        }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }
    static func isAccessibleLocalDirectory(_ candidate: URL, within batchRoot: URL) -> Bool {
        guard candidate.isFileURL,
              isContained(candidate, in: batchRoot) else {
            return false
        }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
    static func isContained(_ candidate: URL, in root: URL) -> Bool {
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        return resolvedCandidate.path.hasPrefix(rootPath)
    }
}
