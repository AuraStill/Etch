# Etch 2.0.1 原生架构设计文档

本文档面向参与 Etch 开发与代码审查的贡献者，详细阐述系统的进程模型、分层职责、核心数据流、跨语言内存所有权边界以及扩展点。

---

## 1. 设计目标与进程模型

Etch 采用 **单应用主进程 + 独立按需 OCR 子进程** 模型，摒弃 WebView/Electron/Tauri 运行时，消除跨运行时图像序列化开销：

- **主进程（`Etch.app`）**：Swift/AppKit 外壳 + 按需 SwiftUI 页面 + Objective-C 系统采集桥接 + 静态链接的 Rust 核心库（`libetch_core.a`）。
- **按需子进程（`EtchOCRHelper`）**：仅在用户点击「识别文字」时短暂启动，通过内存映射（`.mappedIfSafe`）读取 RGBA 像素并执行 Apple Vision 识别，结束后立即退出，保证主进程空闲时 **0 MB** Vision 内存常驻。

```mermaid
flowchart LR
    subgraph MainProcess["Etch.app 主进程 (单进程低内存)"]
        direction TB
        Shell["AppKit 菜单栏 & 生命周期<br/>AppController / HotKeyManager"]
        SwiftUI["按需 SwiftUI 页面<br/>HomeView / SettingsView"]
        Capture["采集编排层<br/>CaptureCoordinator / ScrollCaptureSession<br/>DelayedCaptureController / ScrollHUDController"]
        Editor["原生标注与输出层<br/>EditorWindowController / EditorCanvasView<br/>EditorBaseImageView / AnnotationRenderer / EditorOutput"]
        Pin["悬浮钉图层<br/>PinWindowController (2048px 缩略+分块)"]
        ObjC["Objective-C 原生支持 (CEtchNativeSupport)<br/>etch_capture.m / etch_overlay.m / etch_image.m"]
        Rust["Rust 静态核心 (etch-core)<br/>ffi.rs / AnnotationService / DownwardStitcher"]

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
| 应用编排 | `AppController.swift`、`HotKeyManager.swift`、`Persistence.swift` | 菜单栏入口、Carbon 全局快捷键、设置持久化、历史记录上限（3 条）管理与退出前采集会话清理 |
| 首页与设置 | `HomeView.swift`、`SwiftUIViews.swift` | 透底毛玻璃首页、历史缩略图异步加载、设置面板（快捷键实时预览、OCR 开关、色板管理） |
| 采集与长截图 | `CaptureCoordinator.swift`、`ScrollCaptureSession.swift`、`ScrollCaptureCommitPolicy.swift`、`ScrollCaptureVisionAlignment.swift` | 普通框选截图、60 FPS SCK 帧流消费、帧合并队列、自动滚动闭环与 Vision 恢复对齐 |
| 悬浮控制 HUD | `ScrollHUDController.swift`、`ScrollHUDLayout.swift`、`DelayedCaptureController.swift` | 长截图多屏智能避让浮窗（实时预览、自动滚动、黏性告警）与 3 秒倒计时毛玻璃浮窗 |
| 标注编辑器 | `EditorWindowController.swift`、`EditorCanvasView.swift`、`EditorBaseImageView.swift`、`EditorAnnotationOverlayView.swift` | 居中悬浮毛玻璃底栏、双层分离画布（分块底图 + 矢量标注层）、悬浮文字格式微条与多行自适应备注 |
| 渲染与样式 | `AnnotationRenderer.swift`、`AnnotationStyle.swift`、`AnnotationStyleInspector.swift`、`ImageZoomGeometry.swift` | CoreGraphics 实时绘制与导出光栅化（共享同一绘制逻辑，所见即所得）、样式检视器与缩放几何 |
| 输出与离线 OCR | `EditorOutput.swift`、`OCREngine.swift`、`PinWindowController.swift` | 统一的异步可取消输出流水线（复制/保存/钉图/OCR + 原子回滚）、内存映射 OCR 桥接与分块钉图 |
| 原生桥接 | `NativeSupport.swift`、`RustCore.swift`、`Models.swift` | 统一封装 C/ObjC 与 Rust FFI 调用、共享 `CGColorSpace.etchDeviceRGB` / `CGBitmapInfo.etchRGBA` |

### 2.2 Objective-C 系统能力层（`native/NativeSupport/`）

- `etch_capture.m`：
  - 单帧区域截图（WindowServer `OnScreenBelowWindow` + `SCScreenshotManager` 原子三态 `EtchScreenshotBox` 防超时泄漏）；
  - 60 FPS `SCStream` 窗口精准采集，通过 `SCStreamFrameInfoStatus == SCFrameStatusComplete` 过滤空闲/无效帧，并实现 `stream:didStopWithError:`；
  - `SCShareableContent` 分场景缓存策略（窗口采集绕过缓存防漏新窗口，显示器列表 5s TTL）；
  - `vImagePermuteChannels_ARGB8888` SIMD 加速 BGRA→RGBA，全局滚轮区域以 `os_unfair_lock` 同步保护。
- `etch_overlay.m`：
  - 全屏交互选区视图，内部通过 `CFDataCreate` + `CGDataProviderCreateWithCFData` 持有独立像素副本，消除悬垂指针隐患；
  - 支持 8 方向拖柄、方向键微调、`NSTrackingArea` 精准光标切换与长截图一键扩展高度。
- `etch_image.m`：
  - 使用 `ImageIO`（`CGImageDestinationCreateWithURL`）直接流式编码 PNG 到同目录临时文件后原子替换，避免超长图全量内存峰值；
  - 剪贴板输出通过 ImageIO 同时写入无损 PNG 与 TIFF。

### 2.3 Rust 静态核心库（`native/RustCore/src/`）

- `domain/annotation.rs` & `domain/color.rs`：不可变语义的标注领域模型、坐标/透明度边界校验、步骤编号连续压缩与重排算法。
- `services/annotation_service.rs`：快照式撤销/重做历史栈与批量改色。
- `services/stitch_service.rs`：增量向下拼接引擎（`DownwardStitcher`），包含扫描线快速平移、栈上零堆分配 `LumaStats` 行对比、固定顶栏/底栏检测、全重叠验证、128 MiB / 32,768px 预算上限与 2×2 零克隆预览采样。
- `ffi.rs`：C ABI 导出边界，全部入口经 `catch_unwind` 隔离 panic；使用 `checked_rgba_len` 防维度溢出；`etch_core_stitcher_push_owned` 通过 RAII `CMallocGuard` 严格使用 C `free` 释放外来堆内存，杜绝跨分配器 UB。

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
    participant Rust as DownwardStitcher (Rust)

    User->>Coord: 触发截图 (快捷键 / 首页)
    Coord->>Ovl: 立即显示全屏选区覆盖层
    Coord->>Cap: 等待 1 帧后抓取覆盖层下方画面 (OnScreenBelowWindow)
    Cap-->>Ovl: 回填冻结画面 (CFData 独立持有)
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
            Session->>Session: ScrollFrameBuffer 节流合并
            Session->>Rust: matchFrame(rgba) + 滚轮预期位移
            alt 正常匹配 / 确认
                Rust-->>Session: appended / pending + 2x2 实时预览
            else 跳跃失配
                Session->>Session: ScrollCaptureVisionAlignment 恢复位移估计
                Session->>Rust: appendWithDelta(frame, delta)
            end
        end
        User->>Session: 点击「完成」
        Session->>Rust: finish() 封口输出最终长图
        Rust-->>Coord: CaptureOutput -> 打开 EditorWindowController
    end
```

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
    Raster --> Save["ImageIO 暂存 .etch-*.png -> 原子提交"]
    Raster --> Pin["PinWindowController 分块悬浮钉图"]
    Raster --> OCR["写入临时 RGBA -> EtchOCRHelper (mmap)"]
    Output -- "用户点击取消 / 出错" --> Rollback["output.discard()<br/>清理暂存 PNG 与历史文件"]
