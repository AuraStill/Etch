# Etch

> 轻量、极速、原生美观的 macOS 截图、标注与滚动长截图工作台。  
> 基于 **Swift / AppKit + Objective-C (ScreenCaptureKit / ImageIO) + Rust** 原生架构。识别在本机按需运行，完成后退出辅助进程。

[![Latest Release](https://img.shields.io/github/v/release/AuraStill/Etch?label=Latest&color=0f766e)](https://github.com/AuraStill/Etch/releases/latest)
[![License](https://img.shields.io/github/license/AuraStill/Etch?color=2563eb)](LICENSE)
[![macOS](https://img.shields.io/badge/macOS-13%2B%20(Apple%20Silicon)-1d4ed8)](https://github.com/AuraStill/Etch/releases)
[![Swift](https://img.shields.io/badge/Swift-6.0%20%2F%20AppKit-f97316)](#技术架构)
[![Rust](https://img.shields.io/badge/Rust-Stable%20StaticLib-b45309)](#技术架构)

---

## 核心特性

- **极速框选截图**：交互覆盖层即时响应，支持 8 方向精准拖柄、方向键微调（`1pt` / `⇧ 10pt`）、双击或回车确认。
- **双向长截图** 支持从页面顶部、底部或中间开始，向上或向下滚动，也可以中途折返。支持自动滚动、固定栏去重和多屏预览。
- **原生标注与人体工学文字编辑**：
  - 10 种工具：`选择 (V)`、`矩形 (R)`、`箭头 (A)`、`画笔 (P)`、`荧光笔 (B)`、`文字 (T)`、`备注 (N)`、`步骤 (S)`、`马赛克 (M)`、`聚光 (H)`。
  - 备注/文字编辑支持**实时悬浮格式条**（`A− / 字号 / A+ / 完成`，不抢占输入焦点）、`⌘±` 实时调字号、多行自动增高、中文输入法安全 `Esc` 保护与连续创建。
  - 工具栏随窗口宽度调整，窄窗也能直接复制、保存、钉图和切换颜色。样式检视器支持自定义色板、HSB、不透明度和字号线宽调节。
- **全功能输出与本地离线能力**：
  - 一键复制（无损 PNG + TIFF 双格式，写入剪贴板后异步归档）、原子流式保存 PNG、悬浮钉图（支持长图分块缩放与拖拽）。
  - 开启「设置 → 本地文字识别」后，在编辑器或钉图上拖选简繁中文、英文、数字和常用标点。双击可选英文单词或连续数字，三击选整行。点「识别文字」可校对全文，再复制选区或全部内容。
  - 延迟 3 秒倒计时截图、最近 3 张本地历史记录快速二次编辑。

---

## 技术架构

```mermaid
flowchart TB
    subgraph UI["Swift / AppKit + SwiftUI 交互层 (EtchKit)"]
        App["AppController<br/>菜单栏 / 快捷键 / 窗口编排"]
        Home["HomeView & SettingsView<br/>按需加载 SwiftUI 页面"]
        Coord["CaptureCoordinator<br/>普通截图与选区编排"]
        Scroll["ScrollCaptureSession<br/>60 FPS 帧缓冲 / 自动滚动 / Vision 恢复"]
        HUD["ScrollHUDController & DelayedCaptureController<br/>悬浮毛玻璃进度与倒计时"]
        Editor["EditorWindowController & EditorCanvasView<br/>分块画布 / 悬浮格式条 / 异步导出"]
        Pin["PinWindowController<br/>长图分块悬浮钉图"]
        OCR["OCREngine<br/>临时文件内存映射桥接"]
    end

    subgraph Native["Objective-C 系统能力层 (CEtchNativeSupport)"]
        Cap["etch_capture.m<br/>ScreenCaptureKit / WindowServer / vImage"]
        Ovl["etch_overlay.m<br/>全屏选区覆盖层 /  owned CFData"]
        Img["etch_image.m<br/>ImageIO 流式 PNG / PNG+TIFF 剪贴板"]
    end

    subgraph Core["Rust 静态核心库 (etch-core)"]
        FFI["ffi.rs<br/>C ABI 边界 / 异常隔离 / CMallocGuard"]
        Ann["AnnotationService<br/>文档校验 / 撤销重做 / 步骤重排"]
        Stitch["ScrollStitcher<br/>双向行匹配 / 固定栏剔除 / 128MiB 预算"]
    end

    subgraph Helper["独立按需子进程"]
        OCRBin["EtchOCRHelper<br/>mappedIfSafe + Apple Vision"]
    end

    App --> Home
    App --> Coord
    App --> Editor
    App --> HUD
    Coord --> Scroll
    Coord --> Cap
    Coord --> Ovl
    Scroll --> Cap
    Scroll --> FFI
    Editor --> FFI
    Editor --> Img
    Editor --> Pin
    Editor --> OCR
    OCR -. "mmap RGBA 文件" .-> OCRBin
    FFI --> Ann
    FFI --> Stitch
```

完整分层设计、长截图状态机、内存所有权边界与扩展点详见 [docs/NATIVE-ARCHITECTURE.md](docs/NATIVE-ARCHITECTURE.md)。

---

## 下载与安装

前往 [Releases 页面](https://github.com/AuraStill/Etch/releases/latest) 下载最新的 `.dmg` 安装包（历史版本可在 [全部 Releases](https://github.com/AuraStill/Etch/releases) 下载），将 `Etch.app` 拖入 `/Applications` 文件夹即可。

> **首次打开说明（Gatekeeper）**  
> 当前安装包采用本地 ad-hoc 签名（暂未经过 Apple 公证）。若 macOS 提示“无法验证开发者”或“应用已损坏”，在终端执行一次：
> ```bash
> xattr -cr /Applications/Etch.app
> ```
> 然后重新打开 Etch，并在 **系统设置 → 隐私与安全性** 中授予：
> 1. **屏幕与系统音频录制**（截图与长截图必需）；
> 2. **辅助功能**（仅使用长截图「自动滚动」功能时需要）。

---

长截图可用滚轮、触控板或拖动滚动条。两栏预览中，左侧框出右侧放大的区域，随滚动方向切换到长图顶部或底部。若滚动过快，请退回上次的位置，慢慢滚过缺口。无法恢复时，点「完成」会保留已确认连续的部分并提示可能缺失。

在设置中点按色块可将它设为首选色，右键可移除。也可以在下方直接输入 1 到 18 个六位十六进制色值，用逗号分隔。保存后，新打开的编辑器会使用这套色板。

## 常用快捷键

首页右上角的齿轮可切换「水母与命令动效」和「扫描线」，点「全部设置」可调整截图偏好。动效默认跟随 macOS 的「减弱动态效果」，低电量模式下暂停。拖选水母画面可以生成临时预览，打开预览后可标注和导出。仅预览不会替换已有历史截图。

| 场景 | 快捷键 | 说明 |
| --- | --- | --- |
| 全局 | `⌥ 空格` | 唤起框选截图（可在设置中自定义） |
| 首页 | `Return` / `⌘,` | 框选截图 / 打开设置 |
| 首页 | `S` / `D` | 滚动长截图 / 延迟 3 秒截图 |
| 选区覆盖层 | `方向键` / `⇧ + 方向键` | 移动选区 `1pt` / `10pt` |
| 选区覆盖层 | `Return` / `Esc` | 确认截图 / 退出截图 |
| 标注编辑器 | `V / R / A / P / B / T / N / S / M / H` | 快速切换 10 种标注工具 |
| 标注编辑器 | `⌘Z` / `⇧⌘Z` | 撤销 / 重做 |
| 标注编辑器 | `⌘C` / `⌘S` / `Esc` | 未选中文字时复制整图 / 保存 PNG / 丢弃关闭 |
| 选择工具 `V` 或钉图 | `⌘C` / `⌘A` / `Esc` | 复制所选文字 / 全选图片文字 / 清除文字选区 |
| 钉图 | `⌥` 拖动 | 从文字上拖动窗口 |
| 标注编辑器 | `⌘+` / `⌘−` / `⌘0` / `空格拖拽` | 缩放画布 / 适应窗口 / 平移画布 |
| 备注 / 文字编辑中 | `⌘+` / `⌘−` / `⌘0` | 实时调整字号 / 恢复默认字号 |
| 备注 / 文字编辑中 | `⌘Return` / `Return` / `Esc` | 提交文字 / 换行 / 取消（保护输入法组字） |

---

## 从源码构建与测试

### 环境要求

- macOS 13 或更高版本（Apple Silicon）
- Xcode（含 Swift 6 工具链）
- Rust stable（含 `rustfmt`、`clippy`）

### 构建、测试与打包命令

```bash
# 运行完整严格测试（Rust fmt + clippy -D warnings + cargo test + Swift -warnings-as-errors）
./scripts/test-native.sh

# 浏览器逐像素回放及实际屏幕采集，环境要求见 docs/SCROLL-STITCHING.md
./scripts/test-scroll-browser.sh --stress
./scripts/test-scroll-live.sh

# 在 v2.4.0 标签下复现与 v2.3.0 的性能对比，使用离屏窗口和独立剪贴板
./scripts/benchmark-native.sh > /tmp/etch-performance.csv

# 构建并本地签名 native/build/Etch.app
./scripts/build-native.sh

# 生成发布镜像 native/build/Etch-2.4.1-arm64.dmg
./scripts/build-release.sh
```

---

[查看 2.4.0 与 2.3.0 的性能对比和测试方法](docs/PERFORMANCE-2.4.0.md)

## 目录结构

```text
Etch/
├── LICENSE                            # Apache-2.0 开源协议
├── README.md                          # 项目主页说明与快速上手
├── CHANGELOG.md                       # 版本变更记录
├── CONTRIBUTING.md                    # 贡献者指南与编码规范
├── SECURITY.md                        # 安全与隐私漏洞披露说明
├── docs/
│   ├── NATIVE-ARCHITECTURE.md         # 详细架构设计文档与 Mermaid 架构图
│   └── THIRD-PARTY-NOTICES.md         # 第三方开源协议声明（Snapzy BSD-3-Clause）
├── scripts/
│   ├── test-native.sh                 # Rust + Swift 全量严格测试脚本
│   ├── build-native.sh                # 构建并签名 Etch.app
│   └── build-release.sh               # 打包发布 DMG 安装包
└── native/
    ├── Package.swift                  # SwiftPM 包配置（CEtchCore / CEtchNativeSupport / EtchText / EtchKit / EtchApp / EtchOCRHelper）
    ├── Info.plist                     # macOS App 元信息与版本号
    ├── Resources/                     # 应用图标与资源文件
    ├── NativeSupport/                 # Objective-C 系统采集、选区覆盖层、ImageIO 导出
    ├── RustCore/                      # Rust 标注文档服务、增量长图拼接引擎、C FFI
    ├── Sources/
    │   ├── CEtchCore/                 # Rust C ABI 头文件与 modulemap
    │   ├── EtchApp/                   # 应用入口 main.swift
    │   ├── EtchKit/                   # 核心 Swift 业务、编辑器、长截图会话与 UI
    │   ├── EtchText/                  # 识别行、字符边界与阅读顺序
    │   └── EtchOCRHelper/             # 独立按需离线 OCR 子进程
    └── Tests/EtchKitTests/            # Swift 单元与 UI 工作流测试
```

---

## 本地数据目录

- 设置与历史记录：`~/Library/Application Support/com.etch.screenshot/`（历史最多保留 3 张）
- 长截图诊断与缓存：`~/Library/Caches/com.etch.screenshot/`
- 默认保存目录：`~/Downloads/`

## 开源协议与第三方致谢

本项目基于 [Apache License 2.0](LICENSE) 开源。

Etch 的长截图会话设计与部分对齐策略参考了开源项目 [Snapzy](https://github.com/duongductrong/Snapzy)（BSD 3-Clause），完整版权与许可声明见 [docs/THIRD-PARTY-NOTICES.md](docs/THIRD-PARTY-NOTICES.md)。
