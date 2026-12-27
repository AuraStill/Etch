# Etch Preview 3.0.0-rc.3 验收记录

2026-12-27，macOS 27.4 arm64，Apple M4。测试屏幕为 2560 × 1440 横屏与 1600 × 2560 竖屏，均为 2×、60 Hz。沿用[迁移计划](GPUI-MIGRATION.md)、[工程标准](../.agents/skills/etch-desktop/SKILL.md)和 [rc.2 基线](GPUI-RC2.md)。旧版 2.4.1 的发布入口保持独立。

## 连续长截图

### 两个可以独立复现的增长来源

**单帧截图。** 每次长图都先冻结一张屏幕图。没有编辑器或浮窗时，[旧单帧路径](evidence/gpui-rc3/sck-before-still.csv)连续 12 次，RSS 从 54.89 增至 210.28 MiB，平均每轮约 14.13 MiB，与 2560 × 1440 × 4 的 14.06 MiB 接近。[固定首帧只重启流](evidence/gpui-rc3/sck-before-fixed.csv)的 12 次增长合计 0.25 MiB。旧路径已配对释放 CGImage 和 CGContext。这一对照将增长定位在 ScreenCaptureKit 单帧取图及重绘路径，不能据此判定 Apple 内部哪个对象持有映射。

[原生桥接](../native/NativeSupport/etch_capture.m)在 macOS 15.2 起请求 CMSampleBuffer，固定 sRGB 及 BGRA 格式，和滚动流共用带步幅检查的 vImage 转换。只在复制期间锁定源缓冲，转换后解锁并释放采样，异步超时的迟到结果由原子状态拦截。旧系统兼容分支保持原样。两屏各三次在同一区域比较单帧及流首帧，逐通道平均绝对误差按三位小数均为 0.000，见[原始数据](evidence/gpui-rc3/displays.csv)。

[实机生命周期测试](../crates/etch-platform/tests/macos_scroll.rs)使用同进程 Release 平台层和生产工作线程，主屏取 1160 × 800。每轮释放图像和控制器，末轮多等 900 ms。表内为首轮与空闲时的 RSS，物理占用是系统计费的 physical footprint 增量。这个基准不含 GPUI。

| 操作 | 轮数 | 首轮 → 空闲 RSS，MiB | 物理占用增量，MiB |
| --- | ---: | ---: | ---: |
| [修复前，截图及启停流](evidence/gpui-rc3/sck-stream-before.csv) | 24 | 70.73 → 395.33 | +1.34 |
| [修复后，截图及启停流](evidence/gpui-rc3/sck-after-stream.csv) | 24 | 56.06 → 56.72 | +0.42 |
| [修复后，仅截图](evidence/gpui-rc3/sck-after-still.csv) | 12 | 40.80 → 41.20 | +0.31 |
| [修复后，交替向下和向上自动滚动](evidence/gpui-rc3/sck-local-auto.csv) | 12 | 62.67 → 63.19 | +0.30 |

带内存断言的最终 Release 再测全部通过。以下四项同时采用相同的编译部署目标与同一测试二进制。

| 最终复测 | 轮数 | 首轮 → 空闲 RSS，MiB | 物理占用增量，MiB |
| --- | ---: | ---: | ---: |
| [真实截图及启停流](evidence/gpui-rc3/sck-release-stream.csv) | 24 | 56.25 → 60.39 | +3.83 |
| [仅截图](evidence/gpui-rc3/sck-release-still.csv) | 12 | 40.84 → 41.30 | +0.34 |
| [固定首帧后启停流](evidence/gpui-rc3/sck-release-fixed.csv) | 12 | 59.84 → 63.53 | +3.67 |
| [双向自动滚动](evidence/gpui-rc3/sck-release-auto.csv) | 12 | 62.58 → 63.14 | +0.38 |

最终 24 轮的第 17 轮有一次约 3.6 MiB 的台阶，末 4 轮和空闲时 RSS 相同。未再出现每次截图都留下一帧的线性上涨。无法用有限轮数证明无限期稳定。

RSS 中含可回收映射，不能将差值当作节省了等量独占物理内存。采样在操作完成后，表中数字也不能作为峰值。回归断言从第 4 轮起算，空闲 RSS 增量须小于三帧或 24 MiB 中的较大值。该阈值用于拦截本次逐帧增长，不能排除更小、更慢的泄漏。

