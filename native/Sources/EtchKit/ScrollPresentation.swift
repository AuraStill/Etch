import Foundation

/// Keep diagnostics out of the HUD. A warning survives unrelated activity
/// until the stitcher confirms new content or the user restarts auto-scroll.
struct ScrollPresentation: Equatable {
    enum Phase: Equatable {
        case idle
        case capturing(automatic: Bool)
        case finishing
    }
    enum Event {
        case progress(accepted: Int, fallback: Int)
        case activity
        case automatic(Bool)
        case notice(String, warning: Bool)
        case finish
    }

    private(set) var phase: Phase = .idle
    private var accepted = 0
    private var hasActivity = false
    private var notice = ""
    private(set) var warning = false

    var status: String {
        if phase == .finishing { return "正在整理长截图…" }
        if !notice.isEmpty { return notice }
        if phase == .capturing(automatic: true) { return "移出选区可暂停" }
        return hasActivity ? "滚动长截图" : "向上或向下滚动页面"
    }

    mutating func start() {
        self = Self()
        phase = .capturing(automatic: false)
    }

    mutating func receive(_ event: Event) {
        guard case .capturing = phase else { return }
        switch event {
        case .activity:
            hasActivity = true
        case .progress(let count, _):
            guard count > accepted else { return }
            accepted = count
            hasActivity = true
            warning = false
            notice = ""
        case .notice(let text, let isWarning):
            guard !warning || isWarning else { return }
            warning = isWarning
            notice = text
        case .automatic(let active):
            phase = .capturing(automatic: active)
            if active || !warning {
                warning = false
                notice = ""
            }
        case .finish:
            phase = .finishing
            warning = false
            notice = ""
        }
    }
}
