import AppKit
import Foundation

enum ScrollCaptureSamplingStrategy: Equatable {
    case screenCaptureKitStream
    case polledSingleFrame
}

struct ScrollCaptureQueuedFrame {
    let image: EtchImage
    let sequence: UInt64
    let receivedAt: Date
}

/// Retains intermediate views while the matcher is busy. A burst of wheel
/// events can cross an entire viewport before the next commit gets CPU time.
struct ScrollFrameBuffer {
    private var samples: [ScrollCaptureQueuedFrame] = []

    var count: Int { samples.count }

    // The producer has already filtered unchanged signatures. Even two
    // consecutive display refreshes can span more than one viewport.
    mutating func observe(_ frame: ScrollCaptureQueuedFrame) {
        let capacity = min(6, 32 * 1024 * 1024 / max(1, frame.image.rgba.count))
        guard capacity > 0 else { return }
        if samples.count >= capacity {
            if capacity == 1 { return }
            samples = samples.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil }
        }
        samples.append(frame)
    }

    mutating func drain(through frame: ScrollCaptureQueuedFrame) -> [ScrollCaptureQueuedFrame] {
        let batch = samples.filter { $0.sequence < frame.sequence } + [frame]
        samples.removeAll(keepingCapacity: true)
        return batch
    }
}

struct ScrollCaptureCompletionStability {
    static let requiredStableSamples = 2

    private var lastSignature: UInt64?
    private var stableSamples = 0

    mutating func observe(signature: UInt64) -> Bool {
        if signature == lastSignature {
            stableSamples += 1
        } else {
            lastSignature = signature
            stableSamples = 0
        }
        return stableSamples >= Self.requiredStableSamples
    }
}

/// 单次滚动长截图会话控制器。
///
/// 线程模型：
/// - 主线程：定时器驱动、自动滚动事件投递、UI 进度与预览回调；
/// - `worker` 串行队列：独占调用 `RustStitcher` 与 `ScrollCaptureVisionAlignment`；
/// - `pipeline.lock` 保护共享帧队列、计数、滚动位移与状态标志，持锁时不触发外部回调。
@MainActor
final class ScrollCaptureSession {
    private enum AutoScrollPhase {
        case idle
        case posting
        case settling
        case waitingForCommit
    }

    nonisolated static let primaryStrategy: ScrollCaptureSamplingStrategy = .screenCaptureKitStream
    nonisolated static let minimumComfortableHeight: CGFloat = 320
    nonisolated static let userStoppedStreamErrorCode: Int32 = -3817
    private static let autoScrollWheelDelta: Int32 = -8
    private static let autoScrollTickInterval: TimeInterval = 0.016
    private static let autoScrollSettleDelay: TimeInterval = 0.36
    private static let autoScrollNoContentLimit = 10
    nonisolated private static let finalFrameCaptureTimeout: TimeInterval = 0.8

    nonisolated static func shouldStartFallback(streamStalled: Bool) -> Bool {
        streamStalled
    }

    nonisolated static func resolvedWarning(
        initial: String?,
        matchedFrames: UInt32,
        resynchronizations: UInt32,
        observedMotionFrames: Int = 0
    ) -> String? {
        if let initial { return initial }
        if matchedFrames == 0 {
            return "未能找到可重叠的滚动帧，已保留可用画面。请以适中速度连续滚动后重试。"
        }
        if resynchronizations > 0 {
            return "滚动距离过大，已保留最后能连续拼接的画面。末尾内容可能缺失。"
        }
        return nil
    }

    nonisolated static func shouldCaptureFinalFrame(
        matchedFrames: Int,
        streamFrames: Int,
        fallbackFrames: Int,
        commitInFlight: Bool,
        hasQueuedFrame: Bool
    ) -> Bool {
        matchedFrames > 0 || streamFrames > 0 || fallbackFrames > 0 ||
            commitInFlight || hasQueuedFrame
    }

    nonisolated static func unresolvedMotionWarning(
        scrollEvents: Int,
        observedMotionFrames: Int
    ) -> String {
        if scrollEvents > 0 || observedMotionFrames > 0 {
            return "检测到页面变化，但未找到足够稳定的重叠区域。请扩大选区高度，或使用自动滚动后重试。"
        }
        return "未检测到内容滚动，已保留当前画面"
    }

    private let initial: EtchImage
    private let globalRect: CGRect
    private let previousPID: pid_t?
    private let targetWindowID: UInt32?
    private let progress: (Int, Int) -> Void
    private let activity: () -> Void
    private let preview: (EtchImage, UInt32) -> Void
    private let autoScrollChanged: (Bool) -> Void
    private let onNotice: (String, Bool) -> Void
    private let ready: () -> Void
    private let finishing: () -> Void
    private let completion: (Result<CaptureOutput, Error>) -> Void
    private let worker = DispatchQueue(label: "com.etch.scroll.worker")
    private let pipeline = Pipeline()

    private var stream: NativeScrollStream?
    private var timer: Timer?
    private var streamStarting = false
    private var nextStreamAttempt = Date.distantPast
    private var lastScrollAt: Date?
    private var startedAt = Date()
    private var lastProbeAt = Date.distantPast
    private var probeBaseline: UInt64?
    private var probeInFlight = false
    private let debugFramesEnabled = ProcessInfo.processInfo.environment["ETCH_SCROLL_DEBUG"] == "1"
    private var lastCommittedFrameSequence: UInt64 = 0
    private var lastSubmittedSignature: UInt64?
    private var commitInFlight = false
    private var lastCommitAt = Date.distantPast
    private var samplingReady = false
    private var fallbackTimer: Timer?
    private var fallbackCaptureInFlight = false
    private var scrollDistanceBaseline: Double = 0
    private var pendingExpectedDeltaPixels: Int32 = 0
    private var pendingScrollPoints: Double = 0
    private var lockedScrollDirection: Int?
    private var directionReversed = false
    private var warnedAboutUnmatchedScroll = false
    private var reportedScrollActivity = false
    private var reportedAcceptedFrames = -1
    private var reportedFallbackFrames = -1
    private var reportedSamplingFailure = false
    private var autoScrolling = false
    private var autoScrollPhase: AutoScrollPhase = .idle
    private var autoScrollTimer: Timer?
    private var autoScrollWorkItem: DispatchWorkItem?
    private var autoScrollCommitBaseline = 0
    private var autoScrollNoContentCount = 0
    private var autoScrollSettleDeadline = Date.distantPast
    private var autoScrollStepStartedAt = Date.distantPast
    private var autoScrollPausedOutsideSelection = false
    private var autoScrollHasPositionedPointer = false

