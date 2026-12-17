import AppKit
import Foundation

enum ScrollCaptureSamplingStrategy: Equatable {
    case screenCaptureKitStream
    case polledSingleFrame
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

    nonisolated static let viewportChangedWarning = "截图区域已变化，已保留之前的画面。"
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
        observedMotionFrames: Int = 0,
        unresolvedTail: Bool = false
    ) -> String? {
        if let initial { return initial }
        if matchedFrames == 0 {
            return "只截到了起始画面，请慢慢滚动后重试。"
        }
        if resynchronizations > 0 || unresolvedTail {
            return "最后一段未能对齐，部分内容可能缺失。已保留连续的部分。"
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
            return "只截到了起始画面，请扩大选区或慢慢滚动。"
        }
        return "未检测到内容滚动，已保留当前画面"
    }

    private let initial: EtchImage
    private let globalRect: CGRect
    private let previousPID: pid_t?
    private let targetWindowID: UInt32?
    private let progress: (Int, Int) -> Void
    private let activity: () -> Void
    private let preview: (EtchImage, Bool) -> Void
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
    private var lastDirection: Int?
    private var automaticWheelDelta = ScrollCaptureSession.autoScrollWheelDelta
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
        var matcher: ScrollFrameMatcher?
        var extendingUp = false
        var hasPendingStep = false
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
        preview: @escaping (EtchImage, Bool) -> Void,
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
        let matcher = try ScrollFrameMatcher(initial: initial)
        pipeline.matcher = matcher
        pipeline.outputLimitReached = matcher.stitcher.reachedOutputLimit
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
        preview(initial, false)
        if globalRect.height < Self.minimumComfortableHeight {
            notice("选区较小，请慢慢滚动")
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
        guard let image = ScrollViewport.normalized(image, to: initial) else {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.pipeline.finished else { return }
                self.finishing()
                self.finish(.success(CaptureOutput(
                    image: self.initial, warning: Self.viewportChangedWarning
                )), captureFinal: false)
            }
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
        let expected = pendingExpectedDeltaPixels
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
            guard let matcher = self.pipeline.matcher else {
                DispatchQueue.main.async { [weak self] in
                    self?.finishQueuedCommit()
                }
                return
            }
            do {
                var verified = false
                var missing = false
                // The wheel prior describes the whole interval, not each sample.
                // Use it only when the interval contains a single viewport.
                let delta = batch.count == 1 ? expected : 0
                for sample in batch {
                    let result = try self.process(sample.image, using: matcher, expected: delta)
                    verified = verified || result == .pending || result == .appended
                    missing = result == .unmatched || result == .lostOverlap
                }
                let pause = missing || (viewportChanged && !verified)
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
    nonisolated private func process(
        _ frame: EtchImage, using matcher: ScrollFrameMatcher, expected: Int32 = 0
    ) throws -> RustStitcher.FrameMatch {
        let result = try matcher.match(frame, expected: expected)
        let stitcher = matcher.stitcher
        if stitcher.reachedOutputLimit {
            pipeline.lock.withLock { pipeline.outputLimitReached = true }
        }
        switch result {
        case .appended:
            recordMatchedFrame(stitcher, visionDelta: matcher.visionDelta)
        case .lostOverlap:
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.pipeline.finished else { return }
                self.notice("请滚回上次的位置，再慢慢滚动", warning: true)
            }
        case .pending:
            let goingUp = stitcher.extendingUp
            pipeline.lock.withLock {
                pipeline.hasPendingStep = true
                pipeline.extendingUp = goingUp
            }
        case .unchanged, .unmatched:
            break
        }
        return result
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
                notice("已暂停，请滚回上次的位置", warning: true)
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
        let scale = max(1, Double(initial.height) / max(1, globalRect.height))
        pipeline.lock.lock()
        if scrollCount != pipeline.lastScrollCount {
            pipeline.lastScrollCount = scrollCount
            lastScrollAt = now
        }
        let distanceDelta = scrollDistance - scrollDistanceBaseline
        scrollDistanceBaseline = scrollDistance
        if abs(distanceDelta) >= 0.5 {
            let expected = Int32(
                (distanceDelta * scale)
                    .rounded()
                    .clamped(to: -4_096 ... 4_096)
            )
            let direction = expected < 0 ? -1 : 1
            if lastDirection != direction {
                pendingExpectedDeltaPixels = 0
                pendingScrollPoints = 0
            }
            lastDirection = direction
            pendingExpectedDeltaPixels = Int32(
                (Int(pendingExpectedDeltaPixels) + Int(expected)).clamped(to: -4_096 ... 4_096)
            )
            pendingScrollPoints += distanceDelta
            lastScrollAt = now
            warnedAboutUnmatchedScroll = false
        }
        let matched = pipeline.matchedFrames
        let hasPendingStep = pipeline.hasPendingStep
        let scrollDate = lastScrollAt
        let streamFrames = pipeline.framesReceived
        let frameDate = pipeline.lastStreamFrameAt
        let fallbackFrames = pipeline.fallbackFramesCaptured
        let observedMotion = pipeline.motionFramesObserved
        let hitLimit = pipeline.outputLimitReached
        pipeline.lock.unlock()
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
                warning: "已达到长度上限，已保留当前截图。"
            )), captureFinal: false)
        } else if streamFrames == 0, fallbackFrames == 0,
                  pipeline.fallbackCaptureAttempts >= 3, !reportedSamplingFailure {
            reportedSamplingFailure = true
            notice("无法继续截图，点按完成保留当前画面", warning: true)
        } else if matched == 0, !hasPendingStep,
                  let scrollDate,
                  now.timeIntervalSince(startedAt) >= 3,
                  now.timeIntervalSince(scrollDate) >= 0.8,
                  !warnedAboutUnmatchedScroll {
            warnedAboutUnmatchedScroll = true
            notice("请试着慢慢滚动页面")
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
        visionDelta: Int? = nil
    ) {
        let goingUp = stitcher.extendingUp
        let match = stitcher.lastMatch
        let committedCount = Int(stitcher.matchedFrameCount)
        pipeline.lock.lock()
        pipeline.matchedFrames = committedCount
        pipeline.hasPendingStep = false
        pipeline.extendingUp = goingUp
        if let match {
            pipeline.matchedEvents.append(String(
                format: "delta=%d score=%.4f vision=%@",
                goingUp ? -Int32(match.delta) : Int32(match.delta),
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
        let extendingUp = stitcher.extendingUp
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.pipeline.finished else { return }
            self.preview(image, extendingUp)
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
            return
        }
        pipeline.lock.lock()
        automaticWheelDelta = pipeline.extendingUp ? -Self.autoScrollWheelDelta : Self.autoScrollWheelDelta
        let hasCapturedFrame = pipeline.framesReceived > 0 || pipeline.fallbackFramesCaptured > 0
        pipeline.lock.unlock()
        guard hasCapturedFrame else {
            notice("请稍后再试")
            return
        }
        guard requestAccessibilityForAutoScroll() else { return }
        autoScrolling = true
        autoScrollNoContentCount = 0
        autoScrollPhase = .idle
        autoScrollHasPositionedPointer = false
        autoScrollChanged(true)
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
        notice("请在系统设置中允许 Etch 使用辅助功能")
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
                notice("将鼠标移回选区即可继续")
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
                  wheel1: automaticWheelDelta,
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
                notice("将鼠标移回选区即可继续")
            }
            autoScrollSettleDeadline = now.addingTimeInterval(0.15)
            return
        }
        if autoScrollPausedOutsideSelection {
            autoScrollPausedOutsideSelection = false
            notice("")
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
        let hasAcceptedFrame = pipeline.matchedFrames > 0 || pipeline.hasPendingStep
        let observedMotion = pipeline.motionFramesObserved > 0
        pipeline.lock.unlock()
        // At the bottom there may be no first movement to infer direction
        // from. Probe upward once, only before any page movement is observed.
        if !hasAcceptedFrame && !observedMotion && autoScrollNoContentCount == 2
            && automaticWheelDelta == Self.autoScrollWheelDelta {
            automaticWheelDelta = -Self.autoScrollWheelDelta
            autoScrollNoContentCount = 0
        }
        if !hasAcceptedFrame && autoScrollNoContentCount >= 3 {
            stopAutoScrolling(notify: true)
            notice("页面未滚动，请尝试手动滚动")
            return
        }
        if autoScrollNoContentCount >= Self.autoScrollNoContentLimit {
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
            var warning: String?
            let matcher = self.pipeline.matcher
            switch fallback {
            case .failure:
                warning = "截图中断，已保留当前画面。"
            case .success(let output):
                warning = output.warning
                if let matcher {
                    do {
                        for sample in pendingBatch {
                            if matcher.stitcher.reachedOutputLimit { break }
                            try self.process(sample.image, using: matcher)
                        }
                        if captureFinal, !matcher.stitcher.reachedOutputLimit,
                           let image = self.captureStableFinalFrame() {
                            if let final = ScrollViewport.normalized(image, to: self.initial) {
                                try self.process(final, using: matcher)
                            } else {
                                warning = Self.viewportChangedWarning
                            }
                        }
                    } catch {
                        warning = "截图中断，已保留当前画面。"
                    }
                }
            }
            if warning == nil && matcher?.stitcher.reachedOutputLimit == true {
                warning = "已达到长度上限，已保留当前截图。"
            }
            var matchedFrames = matcher?.stitcher.matchedFrameCount ?? 0
            let resynchronizations = matcher?.stitcher.resynchronizationCount ?? 0
            let result: EtchImage
            do {
                guard let stitcher = matcher?.stitcher else {
                    throw RustCoreError.invalidHandle
                }
                result = try stitcher.finish()
                if result.height > self.initial.height { matchedFrames = max(1, matchedFrames) }
            } catch {
                result = self.initial
                warning = "只截到了起始画面，请慢慢滚动后重试。"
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
                observedMotionFrames: observedMotion,
                unresolvedTail: matcher?.unresolved == true
            )
            self.writeDiagnostic(
                result: result,
                warning: warning,
                matchedFrames: matchedFrames,
                resynchronizations: resynchronizations
            )
            let output = CaptureOutput(image: result, warning: warning)
            self.pipeline.matcher = nil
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
        let directory = ProcessInfo.processInfo.environment["ETCH_TEST_RESULTS"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? cache.appendingPathComponent("com.etch.screenshot", isDirectory: true)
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
