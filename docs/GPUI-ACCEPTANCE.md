# Etch Preview 3.0.0-rc.1 验收记录

> 本文保留 rc.1 的历史结果。当前安装、权限与实屏测量见[使用指南](GPUI-QUICKSTART.md)和[rc.4 验收记录](GPUI-RC4.md)。

2026-12-27 · Apple M4 · macOS 27.4 arm64 · Rust 1.101.0 · GPUI 0.3.0

这次把[迁移计划](GPUI-MIGRATION.md)的六个阶段集成到同一个候选版。保留 2.4.1 的构建和发布入口。预览版独立使用 `com.etch.screenshot.preview`，在本机生成安装包，不自动安装、替换旧版或发布。

## 直接试用

1. 打开 `target/release/Etch Preview.app`。首页「用示例练习全屏框选」只使用示例图，适合先熟悉操作。「框选截图」才会发起系统采集。框选前按 Tab 切屏，框选时拖动内部或八个调整点，空格移动工具栏。
2. 普通截图可就地画箭头、加文字或打码。退出文字输入后按 Enter 复制图片，成功后关闭截图层。按 E 保留可编辑标注，转入独立窗口。Command / Ctrl + P 钉图。复制失败时仍能编辑、重试或保存。
3. 长图在第一笔标注之前按 L 开始。真实场景请框住同一个滚动容器，至少 96 × 128 像素。练习中用 ↑ ↓ 或自动方向。用空格暂停，重叠不足时滚回上个位置。完成后开启独立长图编辑器，原工作台保留。未保存就关闭会询问。
4. 按 T 写文字、N 拖备注、S 连续编号。Shift + Enter 换行。按 V 选中，双击重新编辑，方向键微调。重叠时用 [ 和 ] 切换。点「调色」调节 HSB 和透明度，「应用」只改变本次颜色，「保存并应用」另写入本机色板，最多六种。
5. 选区、编辑器或钉图上按 O 识字。拖选字、双击词、单击行，↑ ↓ 换行，Enter 打开校对。识字模式的复制文字命令与复制图片命令分开。校对最多 4000 个 Unicode 标量，长段落可分段处理。Esc 先离开校对，再离开识字。
6. 「历史与设置」内调整本机历史、识字、字号和默认目录。默认不保存历史。开启后只在图片复制或保存成功时异步保存最近三张成品 PNG。重新打开的是已经合成的图像，不能拆回原先的文字或笔画。关闭记录不会清空原有条目。

## 实现与恢复边界

- [引擎](../crates/etch-engine/src/lib.rs)保存不可变图像快照，按变化范围更新图块，撤销不复制整张截图。RGBA8 单图上限为 128 MiB，最长边 32768 像素。纹理、编码、滚动匹配缓存、识字子进程和归档快照另占内存。
- [连续采集](../crates/etch-platform/src/scroll.rs)复用 Rust ScrollStitcher。后台线程独占采集与拼接状态，控制队列容量为 8，暂停、完成、取消在队列满时仍可进入。只排队一条进度，预览最多 360 × 320，更新间隔至少 115 ms。暂停后释放采样器，保留已经对齐的图像。空闲阻塞等待命令，关闭时唤醒并释放资源。
- 自动滚动只向选区中心确定的目标发送事件，约每 320 ms 一次。目标变化、权限不足或连续五步未延长时切回手动。匹配失败时保留有效区间。移动、断开显示器或撤销授权后需要检查系统返回，真实会话恢复仍待验收。预览优先放在空闲角落，放不下时尝试另一个显示器。
- [识字服务](../crates/etch-platform/src/ocr.rs)经匿名管道调用本机程序。[识别输入](../crates/etch-engine/src/lib.rs)仅含合成选区，透明底铺白，打码范围单独覆白。关闭或取消时终止请求，迟到结果不能覆盖新文档。整张纯色图直接返回未找到文字，Vision 也会跳过纯色分块。90 秒超时，结果最多 8 MiB。macOS 复用随包 Swift Vision 辅助程序。Windows 和 Linux 需要 PATH 中的 Tesseract 和 `chi_sim`、`chi_tra`、`eng` 语言包，系统缺组件时仍可编辑、保存。
- [本机数据](../crates/etch-platform/src/storage.rs)存放在系统本地数据目录下的 `com.etch.screenshot.preview/library-v1`。通过「从旧版数据文件夹导入」选择原有 `com.etch.screenshot` 目录。导入设置中的识字、颜色和有效保存目录，以及最近三张合规历史图。只读取由 UUID 推导出的普通文件，忽略索引内的任意图片路径。快捷键预设独立保存。重复导入不新增副本。撤销导入会恢复导入前快照并移除导入后新增的预览版历史，清空历史也会清除快照里的历史，两者都有确认。旧版数据和另存文件均保留。

## 验证范围

