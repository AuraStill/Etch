import Foundation

enum ScrollCaptureCommitReason: Equatable {
    case settled
    case continuous
    case idleFlush
}

/// Coalesces a 60 FPS ScreenCaptureKit stream into one settled commit at a
/// time. A trackpad commonly moves only 1-3 pixels between stream samples;
/// feeding every one of those samples to the stitcher loses the motion because
/// consecutive frames have too little overlap travel to verify. Committing
/// after the wheel has accumulated a useful distance mirrors Snapzy's frame
/// ring and serial commit lane while leaving Etch's incremental Rust stitcher
/// in charge of the pixels.
enum ScrollCaptureCommitPolicy {
    static let minimumPendingPoints = 8.0
    static let firstContinuousCommitPoints = 42.0
    static let lockedContinuousCommitPoints = 28.0
    static let settleDelay: TimeInterval = 0.05
    static let idleFlushDelay: TimeInterval = 0.28
    static let firstCommitSpacing: TimeInterval = 0.09
    static let lockedCommitSpacing: TimeInterval = 0.06
    static let settledFrameCount = 3

    static func reason(
        pendingPoints: Double,
        idleDuration: TimeInterval,
        hasAcceptedFrame: Bool,
        hasQueuedFrame: Bool,
        commitInFlight: Bool,
        sinceLastCommit: TimeInterval
    ) -> ScrollCaptureCommitReason? {
        guard hasQueuedFrame, !commitInFlight else { return nil }

        let pending = abs(pendingPoints)
        let spacing = hasAcceptedFrame ? lockedCommitSpacing : firstCommitSpacing
        guard sinceLastCommit >= spacing else { return nil }

        if pending > 0.5, idleDuration >= idleFlushDelay {
            return .idleFlush
        }
        if pending >= minimumPendingPoints, idleDuration >= settleDelay {
            return .settled
        }

        let forcedThreshold = hasAcceptedFrame
            ? lockedContinuousCommitPoints
            : firstContinuousCommitPoints
        if pending >= forcedThreshold {
            return .continuous
        }
        return nil
    }

    /// Keyboard paging and accessibility scrolling change the page without
    /// emitting `NSEvent.scrollWheel`. They are still valid captures as long as
    /// the live viewport has changed and then held still long enough to be a
    /// reliable overlap anchor.
    static func motionReason(
        observedMotion: Bool,
        stableFrameCount: Int,
        idleDuration: TimeInterval,
        hasAcceptedFrame: Bool,
        hasQueuedFrame: Bool,
        commitInFlight: Bool,
        sinceLastCommit: TimeInterval
    ) -> ScrollCaptureCommitReason? {
        guard observedMotion,
              stableFrameCount >= settledFrameCount,
              hasQueuedFrame,
              !commitInFlight
        else {
            return nil
        }
        let spacing = hasAcceptedFrame ? lockedCommitSpacing : firstCommitSpacing
        guard sinceLastCommit >= spacing, idleDuration >= settleDelay else {
            return nil
        }
        return .settled
    }
}
