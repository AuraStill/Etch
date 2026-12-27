# Etch Preview 3.0.0-rc.2 验收记录

2026-12-27，Apple M4，macOS 27.4 arm64，Rust 1.101.0，Swift 6.4.4。沿用[迁移计划](GPUI-MIGRATION.md)和[工程标准](../.agents/skills/etch-desktop/SKILL.md)。本轮保留原版 2.4.1 和 [rc.1 记录](GPUI-ACCEPTANCE.md)。尚未切换正式发布入口。

## 本地识字

- [识别输入](../crates/etch-engine/src/lib.rs)仅在原图无标注、全图且不透明时共享像素。其余情况按选区合成，覆盖马赛克并将透明像素铺白。不同窗口在生成输入前异步排队。关闭、取消或重新发起都会使原任务失效。
- [Vision 辅助程序](../native/Sources/EtchOCRHelper/main.swift)保持系统默认加速。每片独立请求，遇到可恢复的 Vision 执行或资源错误时重建请求，仅重做失败片一次，系统支持时切到 CPU。所有分片成功才写出结果。整页纯色、全遮挡以及无字结果均有明确反馈。
- [Rust 服务](../crates/etch-platform/src/ocr.rs)对异常退出或损坏的 Vision 返回数据最多再启动一次进程，两次共享 90 秒上限。主动取消、无字、缺少组件、输入错误和超限结果不会自动重试。输出上限 8 MiB。长图按行顶端和前缀最大下边界检索，绘制仅考虑可见纵向范围。空间索引与阅读顺序分离，重叠行、多列点选对照穷举结果。
- [识字交互](../crates/etch-desktop/src/reader.rs)显示等待、识别和首次加载提示。失败后保留选区，用 O 或回车重试。Esc 先退出校对，再退出选字。浮动工具栏根据选区位置避让。步骤、备注、长图状态和错误可通过 macOS 辅助功能树检查。

### 稳定性证据

[合成样本](../scripts/fixtures/OCRProbe.swift)为 1300 × 2480 RGBA，覆盖简繁中文、英语、小数、编号、两条拼接边界和末行。逐次启动进程，从启动前计时至读取完毕并等待进程退出。七个目标片段必须各出现一次，统计文件不记录识别内容。以最近秩计算 P95。

| 工作负载 | 成功 | P50 | P95 | 最大值 |
| --- | ---: | ---: | ---: | ---: |
| [第一组](evidence/gpui-rc2/vision-24.csv) | 24/24 | 524.81 ms | 560.68 ms | 15.32 s |
| [最终签名包](evidence/gpui-rc2/vision-final.csv) | 24/24 | 513.91 ms | 545.60 ms | 554.37 ms |

[交替试验](evidence/gpui-rc2/vision-paired.csv)中，默认路径和强制 CPU 各通过六次，首次分别耗时 2.79 与 14.51 秒。首次加载明显波动。此次没有稳定复现上一版的随机失败，无法确定唯一根因或据此保证零失败。

[故障注入](../scripts/test-gpui-vision.sh)只改临时副本。中间分片首试失败时只触发一次备用请求，七个目标片段仍各出现一次。两次都失败时退出码 5，输出 0 字节，杜绝复制部分结果。见[第一轮](evidence/gpui-rc2/vision-fallback.csv)与[最终复测](evidence/gpui-rc2/vision-final-fallback.csv)。Rust 另测共享截止时间、永久错误、取消优先及重试次数。

## 长截图内存与速度

[拼接核心](../native/RustCore/src/services/stitch_service.rs)在扩容时按预算申请新缓冲，按逻辑顺序搬运双端队列中有效的两段。分配失败保留旧内容。预览对每列、每行复用四分位采样位置，直接读取原始像素，无需平整整张长图。新增环形跨界、超限及缩放逐像素回归。macOS 15 fps 采集队列从 8 帧降至 3 帧，消费者只保留一个待取样本。高帧率旧版不变。

[Release 基准](../crates/etch-platform/examples/acceptance.rs)使用 1280 × 3600 合成原图和 1280 × 900 视口。每进程 24 个会话，每个 30 次移动并各重复一次，先向上反向扩展，再向下返回，完成后与原图逐像素比对。首轮四个会话预热，其余五轮每项各 120 个样本。基线和最终版交替执行各三个独立进程，下表取 15 组分位数的中位数。