    private var autoTicksRemaining = 0
    private var selfTestTicksRemaining = 0

    // Only this mailbox crosses the main actor / sample queue / worker
    // boundary. UI callbacks, timers and scheduling decisions remain isolated.
    // The worker alone accesses the stitcher and last committed image after
    // initialization. Frame handoff and counters use lock. Diagnostic fields
    // are read after finish seals the session and stops its timers.
    private final class Pipeline: @unchecked Sendable {
        let lock = NSLock()
        var stitcher: RustStitcher?
        var matchedFrames = 0
        var lastScrollCount: UInt64 = 0
        var finished = false
        var pendingFrames = 0
        var framesReceived = 0
        var normalizedFrames = 0
        var lastFrameReceivedAt: Date?
        var lastStreamFrameAt: Date?
        var latestFrameSequence: UInt64 = 0
        var latestQueuedFrame: ScrollCaptureQueuedFrame?
        var frameBuffer = ScrollFrameBuffer()
        var automaticStepsPosted = 0
        var lastCommittedFrame: EtchImage?
        var debugFirstCommitFrame: EtchImage?
        var debugLastCommitFrame: EtchImage?
        var lastFrameSignature: UInt64?
        var observedFrameMotion = false
        var stableFrameCount = 0
        var motionFramesObserved = 0
        var streamStartAttempts = 0
        var streamStartFailures = 0
        var streamStartError: String?
        var fallbackFramesCaptured = 0
        var fallbackCaptureAttempts = 0
        var matchedEvents: [String] = []
        var outputLimitReached = false
        var lastPreviewAt = Date.distantPast
    }

    init(
        initial: EtchImage,
        globalRect: CGRect,
        previousPID: pid_t?,
        targetWindowID: UInt32?,
        progress: @escaping (Int, Int) -> Void,
        activity: @escaping () -> Void,
        preview: @escaping (EtchImage, UInt32) -> Void,
        autoScrollChanged: @escaping (Bool) -> Void,
        notice: @escaping (String, Bool) -> Void,
        ready: @escaping () -> Void,
        finishing: @escaping () -> Void = {},
        completion: @escaping (Result<CaptureOutput, Error>) -> Void
    ) throws {
        self.initial = initial
        self.globalRect = globalRect
        self.previousPID = previousPID
        self.targetWindowID = targetWindowID
        self.progress = progress
        self.activity = activity
        self.preview = preview
        self.autoScrollChanged = autoScrollChanged
        self.onNotice = notice
        self.ready = ready
        self.finishing = finishing
        self.completion = completion
        let stitcher = try RustStitcher(image: initial)
        pipeline.stitcher = stitcher
        pipeline.outputLimitReached = stitcher.reachedOutputLimit
        pipeline.lastCommittedFrame = initial
        pipeline.lastFrameSignature = NativeImage.signature(of: initial)
    }

