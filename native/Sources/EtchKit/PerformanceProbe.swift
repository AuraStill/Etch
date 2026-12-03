import Foundation
import OSLog

/// Opt-in performance marks for repeatable local measurements.
/// The probe is disabled unless ETCH_PERF=1 is present in the environment.
public enum PerformanceProbe {
    private static let log = OSLog(
        subsystem: "com.etch.screenshot",
        category: "performance"
    )
    private static let logger = Logger(
        subsystem: "com.etch.screenshot",
        category: "performance"
    )

    public static let enabled =
        ProcessInfo.processInfo.environment["ETCH_PERF"] == "1"

    public static func mark(_ stage: StaticString) {
        guard enabled else { return }
        let uptime = DispatchTime.now().uptimeNanoseconds
        logger.notice(
            "stage=\(stage, privacy: .public) uptime_ns=\(uptime, privacy: .public)"
        )
        os_signpost(.event, log: log, name: stage)
    }
}