| 对象 | 实际运行 | 未覆盖或受限 |
| --- | --- | --- |
| 工作区 | fmt、全目标 Clippy、Debug 构建、39 项常规测试通过。另跑两个仅限 macOS 的测试 | 桌面采集专用测试单独保留 |
| macOS | 发布构建，应用和辅助程序签名校验，DMG 校验。内置图全屏框选、双向单步、自动向下、暂停、继续、退出确认、完成到编辑器。组字时 Esc 保留输入框，粘贴并提交白色文字后 Vision 校对区读回 `Etch 2026`，逐层退出，未保存关闭保护。应用退出已观察 | 无屏幕录制授权，未读取真实桌面。真实全局唤起、其他应用前台焦点、通用剪贴板、目标滚动与手动授权撤回、异倍率热插拔仍需受控桌面 |
| 独立系统测试 | 合成图含箭头、马赛克、文字、备注和步骤，裁出 1024 × 472，写入独立 NSPasteboard 后核对 PNG、TIFF。另一项由 Vision 识别 980 × 225 合成图中的数字，修复后复测耗时 14.97 秒，此前为 18.62 秒 | 后者是一次含准备的测试总时长，识别会有明显等待，后台可取消。未测跨应用实际粘贴时间 |
| Windows MSVC x64 | 引擎与平台目标 Clippy 通过。模拟 1920 × 1080、150% 右侧副屏。单独验证按键预设、全屏策略、负纵坐标、反向拖选、打码遮挡与无损回读 | 完整 GPUI 构建在本机缺少 `llvm-rc`。DXGI 区域采集及同步回退、置顶、托盘、安装卸载、跨应用粘贴需实机 |
| Linux X11 | 引擎 GNU x64 目标 Clippy。临时清单单独检查 X11、门户、托盘、窗口和定向滚动。模拟 1600 × 900、125% 左侧副屏，验证负横坐标及像素边界 | 缺少 Linux 交叉 C 工具链，未构建完整平台及 GPUI。窗口不提供 PID 或忽略合成滚动时使用手动模式。实测窗口管理器、剪贴板所有权与会话退出待办 |
| Linux Wayland | 模拟 1080 × 1920、200% 竖屏，验证全屏、门户快捷键、仅手动滚动、遮挡及 PNG 传输。共享屏幕期间复用采集会话，按源像素裁剪 | 门户选择、窗口定位和托盘由桌面支持情况决定。长截图默认先暂停，须确认浮窗移出选区，恢复后系统可能再次要求授权 |
| 通用交互 | [桌面模拟](../crates/etch-platform/tests/desktop_contract.rs)、[编辑测试](../crates/etch-engine/tests/editing.rs)、[工作流](../crates/etch-engine/tests/workflows.rs)、[队列与恢复](../crates/etch-platform/src/scroll.rs)、[迁移测试](../crates/etch-platform/src/storage.rs)，检查临时目录和内存数据，未导入真实历史 | 模拟复用实际几何、合成、识别遮挡、策略和编解码逻辑，不模拟系统驱动。未验证 Windows/Linux 的 Tesseract 进程，已测试 TSV 解析与选字 |
| 无障碍 | 检查过 macOS 辅助功能树中的工具按钮、色板滑块、校对输入框、暂停与继续。检查窄图和选区边界，修复长图预览遮盖底部按钮 | 完整键盘遍历、窄窗口、输入法候选定位、VoiceOver / Narrator / Orca、系统对比度仍需逐个平台检查 |

### 回放和旧版兼容性

- 旧版构建脚本已生成并校验 `native/build/Etch.app`。旧版 Rust 常规测试 72 项通过，Swift 常规测试 146 项通过。默认略过的 2 个 Rust 用例和 2 个 Swift 用例均另行执行。
- [本地网页压力测试](../scripts/test-scroll-browser.sh)在独立临时目录离线生成文档、重复列表和固定栏页面。每类 6 条固定轨迹和 60 条带折返、重复、跳帧的轨迹，共 [198 条逐行比对全部通过](evidence/gpui-rc/replay.csv)。每张 900 × 680 视口拼为 900 × 2080 的整页，与整页渲染核对。CSV 时间含文件解码和逐行检查，仅作回归证据。另测 1600 × 1200 两帧匹配为 4.139 ms，单次计时。旧版 Vision 正反向 48 像素位移恢复通过。
- 已用随包的 Vision 辅助程序测试 1300 × 2480 纯白图、简繁中文、英文、数字、跨块重复行和选字。首轮纯白图报错后增加纯色快速判断。之后与其他构建和回放并行时，带字样本也出现一次识别失败。隔离复测两次均通过，分别耗时 16.37 秒和 1.07 秒，未确定失败原因。此处统计整个测试用例，不能当成识字服务的延迟保证。

### 同机性能

[基准代码](../crates/etch-platform/examples/acceptance.rs)及[逐轮结果](evidence/gpui-rc/acceptance.csv)。Release thin LTO，单位毫秒。PNG 使用相同 3840 × 2160 RGBA8 渐变，在同一进程轮换调用 2.4.1 源码的 C 接口和候选版编码器。每个入口先预热 3 次，交替 5 轮。拼接使用 1280 × 3600 合成页，从中间开始向上再向下，间隔 135 行，每帧另送一次重复帧，4 个完整会话预热后每轮再跑 4 个会话。每次结束都逐像素核对整页。表中为各轮 P50 和 P95 的中位数。