    // Scheduled and fired exclusively on the main run loop. Keep the
    // countdown and the session on that actor, including timer invalidation.
    @discardableResult
    private func repeatingTimer(
        withTimeInterval interval: TimeInterval,
        tick: @escaping @MainActor @Sendable (ScrollCaptureSession) -> Bool
    ) -> Timer {
        Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] timer in
            let keepRunning = MainActor.assumeIsolated {
                guard let self, !self.pipeline.finished else { return false }
                return tick(self)
            }
            if !keepRunning { timer.invalidate() }
        }
    }

    private func notice(_ message: String, warning: Bool = false) {
        onNotice(message, warning)
    }

    func start() {
        _ = NativeImage.startScrollMonitor(within: globalRect)
        NativeImage.resetScrollMonitor()
        pipeline.lastScrollCount = NativeImage.scrollEventCount()
        scrollDistanceBaseline = NativeImage.scrollDistancePoints()
        // Keep the frozen overlay interactive while ScreenCaptureKit starts.
        // Removing it only after the stream is ready prevents an immediate
        // wheel gesture from scrolling content that is not being sampled yet.
        startStream()
    }

    private func markSamplingReady(useFallback: Bool) {
        guard !pipeline.finished, !samplingReady else { return }
        samplingReady = true
        if useFallback {
            startFallbackSampler()
        }
        ready()
        preview(initial, initial.height)
        if globalRect.height < Self.minimumComfortableHeight {
            notice("选区较短；请使用自动滚动或保持缓慢连续滚动")
        }
        waitForTargetApplication(previousPID, attemptsRemaining: 10)
    }

    private func waitForTargetApplication(_ pid: pid_t?, attemptsRemaining: Int) {
        guard !pipeline.finished else { return }
        let active = pid.flatMap {
            NSRunningApplication(processIdentifier: $0)?.isActive
        } ?? true
        if active {
            beginSampling()
            return
        }
        if attemptsRemaining == 0 {
            // Menu-bar capture can be invoked while a settings window or
            // another panel is frontmost. Without activating the selected
            // window, wheel events and Auto Scroll would drive that unrelated
            // app while the screenshot stream stays on the target window.
            if let pid,
               let application = NSRunningApplication(processIdentifier: pid) {
                application.activate(options: [.activateIgnoringOtherApps])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.beginSampling()
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.waitForTargetApplication(pid, attemptsRemaining: attemptsRemaining - 1)
        }
    }

    private func beginSampling() {
        guard !pipeline.finished else { return }
        startedAt = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.pipeline.finished else { return }
            self.pipeline.lock.lock()
            let hasStreamFrames = self.pipeline.framesReceived > 0
            self.pipeline.lock.unlock()
            if !hasStreamFrames {
                self.startFallbackSampler()
            }
        }

        timer = repeatingTimer(withTimeInterval: 0.05) { session in
            session.checkStop()
            return true
        }

        if ProcessInfo.processInfo.environment["ETCH_SCROLL_SELFTEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.runScrollSelfTest()
            }
        }
    }

    private func runScrollSelfTest() {
        guard !pipeline.finished else { return }
        let point = CGPoint(x: globalRect.midX, y: globalRect.midY)
        if let source = CGEventSource(stateID: .combinedSessionState) {
            CGWarpMouseCursorPosition(point)
            CGEvent(
                mouseEventSource: source,
                mouseType: .leftMouseDown,
                mouseCursorPosition: point,
                mouseButton: .left
            )?.post(tap: .cgSessionEventTap)
            CGEvent(
                mouseEventSource: source,
                mouseType: .leftMouseUp,
                mouseCursorPosition: point,
                mouseButton: .left
            )?.post(tap: .cgSessionEventTap)
        }
        selfTestTicksRemaining = 48
        repeatingTimer(withTimeInterval: 0.018) { session in
            session.postScrollSelfTestTick(at: point)
            session.selfTestTicksRemaining -= 1
            return session.selfTestTicksRemaining > 0
        }
    }

    private func postScrollSelfTestTick(at point: CGPoint) {
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let event = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 1,
                wheel1: 8,
                wheel2: 0,
                wheel3: 0
              )
        else { return }
        source.localEventsSuppressionInterval = 0
        event.location = point
        event.post(tap: .cgSessionEventTap)
    }

    private func startStream() {
        guard !pipeline.finished, stream == nil, !streamStarting, Date() >= nextStreamAttempt else { return }
        streamStarting = true
        nextStreamAttempt = Date().addingTimeInterval(1.5)
        pipeline.lock.lock()
        pipeline.streamStartAttempts += 1
        let attempt = pipeline.streamStartAttempts
        pipeline.lock.unlock()
        let rect = globalRect
        let windowID = targetWindowID ?? 0
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try NativeScrollStream(
                    windowID: windowID,
                    rect: rect,
                    fps: 60
                ) { [weak self] pixels, length, width, height in
                    guard let self else {
                        free(pixels)
                        return
                    }
                    self.receiveStreamFrame(
                        pixels: pixels,
                        length: length,
                        width: width,
                        height: height
                    )
                } onStopped: { [weak self] errorCode, message in
                    guard let self, self.pipeline.streamStartAttempts == attempt else { return }
                    self.handleStreamStopped(errorCode: errorCode, message: message)
                }
            }
            DispatchQueue.main.async { [weak self] in
                // A stop delegate may arrive before the start completion.
                guard let self, !self.pipeline.finished, self.streamStarting,
                      self.pipeline.streamStartAttempts == attempt else { return }
                self.streamStarting = false
                switch result {
                case .success(let stream):
                    self.pipeline.lock.lock()
                    self.pipeline.streamStartError = nil
                    self.pipeline.lock.unlock()
                    self.stream = stream
                    self.markSamplingReady(useFallback: false)
                case .failure(let error):
                    self.pipeline.lock.lock()
                    self.pipeline.streamStartFailures += 1
                    self.pipeline.streamStartError = error.localizedDescription
                    self.pipeline.lock.unlock()
                    // Signature probing and bounded single-frame capture remain
                    // available when a display or permission race prevents a
                    // stream from starting.
                    self.markSamplingReady(useFallback: true)
                    if !self.pipeline.finished {
                        self.notice("连续采集暂不可用，正在尝试兼容采集。")
                    }
                }
            }
        }
    }

    nonisolated private func receiveStreamFrame(
        pixels: UnsafeMutablePointer<UInt8>,
        length: Int,
        width: UInt32,
        height: UInt32
    ) {
        let data = Data(
            bytesNoCopy: pixels,
            count: length,
            deallocator: .free
        )
        guard let image = RustStitcher.makeImage(
            data: data,
            width: width,
            height: height
        ) else {
            return
        }
        queueFrame(image, fromFallback: false)
    }

    nonisolated func queueFrame(_ image: EtchImage, fromFallback: Bool) {
        let needsNormalization =
            image.width != initial.width || image.height != initial.height
        let image = NativeImage.resized(
            image,
            width: self.initial.width,
            height: self.initial.height
        ) ?? image
        if image.width != self.initial.width ||
            image.height != self.initial.height {
            return
        }
        let signature = NativeImage.signature(of: image)
        pipeline.lock.lock()
        let now = Date()
        guard !pipeline.finished, !fromFallback || pipeline.lastStreamFrameAt.map({ now.timeIntervalSince($0) >= 0.45 }) != false else {
            pipeline.lock.unlock()
            return
        }
        if !fromFallback { pipeline.lastStreamFrameAt = now }
        let changed = signature != pipeline.lastFrameSignature
        if let lastFrameSignature = pipeline.lastFrameSignature {
            if signature == lastFrameSignature {
                pipeline.stableFrameCount += 1
            } else {
                pipeline.observedFrameMotion = true
                pipeline.stableFrameCount = 0
                pipeline.motionFramesObserved += 1
            }
        }
        pipeline.lastFrameSignature = signature
        pipeline.latestFrameSequence &+= 1
        let frame = ScrollCaptureQueuedFrame(
            image: image,
            sequence: pipeline.latestFrameSequence,
            receivedAt: Date()
        )
        if changed { pipeline.frameBuffer.observe(frame) }
        pipeline.latestQueuedFrame = frame
        pipeline.lastFrameReceivedAt = frame.receivedAt
        pipeline.framesReceived += fromFallback ? 0 : 1
        if needsNormalization {
            pipeline.normalizedFrames += 1
        }
        if fromFallback {
            pipeline.fallbackFramesCaptured += 1
        }
        pipeline.pendingFrames = 1
        pipeline.lock.unlock()
    }

    private func commitQueuedFrameIfReady(now: Date) {
        pipeline.lock.lock()
        guard !pipeline.finished,
              let frame = pipeline.latestQueuedFrame,
              frame.sequence > lastCommittedFrameSequence
        else {
            pipeline.pendingFrames = commitInFlight ? 1 : 0
            pipeline.lock.unlock()
            return
        }
        // ScreenCaptureKit can stop emitting samples while the page is still.
        let settled = pipeline.stableFrameCount >= 2 || now.timeIntervalSince(frame.receivedAt) >= 0.10
        if autoScrolling {
            guard autoScrollPhase == .settling,
                  now >= autoScrollSettleDeadline,
                  settled,
                  frame.receivedAt >= autoScrollStepStartedAt
            else {
                pipeline.lock.unlock()
                return
            }
        }
        let idleDuration = lastScrollAt.map { now.timeIntervalSince($0) }
            ?? .greatestFiniteMagnitude
        let wheelReason = ScrollCaptureCommitPolicy.reason(
            pendingPoints: pendingScrollPoints,
            idleDuration: idleDuration,
            hasAcceptedFrame: pipeline.matchedFrames > 0,
            hasQueuedFrame: true,
            commitInFlight: commitInFlight,
            sinceLastCommit: now.timeIntervalSince(lastCommitAt)
        )
        let motionReason = ScrollCaptureCommitPolicy.motionReason(
            observedMotion: pipeline.observedFrameMotion,
            bufferedChanges: pipeline.frameBuffer.count,
            stableFrameCount: settled ? max(pipeline.stableFrameCount, ScrollCaptureCommitPolicy.settledFrameCount) : pipeline.stableFrameCount,
            idleDuration: idleDuration,
            hasAcceptedFrame: pipeline.matchedFrames > 0,
            hasQueuedFrame: true,
            commitInFlight: commitInFlight,
            sinceLastCommit: now.timeIntervalSince(lastCommitAt)
        )
        guard !commitInFlight, autoScrolling || wheelReason != nil || motionReason != nil else {
            pipeline.lock.unlock()
            return
        }

        if pipeline.lastFrameSignature == lastSubmittedSignature, !autoScrolling, !pipeline.observedFrameMotion {
            lastCommittedFrameSequence = frame.sequence
            pipeline.lock.unlock()
            return
        }
        let viewportChanged = lastSubmittedSignature != pipeline.lastFrameSignature && pipeline.observedFrameMotion
        let batch = pipeline.frameBuffer.drain(through: frame)
        lastSubmittedSignature = pipeline.lastFrameSignature
        let expected = directionReversed
            ? 0
            : pendingExpectedDeltaPixels
        pendingExpectedDeltaPixels = 0
        pendingScrollPoints = 0
        pipeline.observedFrameMotion = false
        pipeline.stableFrameCount = 0
        lastCommittedFrameSequence = frame.sequence
        commitInFlight = true
        lastCommitAt = now
        if autoScrolling {
            autoScrollPhase = .waitingForCommit
            autoScrollCommitBaseline = pipeline.matchedFrames
        }
        if debugFramesEnabled {
            if pipeline.debugFirstCommitFrame == nil { pipeline.debugFirstCommitFrame = frame.image }
            pipeline.debugLastCommitFrame = frame.image
        }
        pipeline.lock.unlock()

        worker.async { [weak self] in
            guard let self else { return }
            guard let stitcher = self.pipeline.stitcher else {
                DispatchQueue.main.async { [weak self] in
                    self?.finishQueuedCommit()
                }
                return
            }
            do {
                var verified = false
                var lostOverlap = false
                // The wheel prior describes the whole interval, not each sample.
                // Use it only when the interval contains a single viewport.
                let delta = batch.count == 1 ? expected : 0
                try stitcher.setExpectedDelta(delta)
                for sample in batch {
                    let result = try self.appendFrameWithRecovery(
                        sample.image, to: stitcher,
                        expected: delta == 0 ? nil : abs(Int(delta))
                    )
                    verified = verified || result == .pending || result == .appended
                    lostOverlap = lostOverlap || result == .lostOverlap
                }
                let pause = lostOverlap || (viewportChanged && !verified)
                DispatchQueue.main.async { [weak self] in
                    self?.finishQueuedCommit(pauseForOverlap: pause)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.finish(.failure(error))
                }
            }
        }
    }

    @discardableResult
    nonisolated private func appendFrameWithRecovery(
        _ frame: EtchImage,
        to stitcher: RustStitcher,
        expected: Int?
    ) throws -> RustStitcher.FrameMatch {
        defer {
            if stitcher.reachedOutputLimit {
                pipeline.lock.lock()
                pipeline.outputLimitReached = true
                pipeline.lock.unlock()
            }
        }
        // A stationary fallback source can repeatedly send the very same
        // viewport. Avoid the FFI copy and three Vision registrations.
        if pipeline.lastCommittedFrame?.rgba == frame.rgba { return .unchanged }
        switch try stitcher.matchFrame(frame) {
        case .appended:
            recordMatchedFrame(stitcher, committedFrame: frame)
            return .appended
        case .lostOverlap:
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.pipeline.finished else { return }
                self.notice("滚动距离过大，请向上滚回预览末尾，再慢慢向下滚动。", warning: true)
            }
            return .lostOverlap
        case .pending:
            // The next frame or Done commits this verified overlap.
            return .pending
        case .unchanged:
            break
        }
        guard !stitcher.reachedOutputLimit, let previous = pipeline.lastCommittedFrame,
              let visionDelta = ScrollCaptureVisionAlignment.verticalDelta(
                  previous: previous.cgImage,
                  current: frame.cgImage,
                  expected: expected
              ) else { return .unchanged }
        if try stitcher.appendWithDelta(frame, delta: visionDelta) {
            recordMatchedFrame(
                stitcher,
                committedFrame: frame,
                visionDelta: visionDelta
            )
            return .appended
        }
        // An unverified Vision proposal must not replace the last trusted viewport.
        return .unchanged
    }

    private func finishQueuedCommit(pauseForOverlap: Bool = false) {
        pipeline.lock.lock()
        commitInFlight = false
        pipeline.pendingFrames = pipeline.latestQueuedFrame == nil ? 0 : 1
        let automaticStepAdvanced = autoScrolling &&
            autoScrollPhase == .waitingForCommit &&
            pipeline.matchedFrames > autoScrollCommitBaseline
        pipeline.lock.unlock()
        if autoScrolling, autoScrollPhase == .waitingForCommit {
            if pauseForOverlap {
                stopAutoScrolling(notify: true)
                notice("自动滚动已暂停：无法确认两屏的重叠。请向上滚回预览末尾，再缓慢向下滚动。", warning: true)
            } else {
                finishAutoScrollStep(advanced: automaticStepAdvanced)
            }
        }
    }

    private func checkStop() {
        guard !pipeline.finished else { return }
        let now = Date()
        let scrollCount = NativeImage.scrollEventCount()
        let scrollDistance = NativeImage.scrollDistancePoints()
        let scale = max(1, Double(initial.width) / max(1, globalRect.width))
        pipeline.lock.lock()
        if scrollCount != pipeline.lastScrollCount {
            pipeline.lastScrollCount = scrollCount
            lastScrollAt = now
        }
        let distanceDelta = scrollDistance - scrollDistanceBaseline
        scrollDistanceBaseline = scrollDistance
        var reversedNotice = false
        if abs(distanceDelta) >= 0.5 {
            let expected = Int32(
                (distanceDelta * scale)
                    .rounded()
                    .clamped(to: -4_096 ... 4_096)
            )
            let direction = expected < 0 ? -1 : 1
            if let lockedScrollDirection, lockedScrollDirection != direction {
                directionReversed = true
                pendingExpectedDeltaPixels = 0
                pendingScrollPoints = 0
                reversedNotice = true
            } else {
                lockedScrollDirection = direction
                directionReversed = false
                pendingExpectedDeltaPixels = Int32(
                    (Int(pendingExpectedDeltaPixels) + Int(expected))
                        .clamped(to: -4_096 ... 4_096)
                )
                pendingScrollPoints += distanceDelta
            }
            lastScrollAt = now
            warnedAboutUnmatchedScroll = false
        }
        let matched = pipeline.matchedFrames
        let scrollDate = lastScrollAt
        let streamFrames = pipeline.framesReceived
        let frameDate = pipeline.lastStreamFrameAt
        let fallbackFrames = pipeline.fallbackFramesCaptured
        let observedMotion = pipeline.motionFramesObserved
        let hitLimit = pipeline.outputLimitReached
        pipeline.lock.unlock()
        if reversedNotice {
            notice("检测到反向滚动，请保持同一方向；当前画面会继续保留")
        }
        if matched != reportedAcceptedFrames ||
            fallbackFrames != reportedFallbackFrames {
            reportedAcceptedFrames = matched
            reportedFallbackFrames = fallbackFrames
            progress(matched, fallbackFrames)
        }
        if matched == 0, !reportedScrollActivity,
           scrollCount > 0 || observedMotion > 0 {
            reportedScrollActivity = true
            activity()
        }
        commitQueuedFrameIfReady(now: now)
        if autoScrolling {
            evaluateAutoScrollAfterSettle(now: now)
        }

        if stream == nil, !streamStarting, scrollDate != nil {
            startStream()
        } else if stream == nil,
                  scrollDate == nil,
                  !probeInFlight,
                  now.timeIntervalSince(startedAt) >= 0.18,
                  now.timeIntervalSince(lastProbeAt) >= 0.75 {
            probeForMotion()
        }

        let recentlyScrolled = scrollDate.map { now.timeIntervalSince($0) < 1 } ?? false
        let streamStalled = frameDate.map { recentlyScrolled && now.timeIntervalSince($0) >= 0.45 } ?? true
        // Matching latency is not capture failure. Starting the 30 FPS
        // WindowServer fallback while a healthy 60 FPS stream is still feeding
        // the matcher interleaves two different capture pipelines and destroys
        // the consecutive-frame continuity required by confirmation.
        if Self.shouldStartFallback(streamStalled: streamStalled),
           fallbackTimer == nil {
            startFallbackSampler()
        } else if stream != nil, streamFrames > 0, let frameDate,
                  !recentlyScrolled || now.timeIntervalSince(frameDate) < 0.12 {
            stopFallbackSampler()
        }

        if hitLimit {
            finishing()
            finish(.success(CaptureOutput(
                image: initial,
                warning: "长截图达到容量上限，已保留当前结果。"
            )), captureFinal: false)
        } else if streamFrames == 0, fallbackFrames == 0,
                  pipeline.fallbackCaptureAttempts >= 3, !reportedSamplingFailure {
            reportedSamplingFailure = true
            notice("暂时无法采集目标窗口。点按完成可保留首帧。", warning: true)
        } else if matched == 0,
                  let scrollDate,
                  now.timeIntervalSince(startedAt) >= 3,
                  now.timeIntervalSince(scrollDate) >= 0.8,
                  !warnedAboutUnmatchedScroll {
            warnedAboutUnmatchedScroll = true
            notice("尚未找到可靠重叠。请缩小滚动幅度，或完成并保留当前画面。")
        }
    }

    private func probeForMotion() {
        guard !pipeline.finished, stream == nil, !probeInFlight else { return }
        probeInFlight = true
        lastProbeAt = Date()
        let rect = globalRect
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let signature = try? NativeImage.captureSignature(rect: rect)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard !self.pipeline.finished, self.stream == nil, let signature else {
                    self.probeInFlight = false
                    return
                }
                self.probeInFlight = false
                guard let baseline = self.probeBaseline else {
                    self.probeBaseline = signature
                    return
                }
                guard signature != baseline else { return }
                self.startStream()
            }
        }
    }

    private func startFallbackSampler() {
        guard !pipeline.finished, fallbackTimer == nil else { return }
        if stream != nil {
            pipeline.lock.lock()
            let lastFrame = pipeline.lastFrameReceivedAt
            pipeline.lock.unlock()
            if let lastFrame,
               Date().timeIntervalSince(lastFrame) < 0.2 {
                return
            }
        }
        fallbackTimer = repeatingTimer(withTimeInterval: 1.0 / 30.0) { session in
            session.captureFallbackFrame()
            return true
        }
        captureFallbackFrame()
    }

    private func stopFallbackSampler() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
    }

    private func captureFallbackFrame() {
        guard !pipeline.finished, !fallbackCaptureInFlight else { return }
        fallbackCaptureInFlight = true
        pipeline.fallbackCaptureAttempts += 1
        let rect = globalRect
        let windowID = targetWindowID
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var image: EtchImage?
            if let windowID {
                image = try? NativeImage.captureWindow(windowID, rect: rect)
            } else if #available(macOS 15.2, *) {
                image = try? NativeImage.capture(rect: rect)
            } else {
                image = try? NativeImage.captureExcludingOwnWindows(rect: rect)
            }
            guard let self else { return }
            if let image {
                self.queueFrame(image, fromFallback: true)
            }
            DispatchQueue.main.async {
                self.fallbackCaptureInFlight = false
            }
        }
    }

    nonisolated private func recordMatchedFrame(
        _ stitcher: RustStitcher,
        committedFrame: EtchImage,
        visionDelta: Int? = nil
    ) {
        let match = stitcher.lastMatch
        let committedCount = Int(stitcher.matchedFrameCount)
        pipeline.lock.lock()
        pipeline.matchedFrames = committedCount
        pipeline.lastCommittedFrame = committedFrame
        if let match {
            pipeline.matchedEvents.append(String(
                format: "delta=%u score=%.4f vision=%@",
                match.delta,
                match.score,
                visionDelta.map(String.init) ?? "none"
            ))
            if pipeline.matchedEvents.count > 40 {
                pipeline.matchedEvents.removeFirst(pipeline.matchedEvents.count - 40)
            }
        }
        pipeline.lock.unlock()
        publishPreviewIfNeeded(stitcher)
    }

    nonisolated private func publishPreviewIfNeeded(_ stitcher: RustStitcher) {
        let now = Date()
        pipeline.lock.lock()
        guard now.timeIntervalSince(pipeline.lastPreviewAt) >= 0.12 else {
            pipeline.lock.unlock()
            return
        }
        pipeline.lastPreviewAt = now
        pipeline.lock.unlock()
        guard let image = try? stitcher.preview(maxWidth: 440, maxHeight: 720) else {
            return
        }
        let outputHeight = stitcher.outputHeight
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.pipeline.finished else { return }
            self.preview(image, outputHeight)
        }
    }

    func cancel() {
        stopAutoScrolling(notify: false)
        pipeline.lock.lock()
        if pipeline.finished {
            pipeline.lock.unlock()
            return
        }
        pipeline.finished = true
        pipeline.latestQueuedFrame = nil
        pipeline.frameBuffer = ScrollFrameBuffer()
        pipeline.lock.unlock()
        timer?.invalidate()
        timer = nil
        stopFallbackSampler()
        stream = nil
        NativeImage.stopScrollMonitor()
    }

    nonisolated static func autoScrollStepPoints(regionHeight: CGFloat) -> CGFloat {
        let height = max(1, regionHeight)
        let standard = min(120, max(16, height * 0.12))
        return min(standard, max(1, height * 0.35))
    }

    func toggleAutoScroll() {
        guard !pipeline.finished else { return }
        if autoScrolling {
            stopAutoScrolling(notify: true)
            notice("自动滚动已暂停，可继续手动滚动")
            return
        }
        pipeline.lock.lock()
        let hasCapturedFrame = pipeline.framesReceived > 0 || pipeline.fallbackFramesCaptured > 0
        pipeline.lock.unlock()
        guard hasCapturedFrame else {
            notice("正在等待首帧，请稍后再试")
            return
        }
        guard requestAccessibilityForAutoScroll() else { return }
        autoScrolling = true
        autoScrollNoContentCount = 0
        autoScrollPhase = .idle
        autoScrollHasPositionedPointer = false
        autoScrollChanged(true)
        notice("自动滚动已开启；移动鼠标离开选区可暂停")
        runAutoScrollStep()
    }

    func handleStreamStopped(errorCode: Int32, message: String?) {
        guard !pipeline.finished else { return }
        pipeline.lock.lock()
        pipeline.streamStartError = message ?? "SCStream stopped (\(errorCode))"
        pipeline.lastStreamFrameAt = nil
        pipeline.lock.unlock()
        let stoppedDuringStartup = streamStarting
        streamStarting = false
        stream = nil
        if errorCode == Self.userStoppedStreamErrorCode {
            finishFromUser(captureFinal: false)
            return
        }
        if stoppedDuringStartup && !samplingReady {
            markSamplingReady(useFallback: true)
        } else if samplingReady {
            startFallbackSampler()
        }
        notice("连续采集已中断，已切换兼容采集；点按完成可保留当前画面", warning: true)
    }

    func finishFromUser(captureFinal: Bool = true) {
        guard !pipeline.finished else { return }
        finishing()
        stopAutoScrolling(notify: false)
        pipeline.lock.lock()
        let hasAcceptedFrame = Self.shouldCaptureFinalFrame(
            matchedFrames: pipeline.matchedFrames,
            streamFrames: pipeline.framesReceived,
            fallbackFrames: pipeline.fallbackFramesCaptured,
            commitInFlight: commitInFlight,
            hasQueuedFrame: pipeline.latestQueuedFrame != nil
        )
        let scrollEvents = Int(pipeline.lastScrollCount)
        let motionFrames = pipeline.motionFramesObserved
        pipeline.lock.unlock()
        if hasAcceptedFrame {
            notice("正在等待页面停止并整理长图…")
            finish(.success(CaptureOutput(image: initial, warning: nil)), captureFinal: captureFinal)
        } else {
            finish(.success(CaptureOutput(
                image: initial,
                warning: Self.unresolvedMotionWarning(
                    scrollEvents: scrollEvents,
                    observedMotionFrames: motionFrames
                )
            )), captureFinal: false)
        }
    }

    private func requestAccessibilityForAutoScroll() -> Bool {
        if NativeImage.requestScrollAccessibility() { return true }
        notice("自动滚动需要“辅助功能”权限，请在系统设置中允许 Etch")
        return false
    }

    private func runAutoScrollStep() {
        guard autoScrolling, !pipeline.finished, autoScrollPhase == .idle else { return }
        if !autoScrollHasPositionedPointer {
            autoScrollHasPositionedPointer = true
            NativeImage.moveCursor(to: CGPoint(
                x: globalRect.midX,
                y: globalRect.midY
            ))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                self?.runAutoScrollStep()
            }
            return
        }
        guard pointerIsInsideAutoScrollRegion() else {
            if !autoScrollPausedOutsideSelection {
                autoScrollPausedOutsideSelection = true
                notice("自动滚动已暂停；将鼠标移回选区内继续")
            }
            autoScrollPhase = .settling
            autoScrollSettleDeadline = Date().addingTimeInterval(0.15)
            return
        }
        autoScrollPausedOutsideSelection = false

        let point = CGPoint(x: globalRect.midX, y: globalRect.midY)
        NativeImage.moveCursor(to: point)
        pipeline.automaticStepsPosted += 1
        autoScrollStepStartedAt = Date()
        let step = Self.autoScrollStepPoints(regionHeight: globalRect.height)
        let tickCount = max(
            1,
            Int((step / CGFloat(abs(Self.autoScrollWheelDelta))).rounded(.down))
        )
        autoScrollPhase = .posting
        autoTicksRemaining = tickCount
        autoScrollTimer?.invalidate()
        autoScrollTimer = repeatingTimer(withTimeInterval: Self.autoScrollTickInterval) { session in
            guard session.autoScrolling else { return false }
            session.postAutoScrollTick(at: point)
            session.autoTicksRemaining -= 1
            guard session.autoTicksRemaining == 0 else { return true }
            session.autoScrollTimer = nil
            session.autoScrollPhase = .settling
            session.autoScrollSettleDeadline = Date().addingTimeInterval(Self.autoScrollSettleDelay)
            return false
        }
    }

    private func postAutoScrollTick(at point: CGPoint) {
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let event = CGEvent(
                  scrollWheelEvent2Source: source,
                  units: .pixel,
                  wheelCount: 1,
                  wheel1: Self.autoScrollWheelDelta,
                  wheel2: 0,
                  wheel3: 0
              )
        else { return }
        source.localEventsSuppressionInterval = 0
        event.location = point
        event.post(tap: .cgSessionEventTap)
    }

    private func evaluateAutoScrollAfterSettle(now: Date) {
        guard autoScrolling,
              autoScrollPhase == .settling,
              now >= autoScrollSettleDeadline
        else { return }
        guard pointerIsInsideAutoScrollRegion() else {
            if !autoScrollPausedOutsideSelection {
                autoScrollPausedOutsideSelection = true
                notice("自动滚动已暂停；将鼠标移回选区内继续")
            }
            autoScrollSettleDeadline = now.addingTimeInterval(0.15)
            return
        }
        if autoScrollPausedOutsideSelection {
            autoScrollPausedOutsideSelection = false
            notice("自动滚动继续")
        }
        pipeline.lock.lock()
        let latestSequence = pipeline.latestQueuedFrame?.sequence ?? 0
        let lastCommittedSequence = lastCommittedFrameSequence
        let settled = pipeline.stableFrameCount >= 2 || pipeline.latestQueuedFrame.map { now.timeIntervalSince($0.receivedAt) >= 0.10 } == true
        let currentCommitInFlight = commitInFlight
        let currentStepHasFrame = pipeline.latestQueuedFrame.map { $0.receivedAt >= autoScrollStepStartedAt } ?? false
        pipeline.lock.unlock()

        guard currentStepHasFrame, latestSequence > lastCommittedSequence else {
            if now.timeIntervalSince(autoScrollStepStartedAt) >= 0.55 {
                finishAutoScrollStep(advanced: false)
            } else {
                autoScrollSettleDeadline = now.addingTimeInterval(0.08)
            }
            return
        }
        guard settled, !currentCommitInFlight else {
            autoScrollSettleDeadline = now.addingTimeInterval(0.08)
            return
        }

        commitQueuedFrameIfReady(now: now)
        if autoScrollPhase == .settling {
            autoScrollSettleDeadline = now.addingTimeInterval(0.08)
        }
    }

    private func finishAutoScrollStep(advanced: Bool) {
        guard autoScrolling else { return }
        if advanced {
            autoScrollNoContentCount = 0
        } else {
            autoScrollNoContentCount += 1
        }
        autoScrollPhase = .idle
        pipeline.lock.lock()
        let hasAcceptedFrame = pipeline.matchedFrames > 0
        pipeline.lock.unlock()
        if !hasAcceptedFrame && autoScrollNoContentCount >= 3 {
            stopAutoScrolling(notify: true)
            notice("自动滚动未驱动目标页面；请重新授权 Etch 的辅助功能权限，或手动缓慢滚动")
            return
        }
        if autoScrollNoContentCount >= Self.autoScrollNoContentLimit {
            notice("已连续多次未发现新内容，自动结束长截图")
            finishFromUser()
            return
        }
        let delay = autoScrollNoContentCount == 0 ? 0.12 :
            (autoScrollNoContentCount < 3 ? 0.24 : 0.4)
        let work = DispatchWorkItem { [weak self] in
            self?.runAutoScrollStep()
        }
        autoScrollWorkItem?.cancel()
        autoScrollWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func pointerIsInsideAutoScrollRegion() -> Bool {
        NativeImage.appKitRect(fromQuartz: globalRect)
            .insetBy(dx: -24, dy: -24)
            .contains(NSEvent.mouseLocation)
    }

    private func stopAutoScrolling(notify: Bool) {
        guard autoScrolling || autoScrollPhase != .idle else { return }
        autoScrolling = false
        autoScrollPhase = .idle
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        autoScrollWorkItem?.cancel()
        autoScrollWorkItem = nil
        autoScrollPausedOutsideSelection = false
        autoScrollHasPositionedPointer = false
        if notify {
            autoScrollChanged(false)
        }
    }

    nonisolated private func captureStableFinalFrame() -> EtchImage? {
        let capture = { [targetWindowID, globalRect] () -> EtchImage? in
            if let targetWindowID,
               let image = try? NativeImage.captureWindow(
                   targetWindowID,
                   rect: globalRect
               ) {
                return image
            }
            guard targetWindowID == nil else { return nil }
            if #available(macOS 15.2, *),
               let image = try? NativeImage.capture(rect: globalRect) {
                return image
            }
            if let image = try? NativeImage.captureExcludingOwnWindows(rect: globalRect) {
                return image
            }
            return try? NativeImage.captureProbe(rect: globalRect)
        }
        return Self.captureStableFrame(capture: capture)
    }

    nonisolated static func captureStableFrame(
        timeout: TimeInterval = finalFrameCaptureTimeout,
        capture: () -> EtchImage?,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) -> EtchImage? {
        let deadline = Date().addingTimeInterval(timeout)
        var stability = ScrollCaptureCompletionStability()
        var latest: EtchImage?
        repeat {
            if let image = capture() {
                latest = image
                if stability.observe(signature: NativeImage.signature(of: image)) {
                    return image
                }
            }
            if Date() < deadline {
                sleep(0.07)
            }
        } while Date() < deadline
        return latest
    }

    private func finish(
        _ fallback: Result<CaptureOutput, Error>,
        captureFinal: Bool = true
    ) {
        stopAutoScrolling(notify: false)
        pipeline.lock.lock()
        if pipeline.finished {
            pipeline.lock.unlock()
            return
        }
        pipeline.finished = true
        let pendingBatch = pipeline.latestQueuedFrame.map { frame in
            frame.sequence > lastCommittedFrameSequence ? pipeline.frameBuffer.drain(through: frame) : []
        } ?? []
        pipeline.latestQueuedFrame = nil
        pipeline.frameBuffer = ScrollFrameBuffer()
        pipeline.lock.unlock()
        timer?.invalidate()
        timer = nil
        stopFallbackSampler()
        stream = nil
        NativeImage.stopScrollMonitor()

        worker.async { [weak self] in
            guard let self else { return }
            // System Stop forbids further acquisition. Samples delivered
            // before Stop still belong to this capture and must be drained.
            if case .success = fallback, let stitcher = self.pipeline.stitcher {
                for sample in pendingBatch {
                    if stitcher.reachedOutputLimit { break }
                    _ = try? self.appendFrameWithRecovery(sample.image, to: stitcher, expected: nil)
                }
                if captureFinal, !stitcher.reachedOutputLimit,
                   let image = self.captureStableFinalFrame(),
                   let final = NativeImage.resized(image, width: self.initial.width, height: self.initial.height) {
                    _ = try? self.appendFrameWithRecovery(final, to: stitcher, expected: nil)
                }
            }
            var warning: String?
            switch fallback {
            case .success(let output):
                warning = output.warning
            case .failure(let error):
                warning = "采集中断，已保留可用画面。\(error.localizedDescription)"
            }
            if warning == nil && self.pipeline.stitcher?.reachedOutputLimit == true {
                warning = "长截图达到容量上限，已保留当前结果。"
            }
            var matchedFrames = self.pipeline.stitcher?.matchedFrameCount ?? 0
            let resynchronizations = self.pipeline.stitcher?.resynchronizationCount ?? 0
            let result: EtchImage
            do {
                guard let stitcher = self.pipeline.stitcher else {
                    throw RustCoreError.invalidHandle
                }
                result = try stitcher.finish()
                if result.height > self.initial.height { matchedFrames = max(1, matchedFrames) }
            } catch {
                result = self.initial
                warning = "未能可靠拼接连续滚动内容，已保留首帧。请保持页面缓慢连续滚动后重试。"
            }
            self.pipeline.lock.lock()
            let observedMotion = self.pipeline.motionFramesObserved
            let observedScrollCount = self.pipeline.lastScrollCount
            self.pipeline.lock.unlock()
            if warning == nil && matchedFrames == 0 && observedMotion == 0 && observedScrollCount == 0 {
                warning = Self.unresolvedMotionWarning(scrollEvents: 0, observedMotionFrames: 0)
            }
            warning = Self.resolvedWarning(
                initial: warning,
                matchedFrames: matchedFrames,
                resynchronizations: resynchronizations,
                observedMotionFrames: observedMotion
            )
            self.writeDiagnostic(
                result: result,
                warning: warning,
                matchedFrames: matchedFrames,
                resynchronizations: resynchronizations
            )
            let output = CaptureOutput(image: result, warning: warning)
            self.pipeline.stitcher = nil
            DispatchQueue.main.async {
                self.completion(.success(output))
            }
        }
    }

    nonisolated private func writeDiagnostic(
        result: EtchImage,
        warning: String?,
        matchedFrames: UInt32,
        resynchronizations: UInt32
    ) {
        guard let cache = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first else { return }
        let directory = cache.appendingPathComponent(
            "com.etch.screenshot",
            isDirectory: true
        )
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        pipeline.lock.lock()
        let streamFrames = pipeline.framesReceived
        let normalized = pipeline.normalizedFrames
        let fallbackFrames = pipeline.fallbackFramesCaptured
        let fallbackAttempts = pipeline.fallbackCaptureAttempts
        let matched = self.pipeline.matchedFrames
        let events = pipeline.matchedEvents
        let pending = pipeline.pendingFrames
        let startAttempts = pipeline.streamStartAttempts
        let startFailures = pipeline.streamStartFailures
        let startError = pipeline.streamStartError
        let motionFrames = pipeline.motionFramesObserved
        let debugFirstFrame = pipeline.debugFirstCommitFrame
        let debugLastFrame = pipeline.debugLastCommitFrame
        pipeline.lock.unlock()
        if debugFramesEnabled, matchedFrames == 0 {
            try? NativeImage.writePNG(
                initial,
                to: directory.appendingPathComponent("scroll-debug-initial.png").path
            )
            if let debugFirstFrame {
                try? NativeImage.writePNG(
                    debugFirstFrame,
                    to: directory.appendingPathComponent("scroll-debug-first-commit.png").path
                )
            }
            if let debugLastFrame {
                try? NativeImage.writePNG(
                    debugLastFrame,
                    to: directory.appendingPathComponent("scroll-debug-last-commit.png").path
                )
            }
        }
        let report = """
        date=\(ISO8601DateFormatter().string(from: Date()))
        primary_sampling=\(Self.primaryStrategy)
        target_pid=\(previousPID.map(String.init) ?? "nil")
        target_app=\(previousPID.flatMap {
            NSRunningApplication(processIdentifier: $0)?.localizedName
        } ?? "unknown")
        target_window=\(targetWindowID.map(String.init) ?? "nil")
        selection=\(Int(globalRect.minX)),\(Int(globalRect.minY)) \(Int(globalRect.width))x\(Int(globalRect.height))
        stream_start_attempts=\(startAttempts)
        stream_start_failures=\(startFailures)
        stream_start_error=\(startError ?? "none")
        stream_frames=\(streamFrames)
        normalized_frames=\(normalized)
        fallback_capture_attempts=\(fallbackAttempts)
        fallback_frames_queued=\(fallbackFrames)
        matched_frames_session=\(matched)
        matched_events=\(events.joined(separator: " | "))
        motion_frames_observed=\(motionFrames)
        debug_frames_dumped=\(debugFramesEnabled && matchedFrames == 0)
        pending_frames=\(pending)
        matched_frames=\(matchedFrames)
        resynchronizations=\(resynchronizations)
        automatic_steps_posted=\(pipeline.automaticStepsPosted)
        scroll_events=\(NativeImage.scrollEventCount())
        final_size=\(result.width)x\(result.height)
        warning=\(warning ?? "none")
        """
        try? report.write(
            to: directory.appendingPathComponent("scroll-diagnostic.txt"),
            atomically: true,
            encoding: .utf8
        )
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(range.upperBound, max(range.lowerBound, self))
    }
}
