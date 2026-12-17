# Changelog

本文件记录 Etch 的所有重要变更，格式遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 与 [语义化版本](https://semver.org/lang/zh-CN/)。

## [Unreleased]

## [2.3.0] - 2026-12-17

### Added
- 新增「深海终端」首页。按 Return、S、D 分别开始框选、滚动长截图和延迟 3 秒截图。在水母画面上拖选可以试用标注和导出，临时预览不会占用截图历史。
- 首页齿轮菜单可以分别开关水母与命令动效、扫描线。动效默认跟随系统的「减弱动态效果」，低电量模式下暂停。

### Changed
- 应用图标换成带有 `>_` 提示符的倾斜像素水母。菜单栏使用适配明暗背景的单色水母，首页、设置、标注、长截图、钉图和文字识别共用一套操作图标。
- 标注工具栏和紧凑菜单使用相同的图形。复制文字成功后显示对勾。

### Fixed
- 修复鼠标移入或移出「停止滚动」按钮时，提示色消失的问题。

## [2.2.0] - 2026-12-17

### Added
- 长截图支持从页面顶部、底部或中间开始。向上和向下滚动都能扩展长图，折返时保留已截取的内容。
- 开启「设置 → 本地文字识别」后，可以在截图编辑器和钉图上拖选并复制简繁中文、英文、数字和常用标点。双击选择英文单词或连续数字，三击选择整行。

### Changed
- 长截图预览跟随滚动方向显示顶部或底部。浮窗隐藏帧数等诊断信息，只显示操作提示和必要提醒。
- 两端增量更新长图的行索引，减少反复回滚时的计算。单帧截图和连续采集共用屏幕坐标与像素换算。
- 「识别文字」支持校对全文、复制选区或复制全部文字。识别在本机完成。

### Fixed
- 修复短选区向上滚动、快速折返、重复列表和网页局部刷新时可能出现的重复、缺行和错位。无法恢复重叠时保留连续部分并提醒用户。
- 修复重复应用相同标注属性会清空重做记录的问题。设置文件损坏且备份失败时保留原文件，历史图片载入时检查尺寸。

## [2.1.0] - 2026-12-13

### Changed
- 首页集中显示框选、滚动和延迟截图。按回车可开始框选，最近截图支持重新编辑、钉住最新一张和删除确认。
- 选区显示实际像素尺寸。长截图预览在长图旁放大末尾，独立显示进度、像素高度和回滚提示。
- 标注工具栏按窗口宽度逐组折叠。设置支持点按首选色、右键移除颜色和即时输入校验，样式弹窗同步使用自定义色板。
- 首页、设置、钉图、倒计时和编辑反馈统一适配系统外观，窗口淡入遵循减少动态效果设置。

### Fixed
- 修复长截图在重复列表、跨屏回滚、惯性回弹和固定短底栏场景中的重复与缺行。系统停止共享时保留已收到的画面，触及容量上限时保留能容纳的最后一步。
- 修复高速连续滚动时队列丢帧、显示器色彩差异引起的误拼和动态底栏遮挡正文。无法确认接缝时保留连续片段并提示回滚补拍。目标窗口消失后停止针对它的采集。
- 修复首次编辑文字或备注时字号工具栏的布局约束冲突。
- 修复输出期间继续编辑可能丢失新修改、失败的标注操作清空重做记录，以及历史缩略图缺失时持续加载的问题。
- 限制历史文件清理范围，检查像素尺寸溢出，并修复采集启动、停止与窗口关闭期间的并发问题。

### Added
- 增加[本地浏览器长截图回归测试](docs/SCROLL-STITCHING.md)，逐行对照参考图并验证 Vision 的位移方向。

## [2.0.2] - 2026-12-07

### Fixed
- **修复长截图在远程桌面 / 屏幕共享下控制浮窗完全不可见的问题**：移除 `ScrollHUDController` 面板的 `sharingType = .none`（Etch 自身的 ScreenCaptureKit 采集已按目标窗口或进程排除隔离），并显式设置 `hidesOnDeactivate = false`、`isFloatingPanel = true`、`isReleasedWhenClosed = false`。
- **修复 `SCStream` 外部停止导致长截图会话卡死**：打通 `EtchNativeSupport` 到 `ScrollCaptureSession` 的 `stream:didStopWithError:` 回调（以 `os_unfair_lock` 与原子停止态保证并发安全）；通过系统控制中心停止共享（`-3817`）时自动收尾并打开编辑器，其他意外中断自动切换兼容采集并给出告警。
- **修复 Rust `Color::from_hex` 非 ASCII UTF-8 切片 panic**，消除 Rust FFI 与拼接器生产路径 `.expect()` 和未校验切片/索引，补齐 `// SAFETY:` 契约并拆分 `find_scroll_step` 通过 `clippy::cognitive_complexity` 检查。
- **修复 Objective-C 静态分析告警与超时数据竞争**：消除 `etch_overlay.m` 中 4 处 Clang Static Analyzer CoreFoundation 引用计数告警，修复 `etch_capture.m` 中信号量超时后的并发读取竞争。
- **消除 Swift 生产路径强制解包与并发隐患**：移除 `Persistence.swift` / `RustCore.swift` 中的强制解包，补齐图像尺寸乘法溢出校验，将 `HotKeyManager` 隔离至 `@MainActor` 以通过 `-strict-concurrency=complete`。

### Added
- **完善长截图全流程开始 / 进行中 / 结束视觉与菜单栏反馈**：
  - 选区覆盖层点击「开始长截图」后即时显示启动中提示（支持 `Esc` 取消）；
  - 长截图进行中在选区外缘显示不拦截鼠标事件的蓝色边框，并在菜单栏展示「长截图」活动状态与「完成长截图 / 自动滚动 / 取消长截图」动态控制项；
  - 结束阶段浮窗即时切换「正在整理长截图…」，完成后在编辑器内弹出尺寸确认胶囊提示。
- **升级多栈质量门禁**：`Package.swift` 为 `CEtchNativeSupport` 启用 `-Wall -Wextra`，`scripts/test-native.sh` 启用 `clippy::perf` 与 `clippy::cognitive_complexity`。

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
