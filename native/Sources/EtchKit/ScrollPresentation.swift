import Foundation

/// The HUD and the menu bar observe the same phase. Preview frames, activity
/// and notices arrive on different schedules and must not overwrite one another.
struct ScrollPresentation: Equatable {
    enum Phase: Equatable {
        case idle
        case capturing(automatic: Bool)
        case finishing
    }
    enum Event {
        case progress(accepted: Int, fallback: Int)
        case activity
        case height(UInt32)
        case automatic(Bool)
        case notice(String, warning: Bool)
        case finish
    }

    private(set) var phase: Phase = .idle
    private(set) var accepted = 0
    private(set) var height: UInt32 = 0
    private(set) var notice = "向下滚动选区内容，或点按自动滚动。"
    private(set) var warning = false
    private var hasActivity = false
    private var fallback = false

    var status: String {
        if phase == .finishing { return "正在整理长截图…" }
        if warning { return "请检查滚动位置" }
        if phase == .capturing(automatic: true) { return "自动滚动中" }
        if accepted > 0 { return "已拼接 \(accepted) 帧" }
        if hasActivity { return "正在对齐" }
        return fallback ? "兼容采集" : "等待滚动"
    }

    mutating func start() {
        self = Self()
        phase = .capturing(automatic: false)
    }

    mutating func receive(_ event: Event) {
        guard case .capturing = phase else { return }
        switch event {
        case .activity: hasActivity = true
        case .progress(let count, let fallbackFrames):
            fallback = fallbackFrames > 0
            guard count > accepted else { return }
            accepted = count
            if warning {
                warning = false
                notice = "已重新对齐，继续向下滚动或点按完成。"
            }
        case .height(let pixels): height = pixels
        case .notice(let text, let isWarning):
            guard !warning || isWarning else { return }
            warning = isWarning
            notice = text
        case .automatic(let active):
            phase = .capturing(automatic: active)
            if active {
                warning = false
                notice = "自动滚动已开启，移出选区可暂停。"
            }
        case .finish:
            phase = .finishing
            warning = false
            notice = "正在等待页面停止并整理长图…"
        }
    }
}
