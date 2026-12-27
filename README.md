# Etch

> 截图、标注与滚动长截图工作台，文字识别在本机完成。
> **Rust + GPUI** 跨平台预览版支持 macOS、Windows 和 Linux。macOS 稳定版保留 Swift / AppKit 与 Rust 架构。

[![Latest Release](https://img.shields.io/github/v/release/AuraStill/Etch?label=Latest&color=0f766e)](https://github.com/AuraStill/Etch/releases/latest)
[![License](https://img.shields.io/github/license/AuraStill/Etch?color=2563eb)](LICENSE)
[![macOS](https://img.shields.io/badge/macOS-13%2B%20(Apple%20Silicon)-1d4ed8)](https://github.com/AuraStill/Etch/releases)
[![Swift](https://img.shields.io/badge/Swift-6.0%20%2F%20AppKit-f97316)](#技术架构)
[![Rust](https://img.shields.io/badge/Rust-Stable%20StaticLib-b45309)](#技术架构)

## Rust + GPUI 桌面预览 3.0.0-rc.4

当前源码正在准备 RC5。正式版的证书、公证、升级身份检查和发布前验证见[分发指南](docs/GPUI-SIGNING.md)。下表对应已发布的 RC4。

[三端预览包与校验值](https://github.com/AuraStill/Etch/releases/tag/v3.0.0-rc.4) · [安装、权限与使用指南](docs/GPUI-QUICKSTART.md) · [实测数据](docs/GPUI-RC4.md)

| 平台 | 安装包 | 验证范围 |
| --- | --- | --- |
| macOS Apple Silicon | [磁盘映像](https://github.com/AuraStill/Etch/releases/download/v3.0.0-rc.4/Etch-Preview-3.0.0-rc.4-arm64.dmg) | 本地签名，已做双屏实测 |
| Windows x64 | [当前用户安装器](https://github.com/AuraStill/Etch/releases/download/v3.0.0-rc.4/Etch-Preview-3.0.0-rc.4-x64.exe) | CI 测试和打包，实机验收待完成 |
| Ubuntu 24.04 amd64 | [Debian 包](https://github.com/AuraStill/Etch/releases/download/v3.0.0-rc.4/Etch-Preview-3.0.0-rc.4-amd64.deb) | CI 测试和打包，X11、Wayland 实机验收待完成 |

Apple Silicon 用户可将 **Etch Preview.app** 与稳定版 **Etch.app** 并排安装。预览包为本地临时签名，尚未公证。更新后若同名开关已开启仍提示录屏权限，请按指南核对预览版的授权条目。

跨平台重构位于仓库根目录。运行 `cargo run --locked -p etch-desktop`，或在 macOS 上运行 `./scripts/build-gpui-macos.sh` 生成独立的 `target/release/Etch Preview.app`。首页点击「用示例练习全屏框选」可在不申请屏幕录制权限的情况下试用，点击右侧示例图可直接进入编辑器。

截图时优先定位指针所在屏幕。框选前按 `Tab` 切屏，拖出选区后可原地标注，按 `Enter` 复制或按 `E` 继续编辑。全局截图默认使用 macOS `⌥ 空格`，Windows 和 X11 使用 `Ctrl Shift 5`，首页更换成功后会记住所选预设。Wayland 需在首页启用并按系统提示授权。

框选后和独立编辑器都支持 `T` 写文字、`N` 拖出带引线的备注、`S` 连点编号。`Shift + Enter` 换行，`Enter` 完成输入。按 `V` 选中已有标注，双击可改字或为步骤补充说明。用 `[` / `]` 切换重叠标注，方向键微调，`Delete` 删除。编辑器平移使用 `G` 或鼠标中键。

- 框选后、开始标注前按 `L` 进入双向长截图。可以手动滚动，也可在支持的桌面选择自动方向。空格暂停，Enter 完成。macOS 可拖动浮窗顶部移动预览，按 `Esc` 或 `⌘W` 确认退出。空白首页与选区在同一屏幕时直接进入编辑，有打开的文档时另开窗口。练习模式下用 ↑ ↓ 模拟页面移动。
- 在框选、编辑器或钉图中按 `O` 识别文字。拖选、双击选词、回车校对。识别失败保留选区，按 `O` 重试，按 `Esc` 返回编辑。macOS 使用随包的 Vision 辅助程序，Windows 和 Linux 使用本机 Tesseract 与中英文语言包。识别前会额外遮住马赛克区域。
- 工具栏「调色」可调整色相、饱和度、亮度与透明度。「历史与设置」可以选择默认字号、保存目录，按需开启最近三张图片的本机历史，或从旧版目录导入并撤销导入。

macOS 的 DMG 打包命令是 `./scripts/package-gpui-macos.sh`。三端工作流和实机限制见[发布与验证说明](docs/GPUI-RC4.md#三端构建与发布)。本轮双屏首帧、快捷键、长图内存与 OCR 结果见[rc.4 验收记录](docs/GPUI-RC4.md)。早期增长原因和修复对照见[rc.3](docs/GPUI-RC3.md)与[rc.2](docs/GPUI-RC2.md)。工程边界和操作说明见[迁移计划](docs/GPUI-MIGRATION.md)。开发前请读[工程标准](.agents/skills/etch-desktop/SKILL.md)。下文介绍仍可独立构建与发布的 macOS 2.4.1 版本。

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
