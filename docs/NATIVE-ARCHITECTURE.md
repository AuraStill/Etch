# Etch 原生架构设计文档

本文档面向参与 Etch 开发与代码审查的贡献者，详细阐述系统的进程模型、分层职责、核心数据流、跨语言内存所有权边界以及扩展点。

---

## 1. 设计目标与进程模型

Etch 采用 **单应用主进程 + 独立按需 OCR 子进程** 模型，摒弃 WebView/Electron/Tauri 运行时，消除跨运行时图像序列化开销：

- **主进程（`Etch.app`）**：Swift/AppKit 外壳 + 按需 SwiftUI 页面 + Objective-C 系统采集桥接 + 静态链接的 Rust 核心库（`libetch_core.a`）。
- **按需子进程（`EtchOCRHelper`）**：开启「本地文字识别」后，编辑器和钉图异步启动识别。辅助进程用 `.mappedIfSafe` 读取私有临时目录中的 RGBA 文件，使用 Apple Vision 识别后退出。关闭窗口会取消待处理的图上选字请求。主进程在滚动配准恢复时也可能调用 Vision。

```mermaid
flowchart LR
    subgraph MainProcess["Etch.app 主进程 (单进程低内存)"]
        direction TB
        Shell["AppKit 菜单栏 & 生命周期<br/>AppController / AppMenus / HotKeyManager"]
        SwiftUI["按需 SwiftUI 页面<br/>HomeView / SettingsView"]
        Capture["采集编排层<br/>CaptureCoordinator / ScrollCaptureSession<br/>DelayedCaptureController / ScrollHUDController"]
        Editor["原生标注与输出层<br/>EditorWindowController / EditorCanvasView<br/>EditorBaseImageView / AnnotationRenderer / EditorOutput"]
        Pin["悬浮钉图层<br/>PinWindowController (2048px 缩略+分块)"]
        ObjC["Objective-C 原生支持 (CEtchNativeSupport)<br/>etch_capture.m / etch_overlay.m / etch_image.m"]
        Rust["Rust 静态核心 (etch-core)<br/>ffi.rs / AnnotationService / ScrollStitcher"]

        Shell --> SwiftUI
        Shell --> Capture
        Shell --> Editor
        Capture --> ObjC
        Capture --> Rust
        Editor --> Rust
        Editor --> ObjC
        Editor --> Pin
    end

    subgraph SubProcess["独立短生命周期子进程"]
        OCR["EtchOCRHelper<br/>Vision VNRecognizeTextRequest"]
    end

    subgraph macOS["macOS 系统框架"]
        SCK["ScreenCaptureKit / WindowServer"]
        ImageIO["CoreGraphics / ImageIO / Accelerate"]
        Paste["NSPasteboard / TCC"]
    end

    Editor -- "临时 RGBA 文件路径 (mmap)" --> OCR
    ObjC --> SCK
    ObjC --> ImageIO
    ObjC --> Paste
```

---

## 2. 模块职责与文件映射

### 2.1 Swift 业务与界面层（`native/Sources/EtchKit/`）