| 测量边界 | 每轮样本 | P50 | P95 |
| --- | ---: | ---: | ---: |
| 2.4.1 PNG 接口，含返回缓冲释放 | 40 | 8.252 | 10.231 |
| 候选版 PNG 写入内存并释放 | 40 | 6.967 | 8.798 |
| 1280 × 900 移动帧交给拼接器，含反向和折返 | 120 | 0.140 | 5.715 |
| 同一画面的重复帧 | 120 | 0.101 | 5.617 |
| 生成不超过 360 × 320 的预览 | 120 | 0.301 | 0.557 |

PNG 入口的中位耗时降低约 15.6%，候选版第 4 轮 P95 达到 14.127 ms，波动仍在。[整个混合基准进程的峰值 RSS](evidence/gpui-rc/memory.txt) 为 489.0 MiB，含新旧编码、合成输入、重复帧和完整页比对，不能据此推算应用常驻内存。此次未测真实桌面采集、GPU 实际呈现、长时间空闲、全局按键到可交互首帧、复制到跨应用粘贴。旧版与新版比较限于共同编码工作，不能外推整条截图流程的加速比。

### 内存分项复测

把三个工作负载拆成独立进程后再采样。下列峰值包含构造样本，未开启 GPUI 窗口。

| 独立进程 | 峰值 RSS | 原始记录 |
| --- | ---: | --- |
| 旧版 4K 编码 | 44.16 MiB | [内存](evidence/gpui-rc/2.4.1_png.txt) · [计时](evidence/gpui-rc/2.4.1_png.csv) |
| 候选版 4K 编码 | 44.09 MiB | [内存](evidence/gpui-rc/rc1_png.txt) · [计时](evidence/gpui-rc/rc1_png.csv) |
| 连续 24 次双向拼接并校验 | 468.77 MiB | [内存](evidence/gpui-rc/scroll.txt) · [计时](evidence/gpui-rc/scroll.csv) |

拼接的 RSS 峰值值得继续关注。另用 macOS 分配器在每次会话完成和释放时采集[堆内存](evidence/gpui-rc/heap.csv)，对应[同轮计时](evidence/gpui-rc/heap-run.csv)。包含合成源图时，第一次和第 24 次会话释放后仍在使用的字节数分别为 18,553,024 和 18,555,328。释放合成源图后为 120,256 字节。两次会话之间未观察到大块存活分配持续增加。分配器在用字节数与操作系统 RSS 统计边界不同，未确定峰值来源，仍需在真实应用测量高分屏滚动、停流后常驻和 GPU 资源。

## 复现与打包

```sh
cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets -- -D warnings
cargo test --locked --workspace
cargo build --locked --workspace
cargo test --locked -p etch-platform --test desktop_contract
cargo build --locked --release -p etch-platform --example acceptance
target/release/examples/acceptance
# macOS 分开记录每个进程的 RSS，另外采集会话间的堆数据
for mode in 2.4.1_png rc1_png scroll; do /usr/bin/time -l target/release/examples/acceptance "$mode"; done
ETCH_BENCH_HEAP=1 target/release/examples/acceptance scroll
# macOS 上的两项合成图系统测试
cargo test --locked -p etch-platform annotated_selection_round_trips_on_private_pasteboard -- --ignored
cargo test --locked -p etch-platform vision_synthetic -- --ignored
./scripts/test-native.sh
./scripts/build-native.sh
./scripts/package-gpui-macos.sh
# 以下两项分别使用已打包的 OCR 组件和无界面的 Chromium
ETCH_OCR_HELPER_PATH="$PWD/target/release/Etch Preview.app/Contents/MacOS/EtchOCRHelper" \
  swift test --package-path native --filter testVisionRecognizesOfflineBilingualImageAndTileBoundary
./scripts/test-scroll-browser.sh --stress
cargo test --locked --release --manifest-path native/RustCore/Cargo.toml benchmark_large_frame_matching -- --ignored --nocapture
```

- [macOS](../scripts/package-gpui-macos.sh) 在 `target/release` 下生成 `Etch Preview.app` 和 `Etch-Preview-3.0.0-rc.1-arm64.dmg`。本机使用临时签名，已执行 `codesign --verify --deep --strict` 和 `hdiutil verify`。本次磁盘映像的 SHA-256 为 `de2a6534a107e4fce7754edbf109bbe807c8b2262e36d48be8b189782bccd6e2`。重新打包可能改变摘要。未使用开发者证书或 Apple 公证服务。
- [Windows](../scripts/package-gpui-windows.ps1) 在 Windows x64 和 NSIS 环境执行 `./scripts/package-gpui-windows.ps1`，生成当前用户安装器。可通过 `ETCH_WINDOWS_CERT` 指定本机证书指纹。
- [Linux](../scripts/package-gpui-linux.sh) 在 Debian 系且具备 dpkg-dev 的构建环境执行 `./scripts/package-gpui-linux.sh`，按实际 ELF 依赖生成 deb 包。图形与采集依赖见[三端工作流](../.github/workflows/desktop.yml)。本地 macOS 环境未生成 Windows 或 Linux 二进制包。远程构建结果以对应提交的 GitHub Actions 记录为准。