**长图浮窗。** [同机发布优化构建对照](evidence/gpui-rc3/panel-resources.csv)使用内置图和真实 GPUI 窗口，按辅助功能树操作。每轮从 490 × 310 走六步到 490 × 682，完成后回首页。使用系统 heap 的无内容模式统计对象，用 vmmap 获取分类汇总。只有对象数和容量进入仓库。

- rc.2 预热后有两套 GPUIView、CAMetalLayer 和 Metal 命令队列。再做 6 次各增至 8，单独框选后退出 4 次仍是 8。再开长图直接取消 3 次，各增至 11。这个增长不需要生成长图结果。
- [macOS 浮窗](../crates/etch-platform/src/capture.m)去掉重复的系统标题栏，保留普通钉图样式。[自绘标题](../crates/etch-desktop/src/scroll.rs)支持拖动，退出、Esc 和 ⌘W 走同一套确认流程。预热、完成 7 次、完成 13 次并额外取消 3 次，三个采样点均只有主窗口的一套资源。IOSurface 驻留均为 26.8 MiB。此轮隔离比较先于单帧采集层更新，练习无需真实采集。
- [可选 GPUI 基准](../crates/etch-desktop/src/soak.rs)直接驱动实体，未启用外部辅助功能交互。旧版在这条路径上也没有出现相同的大幅增长，因此保留上面的实际 UI 对照。新版[完整流程 60 轮](evidence/gpui-rc3/after-full.csv)，从第 4 轮到末次空闲，堆在用增加 0.23 MiB，RSS 增加 2.19 MiB。每轮只有主窗口，原图与纹理弱引用均失效。另跑[仅编辑](evidence/gpui-rc3/after-editor.csv)、[仅框选](evidence/gpui-rc3/after-overlay.csv)和[拼接中取消](evidence/gpui-rc3/after-step-cancel.csv)各 24 轮。

### 自动滚动与关闭

测试页只在自身应用内记录轮事件数量、窗口、坐标和位移。最初直接按 PID 投递，进程收到 5 次，窗口为空，页面收到 0 次。补上窗口编号后，窗口内位置仍落到 (−1, 721)。使用[目标窗口的实时边界](../native/NativeSupport/include/EtchNativeSupport.h)将桌面坐标转换为左下原点的窗口内位置，直接向已锁定的进程投递转换后的滚轮事件。检测到窗口或进程变化、无权限、目标位置无效时转手动，保留已拼接内容。

在测试页实测中心为 (338, 430)，连续 12 轮双向共 24 次滚动均进入页面，逐轮得到 1160 × 1056。手动滚动得到 1160 × 1440。新版发布包另测长图练习中 ⌘W 弹出确认、继续、暂停和恢复、完成并编辑及跨应用回读 490 × 682 的 PNG 与 TIFF。

### 验证中遇到的异常

两个独立测试进程并发采集时都发生过一次约 4 秒的单帧超时。生产截图入口已限制同一应用内单会话，专用实机用例串行执行。外部进程争用时的稳定性仍待观察。一次自动测试第 6 轮检查到覆盖不符合要求，保护逻辑中止该轮。重新核验后从第 1 轮开始重跑，不把中止数据计作通过。

## OCR

两类故障有独立证据。早期版本没有保留历史失败的错误域，因此无法将全部偶发失败追溯到同一原因。

1. **请求执行失败。** 在受限执行环境下，同一合成图首次执行 Vision 即收到 Foundation._GenericObjCError，错误码 0，强制 CPU 仍失败。相同检测副本移到系统服务可用的环境[连续成功 3 次](evidence/gpui-rc3/vision-normal.csv)。该错误域不能证明特定权限缺失。[对照结果](evidence/gpui-rc3/vision-restricted.csv)中，旧版通用退出码 6 变为 7。[辅助程序](../native/Sources/EtchOCRHelper/main.swift)为失败片重建请求，至多补试一次。仍失败时[应用](../crates/etch-platform/src/ocr.rs)说明系统服务未返回结果，不再误导用户安装语言包。[故障注入](evidence/gpui-rc3/vision-final-faults.csv)覆盖普通 Vision 执行错误和该桥接错误，两次均失败时分别返回 5、7，均输出 0 字节。构建时也改为原子替换辅助程序，避免运行期间读到部分文件。
2. **正常返回空结果。** [同一输入交替测试](evidence/gpui-rc3/matrix-paired.csv)中，旧版通过 21/25。失败的宽度包含 2560 和 5120，文字靠上，深浅背景均有。仅对宽度至少 2048 且未得有效文字的分片去掉上下整行空白，保留 64 像素边距，再按 1280 像素宽、左右各 256 像素上下文复查，跳过纯色带。通过原图坐标、中心归属和重叠判定合并，不改变有结果的常规路径。新版和[最终包](evidence/gpui-rc3/matrix-final.csv)均通过 25/25，检查目标编号、位置和无重复行。已有部分文字时不强制重扫，未覆盖全部字体和复杂版面。