| 模块 | 核心文件 | 职责说明 |
| --- | --- | --- |
| 应用编排 | `AppController.swift`、`AppMenus.swift`、`HotKeyManager.swift`、`Persistence.swift` | 菜单栏入口、Carbon 全局快捷键、设置持久化、历史记录上限（3 条）管理与退出前采集会话清理 |
| 界面基础 | `EtchDesign.swift`、`SwiftUIViews.swift` | 浅色和深色语义色、卡片与浮窗、按钮交互、窗口显示及减少动态效果 |
| 首页与设置 | `HomeView.swift`、`AbyssScene.swift`、`TerminalConsole.swift`、`SettingsView.swift`、`SettingsDraft.swift` | 首页按历史 ID 取消旧加载，水母画面处理本地预览，命令行展示截图操作。设置草稿与持久化共用校验逻辑 |
| 采集与长截图 | `CaptureCoordinator.swift`、`ScrollCaptureSession.swift`、`ScrollFrames.swift`、`ScrollCaptureCommitPolicy.swift`、`ScrollCaptureVisionAlignment.swift` | 普通框选截图、60 FPS SCK 帧流消费、帧合并队列、自动滚动闭环与 Vision 恢复对齐 |
| 悬浮控制 HUD | `ScrollHUDController.swift`、`ScrollHUDLayout.swift`、`ScrollHUDView.swift`、`ScrollPresentation.swift`、`DelayedCaptureController.swift` | 长截图多屏智能避让浮窗（实时预览、自动滚动、黏性告警）与 3 秒倒计时毛玻璃浮窗 |
| 标注编辑器 | `EditorWindowController.swift`、`EditorToolbar.swift`、`EditorCanvasView.swift`、`AnnotationTextView.swift`、`EditorNotice.swift` | 窗口管理输出，工具栏负责布局和命令，画布处理标注，文字编辑和可穿透的反馈浮层独立维护 |
| 渲染与样式 | `AnnotationRenderer.swift`、`AnnotationStyle.swift`、`AnnotationStyleInspector.swift`、`ImageZoomGeometry.swift`、`ImageTileRenderer.swift` | CoreGraphics 实时绘制与导出光栅化（共享同一绘制逻辑，所见即所得）、样式检视器与缩放几何 |
| 输出与离线 OCR | `EditorOutput.swift`、`OCREngine.swift`、`OCRResultController.swift`、`PinWindowController.swift`、`QuickPreviewController.swift` | 统一的异步可取消输出流水线（复制/保存/钉图/OCR + 原子回滚）、内存映射 OCR 桥接与分块钉图 |
| 原生桥接 | `NativeSupport.swift`、`RustCore.swift`、`Models.swift` | 统一封装 C/ObjC 与 Rust FFI 调用、共享 `CGColorSpace.etchDeviceRGB` / `CGBitmapInfo.etchRGBA` |

#### 界面状态与资源生命周期

- 菜单栏把 AppKit 动作转换为 `AppMenus.Command`。每次打开菜单时读取倒计时、选区和 `ScrollPresentation.phase`。长图状态进入收尾阶段后，迟到的高度、提示和自动滚动事件均不再刷新界面。
- 长截图浮窗只保留操作提示、必要告警和按钮。空间充足时显示有界预览，长图局部随新增内容切换到顶部或底部。帧数、像素高度和采集方式留在诊断信息中。
- 系统应用图标由 `Resources/AppIcon.icns` 提供。菜单栏使用 `EtchIcon.jellyfish` 的单色轮廓，AppKit 按背景着色。其余操作在 AppKit 和 SwiftUI 中共用 `EtchIcon` 的矢量模板，按控件的固定点数缓存，避免动效刷新时反复创建图片。
- 标注工具和紧凑菜单共享工具顺序、图标、快捷键及当前选择。工具栏按窗口宽度和 OCR 开关决定显示分组。调色菜单和样式弹窗都使用本次编辑的设置快照，保存位置在导出时读取。
- 编辑器与钉图共用 `ImageTileRenderer`，根据当前窗口的屏幕倍率选取缩略图或原图，再按脏矩形裁切。复制预览独立于常驻钉图，新复制和新截图都取消旧预览及其关闭任务。

### 2.2 Objective-C 系统能力层（`native/NativeSupport/`）

- `etch_capture.m`：
  - `etch_capture_geometry` 统一将 Quartz 选区投影到屏幕局部坐标，单帧和视频流共用窗口过滤、像素尺寸和色彩配置。
  - 单帧区域截图（WindowServer `OnScreenBelowWindow` + `SCScreenshotManager` 原子三态 `EtchScreenshotBox` 防超时泄漏）；
  - 60 FPS `SCStream` 窗口精准采集，通过 `SCStreamFrameInfoStatus == SCFrameStatusComplete` 过滤空闲/无效帧，并实现 `stream:didStopWithError:`；
  - `SCShareableContent` 分场景缓存策略（窗口采集绕过缓存防漏新窗口，显示器列表 5s TTL）；
  - `vImagePermuteChannels_ARGB8888` SIMD 加速 BGRA→RGBA，全局滚轮区域以 `os_unfair_lock` 同步保护。
