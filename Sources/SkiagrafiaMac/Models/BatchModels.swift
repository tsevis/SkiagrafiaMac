import Foundation

enum AppWorkspaceMode: String, CaseIterable, Identifiable {
    case singleImage
    case batch

    var id: String { rawValue }

    var title: String {
        switch self {
        case .singleImage:
            "Single Image"
        case .batch:
            "Batch"
        }
    }
}

enum BatchPhase: Equatable {
    case empty
    case ready(imageCount: Int)
    case running(progress: Double?, message: String)
    case cancelled
    /// Reopened from its folder with work still to do. Distinct from
    /// `cancelled`, which claims an event that a never-started batch did not
    /// have, and from `ready`, which invites starting rather than resuming.
    case restored(remaining: Int)
    case completed(message: String)
    case failed(message: String)

    var title: String {
        switch self {
        case .empty:
            "Choose a local image folder to begin"
        case let .ready(imageCount):
            imageCount == 0
                ? "Select one or more local images to continue"
                : String(imageCount) + " selected local image" + (imageCount == 1 ? "" : "s") + " ready"
        case let .running(progress, message):
            if let progress {
                "Processing " + String(Int((progress * 100).rounded())) + "% — " + message
            } else {
                "Processing — " + message
            }
        case .cancelled:
            "Batch cancelled; unfinished images can be resumed"
        case let .restored(remaining):
            String(remaining) + " local image" + (remaining == 1 ? "" : "s")
                + " still to process; resume when ready"
        case let .completed(message), let .failed(message):
            message
        }
    }

    var isWorking: Bool {
        if case .running = self {
            return true
        }
        return false
    }
}

/// A visibly derived estimate: it is calculated only from the elapsed local
/// run time and the number of jobs that have actually reached a terminal job
/// state. It intentionally remains nil before there is enough evidence.
struct BatchLiveMetrics: Equatable {
    let finishedJobs: Int
    let secondsPerJob: TimeInterval
    let estimatedRemainingSeconds: TimeInterval?

    /// - Parameter finishedBeforeRun: how many jobs were already terminal when
    ///   this attempt started. `status.completed`/`failed` are whole-batch
    ///   cumulative counters, so a resume or a retry would otherwise divide
    ///   this attempt's elapsed time by every image an earlier attempt
    ///   finished -- reporting minutes of work as seconds.
    init?(
        status: EngineBatchStatus,
        startedAt: Date,
        now: Date = .now,
        finishedBeforeRun: Int = 0
    ) {
        let finishedJobs = max(0, status.completed + status.failed - finishedBeforeRun)
        let elapsed = now.timeIntervalSince(startedAt)
        guard finishedJobs > 0, elapsed > 0 else {
            return nil
        }

        self.finishedJobs = finishedJobs
        secondsPerJob = elapsed / Double(finishedJobs)
        estimatedRemainingSeconds = status.remaining > 0
            ? secondsPerJob * Double(status.remaining)
            : nil
    }

    var throughputDescription: String {
        let perMinute = 60 / secondsPerJob
        return String(format: "%.1f finished image%@ / min", perMinute, finishedJobs == 1 ? "" : "s")
    }

    var etaDescription: String? {
        guard let estimatedRemainingSeconds else { return nil }
        return "Approx. " + Self.durationDescription(estimatedRemainingSeconds) + " remaining"
    }

    private static func durationDescription(_ interval: TimeInterval) -> String {
        let seconds = max(1, Int(interval.rounded()))
        if seconds < 60 {
            return String(seconds) + "s"
        }
        return String(seconds / 60) + "m " + String(seconds % 60) + "s"
    }
}