```

---

## 4. 跨语言内存所有权边界

Etch 严格遵守 **单所有者（Single Owner）** 原则，禁止任何跨语言内存双重释放：

```mermaid
flowchart TD
    A["ScreenCaptureKit CVPixelBuffer (C 锁读)"] -->|"vImage 拷贝到 malloc 缓冲区"| B["EtchStreamFrameCallback (转移所有权)"]
    B -->|"Data(bytesNoCopy:deallocator:.free)"| C["Swift EtchImage"]
    C -->|"slice 只读借用 + Rust Vec 拷贝"| D["Rust DownwardStitcher"]
    D -->|"into_boxed_slice + mem::forget -> EtchNativeBuffer"| E["Swift RustBufferOwner"]
    E -->|"deinit 调用 etch_core_buffer_free"| F["Rust 分配器安全释放"]
```

| 边界方向 | 分配方 | 释放方 | 保障机制 |
| --- | --- | --- | --- |
| `etch_capture.m` → Swift | C `malloc` | Swift `Data(deallocator: .free)` / `etch_capture_result_free` | `EtchCaptureResult` 移交后立即清零原指针 |
| Swift → `etch_overlay.m` | Swift `Data` | ObjC `CFDataRef` 独立副本（`CGDataProviderRelease`） | ObjC 不借用 Swift 栈/临时指针 |
| C `malloc` → Rust (`push_owned`) | C `malloc` | Rust `CMallocGuard::drop` 调用 C `free` | 绝不把 C 指针交给 `Vec::from_raw_parts` |
| Rust → Swift (`finish` / `preview`) | Rust `Box<[u8]>` | Swift `RustBufferOwner.deinit` → `etch_core_buffer_free` | 零拷贝持有多兆字节长图直至 `CGImage` 销毁 |
| Swift → `EtchOCRHelper` | 临时文件 | `OCREngine` `defer` 删除临时文件 | 子进程只读 `.mappedIfSafe`，无管道死锁 |

---

## 5. 可扩展点

- **新增标注工具**：在 Rust `domain::Annotation` 与 Swift `EtchTool` / `Annotation` 同步添加枚举成员，并在 `AnnotationRenderer.drawAnnotation` 与 `AnnotationStyle` 补充绘制和默认样式即可自动获得撤销重做与导出支持。
- **更高帧率画布**：`EditorBaseImageView` 与 `EditorAnnotationOverlayView` 已彻底与业务文档解耦，可无缝替换为 Metal / `CAMetalLayer` 实现。
- **新增导出格式**：直接在 `etch_image.m` 复用 `encode_image_data(cgImage, uti)` 扩展 JPEG / WebP / HEIC。

---

## 6. 质量与测试体系

执行 `./scripts/test-native.sh` 会按顺序运行全量门禁：
1. `cargo fmt --check`：Rust 代码格式强制一致；
2. `cargo test`：37 项 Rust 单元测试（标注校验、历史栈、步骤排序、零堆分配拼接、FFI 溢出与安全释放）；
3. `cargo clippy --all-targets -- -D warnings`：Rust 零警告；
4. `cargo build --release`：产出最新 `libetch_core.a` 供 Swift 链接；
5. `swift test`（`-warnings-as-errors`）：91 项 Swift 单元测试与 AppKit UI 工作流测试（覆盖选区微调、长截图突发滚动、备注字号快捷键、底栏响应式、ImageIO 原子 PNG 覆写、钉图分块渲染、OCR 取消与异步回滚）。