- `etch_overlay.m`：
  - 全屏选区视图通过 `CGImageRetain` 持有冻结画面，由 AppKit 背景图层提交。原生截图和专用窗口显式使用采集端的 sRGB 配置，避免提交时整屏转换。四块遮罩、两道边框、手柄及尺寸标签使用独立视图，拖选时背景不重绘。
  - 支持 8 方向拖柄、方向键微调、`NSTrackingArea` 精准光标切换与长截图一键扩展高度。
- `etch_image.m`：
  - 使用 `ImageIO`（`CGImageDestinationCreateWithURL`）直接流式编码 PNG 到同目录临时文件后原子替换，避免超长图全量内存峰值；
  - 保留直接复制 RGBA 的 ImageIO 接口。编辑器通过 Swift `NativeImage.makePasteboardPayload` 生成 PNG 和 TIFF。内部标准 RGBA 图像在 4 至 40 MiB 时并行编码，两端范围外串行处理。Rust 仅为完全不透明的标准像素生成 PNG，使用快速无损压缩和 Paeth 过滤。透明图、外部图像或 Rust 编码失败时由 ImageIO 处理，TIFF 始终使用 ImageIO。

### 2.3 Rust 静态核心库（`native/RustCore/src/`）

- `domain/annotation.rs` & `domain/color.rs`：不可变语义的标注领域模型、坐标/透明度边界校验、步骤编号连续压缩与重排算法。
- `services/annotation_service.rs`：快照式撤销/重做历史栈与批量改色。
- `services/stitch_service.rs`：`ScrollStitcher` 保留上下两端的视口，通过 `Edge` 选择拼接端。上下滚动共享重叠验证、局部刷新检测、待确认帧和断点恢复逻辑。双端队列 `VecDeque<u8>` 的输出像素共享 128 MiB 和 32,768 行预算。预览直接采样两段缓冲区。
- `services/stitch_service/registration.rs` 负责双向唯一匹配、周期检测和历史行索引。`services/stitch_service/alignment.rs` 统一验证候选位移与内容一致性，详见[滚动长截图的重复检测与回归测试](SCROLL-STITCHING.md)。
- `ffi.rs`：C ABI 导出边界，文档和拼接操作用 `catch_unwind` 将可展开的 panic 转成错误状态；使用 `checked_rgba_len` 防维度溢出；`etch_core_stitcher_push_owned` 通过 RAII `CMallocGuard` 严格使用 C `free` 释放外来堆内存，杜绝跨分配器 UB。

---

## 3. 核心业务流程与时序图

### 3.1 截图与滚动长截图流水线

```mermaid
sequenceDiagram
    actor User as 用户
    participant Coord as CaptureCoordinator
    participant Ovl as etch_overlay.m
    participant Cap as etch_capture.m
    participant Session as ScrollCaptureSession
    participant Rust as ScrollStitcher (Rust)

    User->>Coord: 触发截图 (快捷键 / 首页)
    Coord->>Ovl: 复用预建面板和控件或按需创建，立即接收选区事件
    Coord->>Cap: 等待 1 帧后抓取覆盖层下方画面 (OnScreenBelowWindow)
    Cap-->>Ovl: 回填冻结画面 (持有 CGImage，已确认普通截图时直接裁切)
    User->>Ovl: 框选并微调区域

    alt 普通截图
        Ovl-->>Coord: confirm(rect)
        Coord->>Coord: 像素裁切 -> 打开 EditorWindowController
    else 滚动长截图
        Ovl-->>Coord: scroll(rect)
        Coord->>Session: 启动长截图会话 (解析选区中心目标窗口 ID/PID)
        Session->>Cap: 建立 60 FPS SCStream (过滤非 Complete 帧)
        loop 用户手动滚动或自动滚动
            Cap->>Session: vImage BGRA->RGBA 帧回调
            Session->>Session: ScrollFrameBuffer 节流合并，保留中间帧
            Session->>Rust: matchFrame(rgba) + 滚轮预期位移
            alt 正常匹配 / 确认
                Rust-->>Session: appended / pending + 2x2 实时预览
            else 静止或已覆盖
                Rust-->>Session: unchanged，保留两端
            else 位置未知
                Rust-->>Session: unmatched / lostOverlap
                Session->>Session: ScrollFrameMatcher 请求 Vision 估计
                Session->>Rust: appendWithDelta(frame, delta) 复核候选
                Note over Session,Rust: 连续失配时提示回滚补拍
            end
        end
        User->>Session: 点击「完成」
        Session->>Session: 停止接收并处理已交付的帧，系统停止时禁止再截图
        Session->>Rust: finish() 单次消费并输出最终长图
        Rust-->>Coord: CaptureOutput -> 打开 EditorWindowController
    end
```

