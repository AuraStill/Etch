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

    /// Keyboard, scripted and accessibility scrolling can move many screens
    /// without a single wheel event. Drain a burst before the bounded buffer
    /// compacts, while still waiting for an isolated change to settle.
    static func motionReason(
        observedMotion: Bool,
        bufferedChanges: Int = 0,
        stableFrameCount: Int,
        idleDuration: TimeInterval,
        hasAcceptedFrame: Bool,
        hasQueuedFrame: Bool,
        commitInFlight: Bool,
        sinceLastCommit: TimeInterval
    ) -> ScrollCaptureCommitReason? {
        guard observedMotion, hasQueuedFrame, !commitInFlight else { return nil }
        if bufferedChanges >= 2, sinceLastCommit >= 0.045 { return .continuous }
        guard stableFrameCount >= settledFrameCount else { return nil }
        let spacing = hasAcceptedFrame ? lockedCommitSpacing : firstCommitSpacing
        guard sinceLastCommit >= spacing, idleDuration >= settleDelay else {
            return nil
        }
        return .settled
    }
}