| 耗时，单位毫秒 | 基线 P50 / P95 | rc.2 P50 / P95 |
| --- | ---: | ---: |
| 反向与回滚帧 | 0.106 / 5.032 | 0.096 / 4.921 |
| 重复帧，含确认前一步 | 0.089 / 5.036 | 0.088 / 4.930 |
| 360 × 320 范围内的缩略预览 | 0.273 / 0.427 | 0.189 / 0.276 |

`/usr/bin/time -l` 进程峰值 RSS，三次取最大值，从 **468.61 MiB 降至 72.75 MiB，降低 84.5%**。这是独立拼接基准，包含样本生成，不含 GUI、屏幕采集、GPU、Vision 和剪贴板。

- 基线耗时 [1](evidence/gpui-rc2/profile-before-final-1.csv)、[2](evidence/gpui-rc2/profile-before-final-2.csv)、[3](evidence/gpui-rc2/profile-before-final-3.csv)，资源 [1](evidence/gpui-rc2/profile-before-final-1.txt)、[2](evidence/gpui-rc2/profile-before-final-2.txt)、[3](evidence/gpui-rc2/profile-before-final-3.txt)。
- 最终耗时 [1](evidence/gpui-rc2/current-final-1.csv)、[2](evidence/gpui-rc2/current-final-2.csv)、[3](evidence/gpui-rc2/current-final-3.csv)，资源 [1](evidence/gpui-rc2/current-final-1.txt)、[2](evidence/gpui-rc2/current-final-2.txt)、[3](evidence/gpui-rc2/current-final-3.txt)。
- [原分配策略](evidence/gpui-rc2/before-heap.csv)与[只更换扩容方式](evidence/gpui-rc2/after-heap.csv)在释放原图后堆在用均约 120 KB，RSS 差异仍存在。没有证据将旧版现象定性为存活对象泄漏。
- 用生产通道、工作线程、模拟位移与编辑器数据交接连续跑 [36 个会话](evidence/gpui-rc2/worker.csv)，每次 490 × 310 起步，六步后核验 490 × 682。第 2 至 36 次释放后堆在用 743,632 字节，末轮 RSS 13.69 MiB。此测试包含固定测试图，未显示窗口。

### 应用进程实测与保留问题

仅采样 EtchPreview 的 RSS 和 CPU，间隔约半秒。采样峰值会漏掉瞬态。没有计入其他进程，无法据此分摊系统和 GPU 资源。

[混合操作](evidence/gpui-rc2/ui-memory.csv)覆盖识字、标注、钉图、截图练习、长图编辑与关闭。[继续操作](evidence/gpui-rc2/ui-repeat.csv)时，单独退出框选 10 次，RSS 约从 186.7 到 187.3 MiB。完成长图后关闭独立编辑窗口 6 次，增至约 221.8 MiB。另做 4 次浮窗取消。

于是调整[窗口交接](../crates/etch-desktop/src/scroll.rs)。同屏空白首页直接接收长图，已有文档、设置或不同屏幕仍走独立窗口。关闭时主动取消后台图块并移除纹理。图标和示例图在应用内共享。首页和设置支持滚动，示例编辑入口支持键盘，窄屏压缩了工具栏间距。

[最终包复测](evidence/gpui-rc2/ui-final.csv)先预热一次，随后 12 轮在同屏工作台完成相同尺寸的练习长图并返回首页。初始 129.47 MiB，第 6 轮约 150.25 MiB，末尾空闲 165.48 MiB，采样最大 167.36 MiB，末尾 CPU 显示 0.0%。两轮的进程启动状态、窗口关闭路径不同，只作现场观察。**完整 UI 的驻留内存仍有累积，未证明达到平台期。** 需进一步使用 Instruments 区分系统窗口、纹理缓存和分配器驻留。

## macOS 实机与模拟范围

两台显示器都是 2×、60 Hz。真实采集只在授权的[合成测试画面](../scripts/fixtures/EtchTestScene.swift)覆盖下进行，不保存屏幕像素。独立测试先检查已有录屏权限和两块屏幕上方目标窗口的归属与覆盖范围。首次覆盖校验失败时测试停止，调整测试窗口后通过。