采集界面与定时器由 `@MainActor` 管理。串行工作队列独占拼接器与最近一次提交的图像。采样回调和主线程通过 `pipeline.lock` 交换帧与计数。停流时先禁用回调并排空采样队列，再异步等待系统结束采集。

### 3.2 编辑器标注与异步可取消输出流程

```mermaid
flowchart LR
    Input["用户画布操作 / 键盘快捷键"] --> Canvas["EditorCanvasView<br/>(坐标映射 + 实时预览 + 悬浮格式条)"]
    Canvas -- "JSON 标注变更" --> RustDoc["RustDocument (Rust)<br/>校验 / 撤销栈 / 步骤重排"]
    RustDoc -- "快照同步" --> Canvas
    Canvas --> Base["EditorBaseImageView<br/>2048px 缩略总览 + 可见区域分块直绘"]
    Canvas --> Overlay["EditorAnnotationOverlayView<br/>AnnotationRenderer 实时矢量绘制"]

    OutputBtn["复制 / 保存 / 钉图 / OCR"] --> Output["EditorOutput.prepare (后台任务)"]
    Output --> Raster["AnnotationRenderer.rasterize<br/>(与画布共享同一绘制路径)"]
    Raster --> Copy["PNG+TIFF 编码 -> NSPasteboard"]
    Copy -->|成功| Archive["复用 PNG，后台写图及缩略图，主线程提交历史索引"]
    Raster --> Save["ImageIO 暂存 .etch-*.png -> 原子提交"]
    Raster --> Pin["PinWindowController 分块悬浮钉图"]
    Raster --> OCR["写入临时 RGBA -> EtchOCRHelper (mmap)"]
    Output -- "用户点击取消 / 出错" --> Rollback["output.discard()<br/>清理暂存 PNG 与历史文件"]
```

图上选字通过共享模块 `EtchText` 返回文本、行框和按 Core Text 字宽估算的字符边界。长图每 1100 像素分段，两端各多读 128 像素，接缝处按相交行框去重。`ImageTextSelection` 按图像像素纵坐标分桶，选区随画布缩放，复制时跳过与马赛克相交的原始行。高亮仅绘制在界面上。全文识别复用未标注图的结果，有标注时重新识别渲染图。

导出使用触发操作时的文档快照。导出完成及延迟关窗前分别比对当前文档和文字草稿。若有新增修改，保留编辑器并提示用户已导出上一版。

---

## 4. 跨语言内存所有权边界

Etch 严格遵守 **单所有者（Single Owner）** 原则，禁止任何跨语言内存双重释放：

```mermaid
flowchart TD
    A["ScreenCaptureKit CVPixelBuffer (C 锁读)"] -->|"vImage 拷贝到 malloc 缓冲区"| B["EtchStreamFrameCallback (转移所有权)"]
    B -->|"Data(bytesNoCopy:deallocator:.free)"| C["Swift EtchImage"]
    C -->|"借用像素判定变化，需保留时转为 Rust 自有像素"| D["Rust ScrollStitcher"]
    D -->|"into_boxed_slice + mem::forget -> EtchNativeBuffer"| E["Swift RustBufferOwner"]
    E -->|"deinit 调用 etch_core_buffer_free"| F["Rust 分配器安全释放"]
```

