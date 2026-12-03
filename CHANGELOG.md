# Changelog

本文件记录 Etch 的所有重要变更，格式遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 与 [语义化版本](https://semver.org/lang/zh-CN/)。

## [2.0.1] - 2026-12-03

### Added
- **完整原生 macOS 2.0 架构**：Swift/AppKit + SwiftUI + Objective-C (`ScreenCaptureKit` / `ImageIO`) + Rust 静态核心，彻底移除 WebView/Node 运行时依赖。
- **人体工学备注与文字编辑**：
  - 备注默认字号提升至 `19px`，卡片内边距与圆角重新打磨；
  - 新增无焦点抢占的**悬浮毛玻璃格式微条**（`A− / 字号 / A+ / 完成`），支持 `⌘+` / `⌘−` / `⌘0` 输入期实时调字号；
  - 多行备注自动增高不裁切，中文输入法组字期间按 `Esc` 优先取消候选词。
- **主流人体工学底栏与全局 macOS 视觉升级**：
  - 居中悬浮 52px 毛玻璃工具栏，按「选择 → 绘图 → 文字/备注/步骤 → 隐私/聚光 → 色板/样式 → 撤销重做 → 缩放 → 输出」分组，高亮主行动按钮「复制」，940px 以上保持完整展开；
  - 样式检视器顶部新增 9 色一键快速色板；
  - 透底毛玻璃首页、设置页、悬浮长截图 HUD、延时倒计时浮窗与钉图窗口视觉统一升级。
- **独立离线 OCR 子进程**：通过内存映射临时文件调用 `EtchOCRHelper`，避免管道阻塞与内存翻倍，空闲 0 MB Vision 内存。

### Changed
- **长图拼接零堆分配优化**：Rust `row_comparison` / `relaxed_row_comparison` 改为栈上 `LumaStats` 单遍统计，消除单帧上万次堆分配；宽松回退复用已检测的固定顶栏/底栏。
- **ImageIO 流式导出与双格式剪贴板**：`etch_image.m` 改用 `CGImageDestinationCreateWithURL` 流式写临时文件并原子替换，剪贴板同时写入 PNG 与 TIFF。
- **钉图分块渲染**：`PinCanvasView` 复用 2048px 总览 + 可见区域分块裁切绘制，长图钉图缩放更流畅。
- **架构模块化拆分**：拆分出 `ScrollCaptureSession.swift`、`ScrollHUDController.swift`、`DelayedCaptureController.swift`，统一提取 `NativeSupport` 采集结果解析与屏幕查询助手。

### Fixed
- 修复 Rust FFI `etch_core_stitcher_push_owned` 跨分配器释放 UB，并补齐维度乘法溢出校验。
- 修复 `etch_capture.m` 中 SCK 超时晚到回调的 `CGImage` 内存泄漏、空指针解引用、滚动区域跨线程数据竞争与窗口采集命中 30s 过期缓存问题；补充 `SCFrameStatusComplete` 帧过滤与错误委托。
- 修复 `etch_overlay.m` 借用临时指针的 UAF 隐患并补全 `NSTrackingArea` 光标更新。
- 修复 `EditorCanvasView` 中 `.note` 缩放除零风险、按住空格平移时窗口失焦卡死状态，以及退出应用时未主动取消活动采集会话的问题。
- 修复 `ScrollCaptureSession` 中持锁回调 UI、`finish()` 无锁读统计字段与诊断日志变量遮蔽问题。