| 验收 | 实际结果 |
| --- | --- |
| [双屏冻结、采样和停流](evidence/gpui-rc2/displays.csv) | 授权的测试进程对 2560 × 1440 横屏、1600 × 2560 竖屏各做 3 轮。冻结耗时 55.98–169.04 ms，取流至首帧 45.82–58.58 ms。对比 1024 × 640 选区，平均通道绝对差 ≤ 0.175。停流调用返回耗时不等于系统释放全部显存的时间 |
| [真实手动滚动](evidence/gpui-rc2/manual.txt) | ScreenCaptureKit 与正式拼接线程处理 1160 × 800 的选区，预览高度依次 800、1120、1440，完成输出 1160 × 1440 |
| GPUI 练习画面 | 横、竖屏切换，矩形和箭头，回车复制，Esc 取消，焦点恢复，自动向下、反向单步、暂停、完成和关闭保护。另验证延迟截图取消 |
| 通用剪贴板 | 独立测试程序生成 1180 × 516 图，应用粘贴、识字、编辑步骤说明、备注、箭头、钉图，再跨应用解码 PNG 和 TIFF。另核对练习长图 490 × 868、竖屏框选 702 × 342、横屏框选 490 × 310。两种格式尺寸均吻合。最终剪贴板保留横屏测试图 |
| 独立包权限 | 预览包显示需在系统设置开启屏幕录制。未更改隐私权限。定向给 Etch 的快捷键能触发截图命令，定向给测试应用的按键没有触发全局监听。无法据此验证物理键盘的全局事件 |
| 中断模拟 | 注入拒绝、断开和不完整缓冲，确认错误反馈。模拟自动模式中途撤权后停止滚动，校验可保留已拼接行完成或在同一目标恢复。没有调整系统权限或物理拔线 |
| 待验证 | 独立包获授权后的真实热键至复制全链路、真实目标自动滚动、权限撤回、异倍率热插拔、VoiceOver 完整朗读、不同输入法候选窗及公证。辅助功能树可读与读屏实测分开记录。Windows 和 Linux 实机按计划后置 |

## 构建与复测

工作区格式、Clippy 严格检查、[44 项常规测试](evidence/gpui-rc2/workspace-tests.txt)和构建通过。4 项默认跳过的系统测试分别执行通过。旧版 Rust 74 项、Swift 146 项常规测试通过，另跑 Retina 大帧匹配、[198 组本地页面回放](evidence/gpui-rc2/replay.csv)、Vision 位移与双语识别。Windows MSVC 引擎和平台，Linux GNU 引擎及拆出的快捷键、托盘、窗口模块完成目标检查，模拟覆盖副屏比例、负坐标、竖屏和手动滚动。未构建完整 Windows、Linux GPUI 包，未触发远程 CI。

```sh
cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets -- -D warnings
cargo test --locked --workspace
cargo build --locked --release -p etch-platform --example acceptance
/usr/bin/time -l target/release/examples/acceptance scroll
ETCH_BENCH_HEAP=1 target/release/examples/acceptance scroll
target/release/examples/acceptance sessions
./scripts/test-native.sh
./scripts/test-scroll-browser.sh --stress
./scripts/package-gpui-macos.sh
./scripts/test-gpui-vision.sh 24
```

实机专用用例需先运行 `./scripts/build-gpui-test-scene.sh`，在专用桌面打开 `target/rc2/Etch Test Scene.app`。核对两屏全覆盖，F 激活，Esc 关闭。仅在允许覆盖通用剪贴板时用 ⌘C 生成测试 PNG，完成应用复制后在测试页按 ⌘V 检查两种格式。以下两项测试只用内存和独立粘贴板，第二项启动后在主屏测试页缓慢向下滚动，保留重叠。

```sh
cargo test --locked -p etch-platform authorized_desktop_to_private_board -- --ignored --nocapture
cargo test --locked -p etch-platform controlled_manual_scroll -- --ignored --nocapture
```

macOS 包为本机临时签名，已验证应用、辅助程序和 DMG。路径 `target/release/Etch-Preview-3.0.0-rc.2-arm64.dmg`。本次 SHA-256 为 `ca143dda07268b201ae918bca7ee5d41e30746385ba3b59342000ba38af09be3`。重打包后需更新摘要。