[第一轮 24 次](evidence/gpui-rc3/vision-24.csv)和[最终包 48 次](evidence/gpui-rc3/vision-final-48.csv)中，每次独立启动 Vision 进程，识别 1300 × 2480 合成图，检查简繁中文、英文、编号和两条纵向接缝共七个目标均恰好出现一次。从进程启动前到读取结果并等待退出，按最近秩统计 P50 / P95。第一轮为 473.12 / 537.90 ms，首次达 14.42 s。最终包为 524.75 / 571.68 ms，最大 575.31 ms。不能用热态样本代表首次系统模型加载时间。25 组交替样本旧版为 247.87 / 418.27 ms，新版为 261.52 / 387.27 ms，含旧版快速返回空结果的样本。

## 回归与边界

- 根工作区格式、全目标 Clippy 严格检查、构建、[45 项常规测试](evidence/gpui-rc3/workspace-tests.csv)通过。另单独运行 8 项 macOS 系统测试，含 Vision、隔离粘贴板、双屏截图与首帧、手动滚动和四组内存测试。旧版 Rust 74 项与 Swift 146 项常规测试、Vision 已知位移、双语跨片和[离线网页 198 组回放](evidence/gpui-rc3/replay.csv)通过。保留旧版可独立构建、签名。
- 最终应用从专用测试页粘贴 1180 × 516 合成图，实测识别、进入校对、分层退出、再次识别并取消、添加步骤、双击编辑说明、保存后重开。当前输入法逐键输入拼音，空格提交中文候选并保持编辑态，回车确认后复制 1180 × 516。没有穷举其他输入法或候选窗口位置。
- 测试进程已获系统录屏与投递权限，独立应用在受保护的测试画面上触发截图仍显示需要屏幕录制权限。给独立应用授权后，还需物理键盘从外部应用唤起、真实框选到标注复制、焦点归还、独立应用的自动滚动及撤权恢复。真实异倍率热插拔、VoiceOver 全程朗读、早期 macOS 兼容路径、正式证书及公证仍待验证。没有修改系统隐私设置。
- Windows MSVC 引擎、平台层及 Linux GNU 引擎通过目标 Clippy。Linux 的窗口、托盘和快捷键模块单独检查。混合倍率、屏幕变化和失败降级用模拟测试。Windows 与 Linux 实机和完整 GPUI 安装包按计划后置。

## 复测方法

```sh
cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets -- -D warnings
cargo test --locked --workspace
cargo clippy --locked -p etch-desktop --all-targets --features soak -- -D warnings
cargo run --locked --release -p etch-desktop --features soak -- --soak full 60
./scripts/test-native.sh
./scripts/test-scroll-browser.sh --stress
./scripts/package-gpui-macos.sh
./scripts/test-gpui-vision.sh 48
```

在允许真实采集与滚动的专用桌面运行 `./scripts/build-gpui-test-scene.sh` 并打开 `target/rc2/Etch Test Scene.app`，核对所有显示器均被覆盖，F 激活，Esc 退出。下列自动滚动测试实际滚动测试页，手动测试启动后在主屏向下滚动，保持画面重叠。同一测试桌面不要并行启动多个采集用例。通用剪贴板验证另行选择测试图执行，命令本身不读写通用剪贴板。

```sh
cargo test --locked -p etch-platform authorized_desktop_to_private_board -- --ignored --nocapture
cargo test --locked -p etch-platform controlled_manual_scroll -- --ignored --nocapture
MACOSX_DEPLOYMENT_TARGET=13.0 cargo test --locked --release -p etch-platform --test macos_scroll -- --ignored --nocapture --test-threads=1
```

安装包为本机临时签名版本，应用与辅助程序通过签名检查，磁盘映像通过 hdiutil 校验。路径 `target/release/Etch-Preview-3.0.0-rc.3-arm64.dmg`，SHA-256 为 `1ab9521a87b01cc46258efa8fc118f2f9e79c0e867fed6242badb224f00e6588`。重打包会改变摘要，也可能需要重新授权。