| 边界方向 | 分配方 | 释放方 | 保障机制 |
| --- | --- | --- | --- |
| `etch_capture.m` → Swift | C `malloc` | Swift `Data(deallocator: .free)` / `etch_capture_result_free` | `EtchCaptureResult` 移交后立即清零原指针 |
| Swift → `etch_overlay.m` | Swift `CGImage` | ObjC 替换图像或销毁时调用 `CGImageRelease` | `CGImageRetain` 保持数据提供者存活 |
| C `malloc` → Rust (`push_owned`) | C `malloc` | Rust `CMallocGuard::drop` 调用 C `free` | 绝不把 C 指针交给 `Vec::from_raw_parts` |
| Rust → Swift (`finish` / `preview` / `clipboard_png`) | Rust `Box<[u8]>` | Swift `RustBufferOwner.deinit` → `etch_core_buffer_free` | Swift `Data` 通过自定义释放器接管缓冲区 |
| Swift → `EtchOCRHelper` | 临时文件 | `OCREngine` `defer` 删除临时文件 | 子进程只读 `.mappedIfSafe`，无管道死锁 |

---

## 5. 可扩展点

- **新增标注工具**：在 Rust `domain::Annotation` 与 Swift `EtchTool` / `Annotation` 同步添加枚举成员，并在 `AnnotationRenderer.drawAnnotation` 与 `AnnotationStyle` 补充绘制和默认样式即可自动获得撤销重做与导出支持。
- **更高帧率画布**：`EditorBaseImageView` 与 `EditorAnnotationOverlayView` 已彻底与业务文档解耦，可无缝替换为 Metal / `CAMetalLayer` 实现。
- **新增导出格式**：直接在 `etch_image.m` 复用 `encode_image_data(cgImage, uti)` 扩展 JPEG / WebP / HEIC。

---

## 6. 质量与测试体系

- `ImageTextTests` 覆盖中英文、反向跨行、缩放、遮挡和识别未完成时的复制。先运行 `./scripts/build-native.sh`，再运行 `ETCH_OCR_HELPER_PATH="$PWD/native/build/Etch.app/Contents/Helpers/EtchOCRHelper" swift test --package-path native --filter ImageTextTests` 可包含真实 Vision 测试。

- `ScrollPipelineTests` 验证横竖屏与多种缩放比例、坐标往返、相邻屏幕边界、失配恢复和立即结束。Rust 的 `stitch_service/tests.rs` 覆盖随机双向轨迹及局部延迟刷新。
- `PresentationTests` 覆盖采集阶段转换、延迟取消、历史缩略图淘汰、设置校验、工具图标和快捷键、自定义色板第二行，以及 OCR 开关组合下工具栏各宽度临界点。
- `./scripts/test-native.sh` 依次运行 Rust 格式检查、单元测试和严格 Clippy 检查，重建 Release 静态库后运行 Swift、AppKit、原生桥接与 FFI 测试。
- `swift test --package-path native -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors` 检查完整的 Swift 并发隔离。运行前先生成 Rust 静态库。
- `./scripts/test-scroll-browser.sh` 在本机 Chromium 中生成三类页面，逐像素核对 18 组固定轨迹并执行 Vision 配准测试。环境、性能和复现方法见[长截图测试说明](SCROLL-STITCHING.md)。
- `./scripts/test-scroll-live.sh` 在已连接的显示器上启动本地 WebKit 测试窗口，使用 ScreenCaptureKit 和实际会话检查连续性及断点恢复。
- AppKit 测试使用 `AppKitTestCase` 在首次合成按钮点击前处理一次启动事件。SwiftPM 的 XCTest 宿主没有应用主事件循环。独立的 AppKit 对照实验中，直接调用可见按钮的 `performClick` 可留下 448 字节的 HIToolbox 事件分配，正常事件循环及预处理启动事件的 XCTest 均未报告该分配。另有 96 字节源于 XCTest 为字号工具栏约束冲突解析调试符号，工具栏改为先测量按钮栈、再安装约束。两项检查均未使用泄漏过滤规则。
