import AppKit
import ApplicationServices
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

    mutating func observe(_ frame: ScrollCaptureQueuedFrame) {
        if let last = samples.last, frame.receivedAt.timeIntervalSince(last.receivedAt) < 0.045 {
            return
        }
        let capacity = min(6, 32 * 1024 * 1024 / max(1, frame.image.rgba.count))
        guard capacity >= 2 else { return }
        if samples.count == capacity {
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
/// - `stateLock`：仅保护跨线程共享的帧计数、滚动位移与状态标志，严禁持锁触发外部回调。
final class ScrollCaptureSession {
    private enum AutoScrollPhase {
        case idle
        case posting
        case settling
        case waitingForCommit
    }

    static let primaryStrategy: ScrollCaptureSamplingStrategy = .screenCaptureKitStream
    static let minimumComfortableHeight: CGFloat = 320
    static let userStoppedStreamErrorCode: Int32 = -3817
    private static let autoScrollWheelDelta: Int32 = -8
    private static let autoScrollTickInterval: TimeInterval = 0.016
    private static let autoScrollSettleDelay: TimeInterval = 0.36
    private static let autoScrollNoContentLimit = 10
    private static let finalFrameCaptureTimeout: TimeInterval = 0.8

    static func shouldStartFallback(streamStalled: Bool) -> Bool {
        streamStalled
    }

    static func resolvedWarning(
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
            return "检测到快速滚动跳跃，长图已自动恢复；跳跃区间的内容可能缺失，建议以适中速度连续滚动。"
        }
        return nil
    }

    static func shouldCaptureFinalFrame(
        matchedFrames: Int,
        streamFrames: Int,
        fallbackFrames: Int,
        commitInFlight: Bool,
        hasQueuedFrame: Bool
    ) -> Bool {
        matchedFrames > 0 || streamFrames > 0 || fallbackFrames > 0 ||
            commitInFlight || hasQueuedFrame
    }

    static func unresolvedMotionWarning(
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
    private let stateLock = NSLock()

    private var stitcher: RustStitcher?
    private var stream: NativeScrollStream?
    private var timer: Timer?
    private var streamStarting = false
    private var matchedFrames = 0
    private var lastScrollCount: UInt64 = 0
    private var lastScrollAt: Date?
    private var startedAt = Date()
    private var lastProbeAt = Date.distantPast
    private var probeBaseline: UInt64?
    private var probeInFlight = false
    private var finished = false
    private var pendingFrames = 0
    private var framesReceived = 0
    private var normalizedFrames = 0
    private var lastFrameReceivedAt: Date?
    private var lastStreamFrameAt: Date?
    private let debugFramesEnabled = ProcessInfo.processInfo.environment["ETCH_SCROLL_DEBUG"] == "1"
    private var latestFrameSequence: UInt64 = 0
    private var latestQueuedFrame: ScrollCaptureQueuedFrame?
    private var frameBuffer = ScrollFrameBuffer()
    private var automaticStepsPosted = 0
    private var lastCommittedFrameSequence: UInt64 = 0
    private var lastSubmittedSignature: UInt64?
    private var lastCommittedFrame: EtchImage?
    private var commitInFlight = false
    private var lastCommitAt = Date.distantPast
    private var debugFirstCommitFrame: EtchImage?
    private var debugLastCommitFrame: EtchImage?
    private var lastFrameSignature: UInt64?
    private var observedFrameMotion = false
    private var stableFrameCount = 0
    private var motionFramesObserved = 0
    private var streamStartAttempts = 0
    private var streamStartFailures = 0
    private var streamStartError: String?
    private var samplingReady = false
    private var fallbackTimer: Timer?
    private var fallbackCaptureInFlight = false
    private var fallbackFramesCaptured = 0
    private var fallbackCaptureAttempts = 0
    private var matchedEvents: [String] = []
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
    private var outputLimitReached = false
    private var lastPreviewAt = Date.distantPast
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
        self.stitcher = stitcher
        outputLimitReached = stitcher.reachedOutputLimit
        lastCommittedFrame = initial
    }

    private func notice(_ message: String, warning: Bool = false) {
        onNotice(message, warning)
    }

    func start() {
        _ = NativeImage.startScrollMonitor(within: globalRect)
        NativeImage.resetScrollMonitor()
        lastScrollCount = NativeImage.scrollEventCount()
        scrollDistanceBaseline = NativeImage.scrollDistancePoints()
        // Keep the frozen overlay interactive while ScreenCaptureKit starts.
        // Removing it only after the stream is ready prevents an immediate
        // wheel gesture from scrolling content that is not being sampled yet.
        startStream()
    }

    private func markSamplingReady(useFallback: Bool) {
        guard !finished, !samplingReady else { return }
        samplingReady = true
        // A nonactivating overlay keeps the target active. Hiding Etch lets
        // macOS restore that application without a second activation that can
        // minimize windows under Stage Manager.
        NSApplication.shared.hide(nil)
        NativeImage.moveCursor(to: CGPoint(
            x: globalRect.midX,
            y: globalRect.midY
        ))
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
        guard !finished else { return }
        startedAt = Date()
        startStream()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.finished else { return }
            self.stateLock.lock()
            let hasStreamFrames = self.framesReceived > 0
            self.stateLock.unlock()
            if !hasStreamFrames {
                self.startFallbackSampler()
            }
        }

        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.checkStop()
        }

        if ProcessInfo.processInfo.environment["ETCH_SCROLL_SELFTEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.runScrollSelfTest()
            }
        }
    }

    private func runScrollSelfTest() {
        guard !finished else { return }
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
        var remaining = 48
        Timer.scheduledTimer(withTimeInterval: 0.018, repeats: true) { [weak self] timer in
            guard let self, !self.finished else {
                timer.invalidate()
                return
            }
            self.postScrollSelfTestTick(at: point)
            remaining -= 1
            if remaining == 0 {
                timer.invalidate()
            }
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
        guard !finished, stream == nil, !streamStarting else { return }
        streamStarting = true
        stateLock.lock()
        streamStartAttempts += 1
        stateLock.unlock()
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
                    self?.handleStreamStopped(errorCode: errorCode, message: message)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.streamStarting = false
                switch result {
                case .success(let stream):
                    self.stateLock.lock()
                    self.streamStartError = nil
                    self.stateLock.unlock()
                    if self.finished {
                        _ = stream
                    } else {
                        self.stream = stream
                    }
                    self.markSamplingReady(useFallback: false)
                case .failure(let error):
                    self.stateLock.lock()
                    self.streamStartFailures += 1
                    self.streamStartError = error.localizedDescription
                    self.stateLock.unlock()
                    // Signature probing and bounded single-frame capture remain
                    // available when a display or permission race prevents a
                    // stream from starting.
                    self.markSamplingReady(useFallback: true)
                    if !self.finished {
                        self.notice("连续采集暂不可用，正在尝试兼容采集。")
                    }
                }
            }
        }
    }

    private func receiveStreamFrame(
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

    private func queueFrame(_ image: EtchImage, fromFallback: Bool) {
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
        stateLock.lock()
        let now = Date()
        guard !finished, !fromFallback || lastStreamFrameAt.map({ now.timeIntervalSince($0) >= 0.45 }) != false else {
            stateLock.unlock()
            return
        }
        if !fromFallback { lastStreamFrameAt = now }
        let changed = signature != lastFrameSignature
        if let lastFrameSignature {
            if signature == lastFrameSignature {
                stableFrameCount += 1
            } else {
                observedFrameMotion = true
                stableFrameCount = 0
                motionFramesObserved += 1
            }
        }
        lastFrameSignature = signature
        latestFrameSequence &+= 1
        let frame = ScrollCaptureQueuedFrame(
            image: image,
            sequence: latestFrameSequence,
            receivedAt: Date()
        )
        if changed { frameBuffer.observe(frame) }
        latestQueuedFrame = frame
        lastFrameReceivedAt = frame.receivedAt
        framesReceived += fromFallback ? 0 : 1
        if needsNormalization {
            normalizedFrames += 1
        }
        if fromFallback {
            fallbackFramesCaptured += 1
        }
        pendingFrames = 1
        stateLock.unlock()
    }

    private func commitQueuedFrameIfReady(now: Date) {
        stateLock.lock()
        guard !finished,
              let frame = latestQueuedFrame,
              frame.sequence > lastCommittedFrameSequence
        else {
            pendingFrames = commitInFlight ? 1 : 0
            stateLock.unlock()
            return
        }
        // ScreenCaptureKit can stop emitting samples while the page is still.
        let settled = stableFrameCount >= 2 || now.timeIntervalSince(frame.receivedAt) >= 0.10
        if autoScrolling {
            guard autoScrollPhase == .settling,
                  now >= autoScrollSettleDeadline,
                  settled,
                  frame.receivedAt >= autoScrollStepStartedAt
            else {
                stateLock.unlock()
                return
            }
        }
        let idleDuration = lastScrollAt.map { now.timeIntervalSince($0) }
            ?? .greatestFiniteMagnitude
        let wheelReason = ScrollCaptureCommitPolicy.reason(
            pendingPoints: pendingScrollPoints,
            idleDuration: idleDuration,
            hasAcceptedFrame: matchedFrames > 0,
            hasQueuedFrame: true,
            commitInFlight: commitInFlight,
            sinceLastCommit: now.timeIntervalSince(lastCommitAt)
        )
        let motionReason = ScrollCaptureCommitPolicy.motionReason(
            observedMotion: observedFrameMotion,
            stableFrameCount: settled ? max(stableFrameCount, ScrollCaptureCommitPolicy.settledFrameCount) : stableFrameCount,
            idleDuration: idleDuration,
            hasAcceptedFrame: matchedFrames > 0,
            hasQueuedFrame: true,
            commitInFlight: commitInFlight,
            sinceLastCommit: now.timeIntervalSince(lastCommitAt)
        )
        guard !commitInFlight, autoScrolling || wheelReason != nil || motionReason != nil else {
            stateLock.unlock()
            return
        }

        if lastFrameSignature == lastSubmittedSignature, !autoScrolling, !observedFrameMotion {
            lastCommittedFrameSequence = frame.sequence
            stateLock.unlock()
            return
        }
        let viewportChanged = lastSubmittedSignature != lastFrameSignature && observedFrameMotion
        let batch = frameBuffer.drain(through: frame)
        lastSubmittedSignature = lastFrameSignature
        let expected = directionReversed
            ? 0
            : pendingExpectedDeltaPixels
        pendingExpectedDeltaPixels = 0
        pendingScrollPoints = 0
        observedFrameMotion = false
        stableFrameCount = 0
        lastCommittedFrameSequence = frame.sequence
        commitInFlight = true
        lastCommitAt = now
        if autoScrolling {
            autoScrollPhase = .waitingForCommit
            autoScrollCommitBaseline = matchedFrames
        }
        if debugFramesEnabled {
            if debugFirstCommitFrame == nil { debugFirstCommitFrame = frame.image }
            debugLastCommitFrame = frame.image
        }
        stateLock.unlock()

        worker.async { [weak self] in
            guard let self else { return }
            guard let stitcher = self.stitcher else {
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
                    lostOverlap = lostOverlap || result == .reanchored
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
    private func appendFrameWithRecovery(
        _ frame: EtchImage,
        to stitcher: RustStitcher,
        expected: Int?
    ) throws -> RustStitcher.FrameMatch {
        defer {
            if stitcher.reachedOutputLimit {
                stateLock.lock()
                outputLimitReached = true
                stateLock.unlock()
            }
        }
        switch try stitcher.matchFrame(frame) {
        case .appended:
            recordMatchedFrame(stitcher, committedFrame: frame)
            return .appended
        case .reanchored:
            recordResynchronizedFrame(frame, visionDelta: nil)
            return .reanchored
        case .pending:
            // The next frame or Done commits this verified overlap.
            return .pending
        case .unchanged:
            break
        }
        guard !stitcher.reachedOutputLimit, let previous = lastCommittedFrame,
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
        stateLock.lock()
        commitInFlight = false
        pendingFrames = latestQueuedFrame == nil ? 0 : 1
        let automaticStepAdvanced = autoScrolling &&
            autoScrollPhase == .waitingForCommit &&
            matchedFrames > autoScrollCommitBaseline
        stateLock.unlock()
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
        guard !finished else { return }
        let now = Date()
        let scrollCount = NativeImage.scrollEventCount()
        let scrollDistance = NativeImage.scrollDistancePoints()
        let scale = max(1, Double(initial.width) / max(1, globalRect.width))
        stateLock.lock()
        if scrollCount != lastScrollCount {
            lastScrollCount = scrollCount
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
        let matched = matchedFrames
        let scrollDate = lastScrollAt
        let streamFrames = framesReceived
        let frameDate = lastStreamFrameAt
        let fallbackFrames = fallbackFramesCaptured
        let observedMotion = motionFramesObserved
        let hitLimit = outputLimitReached
        stateLock.unlock()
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
        } else if streamFrames > 0, let frameDate,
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
                  fallbackCaptureAttempts >= 3, !reportedSamplingFailure {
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
        guard !finished, stream == nil, !probeInFlight else { return }
        probeInFlight = true
        lastProbeAt = Date()
        let rect = globalRect
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let signature = try? NativeImage.captureSignature(rect: rect)
            DispatchQueue.main.async {
                guard let self else { return }
                guard !self.finished, self.stream == nil, let signature else {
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
        guard !finished, fallbackTimer == nil else { return }
        if stream != nil {
            stateLock.lock()
            let lastFrame = lastFrameReceivedAt
            stateLock.unlock()
            if let lastFrame,
               Date().timeIntervalSince(lastFrame) < 0.2 {
                return
            }
        }
        fallbackTimer = Timer.scheduledTimer(
            withTimeInterval: 1.0 / 30.0,
            repeats: true
        ) { [weak self] _ in
            self?.captureFallbackFrame()
        }
        captureFallbackFrame()
    }

    private func stopFallbackSampler() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
    }

    private func captureFallbackFrame() {
        guard !finished, !fallbackCaptureInFlight else { return }
        fallbackCaptureInFlight = true
        fallbackCaptureAttempts += 1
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

    private func recordMatchedFrame(
        _ stitcher: RustStitcher,
        committedFrame: EtchImage,
        visionDelta: Int? = nil
    ) {
        let match = stitcher.lastMatch
        stateLock.lock()
        matchedFrames += 1
        lastCommittedFrame = committedFrame
        if let match {
            matchedEvents.append(String(
                format: "delta=%u score=%.4f vision=%@",
                match.delta,
                match.score,
                visionDelta.map(String.init) ?? "none"
            ))
            if matchedEvents.count > 40 {
                matchedEvents.removeFirst(matchedEvents.count - 40)
            }
        }
        stateLock.unlock()
        publishPreviewIfNeeded(stitcher)
    }

    private func recordResynchronizedFrame(
        _ frame: EtchImage,
        visionDelta: Int?
    ) {
        stateLock.lock()
        lastCommittedFrame = frame
        let hasMatchedFrames = matchedFrames > 0
        matchedEvents.append(String(
            format: "resync vision=%@",
            visionDelta.map(String.init) ?? "none"
        ))
        if matchedEvents.count > 40 {
            matchedEvents.removeFirst(matchedEvents.count - 40)
        }
        stateLock.unlock()
        if hasMatchedFrames {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.finished else { return }
                self.notice("检测到滚动跳跃，部分内容可能缺失。", warning: true)
            }
        }
    }

    private func publishPreviewIfNeeded(_ stitcher: RustStitcher) {
        let now = Date()
        stateLock.lock()
        guard now.timeIntervalSince(lastPreviewAt) >= 0.12 else {
            stateLock.unlock()
            return
        }
        lastPreviewAt = now
        stateLock.unlock()
        guard let image = try? stitcher.preview(maxWidth: 440, maxHeight: 720) else {
            return
        }
        let outputHeight = stitcher.outputHeight
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.finished else { return }
            self.preview(image, outputHeight)
        }
    }

    func cancel() {
        stopAutoScrolling(notify: false)
        stateLock.lock()
        if finished {
            stateLock.unlock()
            return
        }
        finished = true
        stateLock.unlock()
        timer?.invalidate()
        timer = nil
        stopFallbackSampler()
        stream = nil
        latestQueuedFrame = nil
        NativeImage.stopScrollMonitor()
    }

    static func autoScrollStepPoints(regionHeight: CGFloat) -> CGFloat {
        let height = max(1, regionHeight)
        let standard = min(120, max(16, height * 0.12))
        return min(standard, max(1, height * 0.35))
    }

    func toggleAutoScroll() {
        guard !finished else { return }
        if autoScrolling {
            stopAutoScrolling(notify: true)
            notice("自动滚动已暂停，可继续手动滚动")
            return
        }
        stateLock.lock()
        let hasCapturedFrame = framesReceived > 0 || fallbackFramesCaptured > 0
        stateLock.unlock()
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
        guard !finished else { return }
        stateLock.lock()
        streamStartError = message ?? "SCStream stopped (\(errorCode))"
        stateLock.unlock()
        stream = nil
        if errorCode == Self.userStoppedStreamErrorCode {
            finishFromUser(captureFinal: false)
            return
        }
        startFallbackSampler()
        notice("连续采集已中断，已切换兼容采集；点按完成可保留当前画面", warning: true)
    }

    func finishFromUser(captureFinal: Bool = true) {
        guard !finished else { return }
        finishing()
        stopAutoScrolling(notify: false)
        stateLock.lock()
        let hasAcceptedFrame = Self.shouldCaptureFinalFrame(
            matchedFrames: matchedFrames,
            streamFrames: framesReceived,
            fallbackFrames: fallbackFramesCaptured,
            commitInFlight: commitInFlight,
            hasQueuedFrame: latestQueuedFrame != nil
        )
        let scrollEvents = Int(lastScrollCount)
        let motionFrames = motionFramesObserved
        stateLock.unlock()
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
        if AXIsProcessTrusted() {
            return true
        }
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true,
        ] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        notice("自动滚动需要“辅助功能”权限，请在系统设置中允许 Etch")
        return false
    }

    private func runAutoScrollStep() {
        guard autoScrolling, !finished, autoScrollPhase == .idle else { return }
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
        automaticStepsPosted += 1
        autoScrollStepStartedAt = Date()
        let step = Self.autoScrollStepPoints(regionHeight: globalRect.height)
        let tickCount = max(
            1,
            Int((step / CGFloat(abs(Self.autoScrollWheelDelta))).rounded(.down))
        )
        autoScrollPhase = .posting
        var remaining = tickCount
        autoScrollTimer?.invalidate()
        autoScrollTimer = Timer.scheduledTimer(
            withTimeInterval: Self.autoScrollTickInterval,
            repeats: true
        ) { [weak self] timer in
            guard let self, self.autoScrolling, !self.finished else {
                timer.invalidate()
                return
            }
            self.postAutoScrollTick(at: point)
            remaining -= 1
            if remaining <= 0 {
                timer.invalidate()
                self.autoScrollTimer = nil
                self.autoScrollPhase = .settling
                self.autoScrollSettleDeadline =
                    Date().addingTimeInterval(Self.autoScrollSettleDelay)
            }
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
        stateLock.lock()
        let latestSequence = latestQueuedFrame?.sequence ?? 0
        let lastCommittedSequence = lastCommittedFrameSequence
        let settled = stableFrameCount >= 2 || latestQueuedFrame.map { now.timeIntervalSince($0.receivedAt) >= 0.10 } == true
        let currentCommitInFlight = commitInFlight
        let currentStepHasFrame = latestQueuedFrame.map { $0.receivedAt >= autoScrollStepStartedAt } ?? false
        stateLock.unlock()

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
        stateLock.lock()
        let hasAcceptedFrame = matchedFrames > 0
        stateLock.unlock()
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

    private func captureStableFinalFrame() -> EtchImage? {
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

    static func captureStableFrame(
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
        stateLock.lock()
        if finished {
            stateLock.unlock()
            return
        }
        finished = true
        let pendingBatch = latestQueuedFrame.map { frame in
            frame.sequence > lastCommittedFrameSequence ? frameBuffer.drain(through: frame) : []
        } ?? []
        stateLock.unlock()
        timer?.invalidate()
        timer = nil
        stopFallbackSampler()
        stream = nil
        NativeImage.stopScrollMonitor()

        worker.async { [weak self] in
            guard let self else { return }
            if case .success = fallback, captureFinal,
               let stitcher = self.stitcher {
                for sample in pendingBatch {
                    _ = try? self.appendFrameWithRecovery(sample.image, to: stitcher, expected: nil)
                }
                if let image = self.captureStableFinalFrame(),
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
            var matchedFrames = self.stitcher?.matchedFrameCount ?? 0
            let resynchronizations = self.stitcher?.resynchronizationCount ?? 0
            let result: EtchImage
            do {
                guard let stitcher = self.stitcher else {
                    throw RustCoreError.invalidHandle
                }
                result = try stitcher.finish()
                if result.height > self.initial.height { matchedFrames = max(1, matchedFrames) }
            } catch {
                result = self.initial
                warning = "未能可靠拼接连续滚动内容，已保留首帧。请保持页面缓慢连续滚动后重试。"
            }
            self.stateLock.lock()
            let observedMotion = self.motionFramesObserved
            let observedScrollCount = self.lastScrollCount
            self.stateLock.unlock()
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
            DispatchQueue.main.async {
                self.stitcher = nil
                self.completion(.success(CaptureOutput(
                    image: result,
                    warning: warning
                )))
            }
        }
    }

    private func writeDiagnostic(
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
        stateLock.lock()
        let streamFrames = framesReceived
        let normalized = normalizedFrames
        let fallbackFrames = fallbackFramesCaptured
        let fallbackAttempts = fallbackCaptureAttempts
        let matched = self.matchedFrames
        let events = matchedEvents
        let pending = pendingFrames
        let startAttempts = streamStartAttempts
        let startFailures = streamStartFailures
        let startError = streamStartError
        let motionFrames = motionFramesObserved
        let debugFirstFrame = debugFirstCommitFrame
        let debugLastFrame = debugLastCommitFrame
        stateLock.unlock()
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
        automatic_steps_posted=\(automaticStepsPosted)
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
