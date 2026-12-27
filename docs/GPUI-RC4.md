# Etch Preview 3.0.0-rc.4 · macOS 验收

2026-12-27，macOS 27.4（26D5036l），arm64，Rust 1.101.0。两块显示器均为 2560 × 1600、2×、60 Hz。本轮保留显示器接线，仅更新预览版的相关授权，专用测试程序覆盖两块屏幕，只在本地处理图像。验收数据只记录计数、耗时、尺寸与资源指标。

## 三端构建与发布

[PR #2 的检查记录](https://github.com/AuraStill/Etch/pull/2/checks)包括桌面工作区和独立原生套件。首次运行的 [Windows](https://github.com/AuraStill/Etch/actions/runs/52090733905/job/161068669468) 和 [Ubuntu](https://github.com/AuraStill/Etch/actions/runs/52090733905/job/161068669121) 均通过格式、Clippy、测试、Release 编译、打包与上传。两个 macOS 作业首次均在等待托管机器时取消，未执行代码。常规检查改用 macOS 26 Intel，手动触发工作流时可选 Apple Silicon。PR 更新和 main 推送分别验证。同一 PR 的过期运行自动取消。

| 平台 | 打包脚本 | 发布说明 |
| --- | --- | --- |
| macOS | `./scripts/package-gpui-macos.sh` | 产物架构跟随构建机。Apple Silicon 安装包采用本机预览签名，保留实测构建 12 |
| Windows x64 | `./scripts/package-gpui-windows.ps1` | NSIS 当前用户安装器，无需全局安装，未做 Authenticode 签名 |
| Ubuntu 24.04 amd64 | `./scripts/package-gpui-linux.sh` | dpkg 按实际 ELF 推导依赖，包内版本为 `3.0.0~rc4` |

[发布页](https://github.com/AuraStill/Etch/releases/tag/v3.0.0-rc.4)提供安装包和 SHA-256 校验清单。[使用指南](GPUI-QUICKSTART.md)列出安装步骤和 OCR 语言包。CI 的成功仅覆盖对应构建与自动测试，Windows、Linux 的实机交互仍需后续验收。

## 发布前复核

重装前对构建 10 重复验证。macOS 的录屏预检与显式申请在两次独立启动中都检查了同一条旧签名要求。系统记录的 CDHash 前缀为 `e4eae06a`，当时应用为 `cdf4573b`，系统对旧签名要求的匹配返回 −67050。当前应用的嵌套签名与磁盘映像完整性检查均通过。开发进程的录屏权限与预览版的授权分开计算。更新流程见[使用指南](GPUI-QUICKSTART.md)。

直接运行构建 10 包内的辅助程序，[72 轮连续识别](evidence/gpui-mac-authorized/ship-vision.csv)全部通过，耗时 P50 / P95 为 500.55 / 566.85 ms。[25 个矩阵样本](evidence/gpui-mac-authorized/ship-matrix.csv)全部命中，P50 / P95 为 288.09 / 335.05 ms。[故障注入](evidence/gpui-mac-authorized/ship-faults.csv)与前次结果一致。重跑工作区、原生版、私有粘贴板、Vision 和首帧测试，未发现新增失败。

已将同一标识的旧构建归档，使用校验过的 DMG 安装至 `/Applications/Etch Preview.app`。确认系统仅登记一个预览版路径。挂载内容与安装目录逐文件一致，嵌套签名和安装后 Vision 中英双语、分片边界用例通过。在独立目录仅用待提交文件离线构建，构建 10 的 45 项常规测试通过，构建 11 的 46 项常规测试也已通过。

### 构建 10 安装版实屏验证

- 在「应用程序」目录冷启动。当前构建的签名通过系统录屏授权匹配。测试程序位于前台，覆盖两屏并显示按键提示。只向测试程序发送显示提示的命令，随后由现场按键从其他应用唤起 Etch。观察到测试页失去焦点，Etch 显示「屏幕 1/2 · 拖动框选」。该轮没有向 Etch 发送模拟截图快捷键。
- 主屏拖选 1180 × 516，识别、全选、校对，三组中英文与数字标记各出现三次。两次 Esc 回到框选，按 A 绘制红色箭头，Enter 复制。截图层关闭，原测试应用在粘贴前已恢复前台。跨进程回读 PNG、TIFF，尺寸均为 1180 × 516，均有 1972 个红色像素。原图无红色。见[安装版记录](evidence/gpui-mac-authorized/installed.csv)。
- 另一次截图按 Tab 从主屏切至副屏再返回，框选 1160 × 800。未取得事件投递许可时点击自动滚动，目标页收到 0 次滚动，浮窗提供手动提示。手动向下滚动 3 次，页面累计位移 240 点，最终编辑器显示 1160 × 1280，与 2× 像素增量一致。

### 构建 11 权限修复

构建 10 在自动滚动时只做事件投递预检，失败时无法区分权限和目标窗口。构建 11 在「历史与设置」提供只读检查及独立的授权按钮。仅在明确选择自动滚动或请求授权时调用 `CGRequestPostEventAccess`。在自动滚动入口发现无权投递时，先停止取帧，保留拼接结果，授权后由用户决定是否恢复。练习模式、手动滚动、切换目标和权限失效不会触发后台授权或自动续滚。新增工作区测试检查触发条件和恢复行为。

[构建 11 故障注入](evidence/gpui-mac-authorized/b11-faults.csv)验证两类临时错误的单次恢复和持续错误的无输出退出。安装目录的辅助程序又在工作区并行编译期间跑完全部连续识别及尺寸矩阵。下表记录这次有额外负载的耗时，不能用于推断单次改动导致的性能变化。

构建 11 重新绑定辅助功能和录屏后，新进程检查两项均可用。实屏从主屏切到副屏再返回，执行识别、画箭头和回车复制，重新得到三组各 3 个标记、两种位图各 1972 个标注像素，测试应用在粘贴前已回到前台。构建 11 用定向自动化按键进入截图，构建 10 和 12 另有实体热键记录。

### 构建 12 末帧对齐修复

构建 11 安装后首次一直滚到页面尽头再反向滚回。两个方向分别收到 65 次定向滚动，包含边界处的无效滚动。测试页的最大位移为 3800 点，2× 屏幕上的 800 像素高选区应得到 8400 像素。两次都得到 8448 像素，复制和粘贴也保留了这个错误高度。

逐帧验证定位到第 60 次滚动。此前移动 3776 点，最后只余 24 点。视频样本的颜色舍入变化使多数行无法精确匹配，少量重复行支持错误的 96 像素位移。向下时 13 个移动候选中有 10 个支持错误值，向上时为 8 个中的 7 个。原逻辑只看这些匹配行的多数票和分布范围。

现在仅在支持位移的行数不足重叠区的 1/16 时，额外采样区域内确实发生变化的像素，最多验证 112 × 120 个位置。可比较像素达到 16 个时要求至少四分之三与预测位置相符。[两次错误候选的符合率](evidence/gpui-mac-authorized/alignment.csv)分别只有 1012/1967 和 991/2019。后续对比度匹配分别用 285 和 277 票确认正确的 ±48 像素位移。没有改变滚动步幅、采集频率或图像缩放。

[确定性回归](../native/RustCore/src/services/stitch_service/tests.rs)在旧逻辑上得到 96，修复后正反向各得到 48 像素的正确位移量。[受控实屏测试](../crates/etch-platform/src/macos.rs)使用真实屏幕和定向事件，两个方向均得到 1160 × 8400 像素，检查了每幅长图全部 48 条彩色分隔线的位置，间距均为 172 像素。测试不会保存截图。

### 最终安装版复验

构建 12 从「应用程序」冷启动，权限检查同时显示录屏和自动滚动可用。两个方向都从 1160 × 800 选区扩展到 1160 × 8400，独立测试页累计收到 130/130 个定向滚动事件。下滚结束后将整张长图复制到通用剪贴板，外部程序解码 PNG 和 TIFF 均为 1160 × 8400。再测 Tab 主屏到副屏再回主屏、框选、识别、校对、返回、画箭头、回车复制和焦点归还。两种格式各有 1972 个标注像素，三组识别标记各命中三次。见[安装版逐轮记录](evidence/gpui-mac-authorized/installed.csv)。

最后单独验证构建 12 的实体全局键。两块屏幕都由测试页覆盖，前台测试程序显示提示后，由现场按下 ⌥ 空格。测试页失去前台并关闭提示，预览版进入「屏幕 1/2 · 拖动框选」。这次没有向预览版发送模拟快捷键。完成 1180 × 516 框选、OCR 全选与校对、返回、箭头标注、回车复制，粘贴前测试页已重新获得焦点。两种位图的尺寸和标注像素数与上一次完全一致。

## 全局快捷键与交付

[原生热键](../crates/etch-platform/src/hotkey.m)沿用旧版 macOS 的 Carbon 独占注册。此前系统允许共享注册，另一个进程可以在 Etch 显示已绑定时取得独占权。现在先注册新组合，成功才切换。失败保留原绑定，过时通知按注册编号过滤，只处理按下。事件继续通过[容量为 1 的命令队列](../crates/etch-desktop/src/shortcuts.rs)进入工作台。Windows 沿用原后端。

| 独立进程尝试独占注册 | ⌥ 空格 | Ctrl Shift 5 |
| --- | --- | --- |
| 修复前，工作台显示默认键 | 可占用 | 可占用 |
| 关闭应用 | 可占用 | 可占用 |
| 最终包运行中 | 冲突 −9878 | 可占用 |
| 退出后 | 可占用 | 可占用 |

[系统返回值](evidence/gpui-mac-authorized/shortcut.csv)和[生命周期测试](../scripts/fixtures/HotkeyLifecycle.m)分别检查跨进程占用与内部处理。生命周期测试真实注册两个组合，直接向处理函数传入本进程内的事件记录，检查松键过滤、改键冲突、旧注册继续工作、重绑及退出清理。没有向系统注入实体按键。

- 最初在专用测试页前台显示实体按键提示后，观察到测试页失去焦点、旧候选包进入截图命令并显示录屏拒绝。不能据此确认按键来源。早期定向发给另一应用的自动化按键没有产生全局事件。最终通过安装版的现场测试补齐外部唤起。
- 独立包使用本地临时签名。重装前曾在屏幕录制检查时收到拒绝。以下受控进程和练习图结果与安装版实屏测试分开记录。开发包使用单独的标识和名称 Etch Preview Debug。
- 受控 GPUI 进程调用产品截图命令，经真正的屏幕采集、画布拖动处理、OCR 全选与退出、画箭头、复制、关闭框选窗。原始测试图无红色。外部 AppKit 程序分别解码通用剪贴板的 PNG 和 TIFF，两次均为 1180 × 516，两种格式均含 1941 个红色像素。第二次在进程退出前检查原前台进程恢复。复制命令到观测到成功提示为 16.69 ms，至检查焦点为 16.76 ms。单次轮询计时包含调度开销，未计入外部粘贴耗时。
- 独立包用内置示例完成全屏拖选、箭头和回车复制。构建 10 另从专用页面载入双语合成图，验证取消识别、立即重试、校对、退出、拖动画箭头与点击复制，外部程序读到两种格式各 960 个红色像素。见[逐次记录](evidence/gpui-mac-authorized/clipboard.csv)。

## 静止屏首帧

[修复前两个失败批次](evidence/gpui-mac-authorized/displays-before.csv)均在静止副屏等待首帧超过 4 秒。采样回调可能早于启动完成，过去会直接丢弃尚未启用回调时的帧。静止画面可能不再产生下一帧。[共用采集桥接](../native/NativeSupport/etch_capture.m)现在通过串行队列暂存至多一个最新完整样本，成功发布后再交付。启动失败、停止、替换及取消均释放引用。启动前不会访问外部接收端。

[双屏五批 30 次](evidence/gpui-mac-authorized/displays.csv)全部通过。单帧截图耗时 P50 / P95 为 61.75 / 167.96 ms，流启动至首帧为 56.44 / 66.46 ms，释放调用为 0.06 / 0.11 ms。输出区域 1024 × 640，逐通道平均绝对误差最高 0.061（0–255）。P95 按升序第 ⌈0.95n⌉ 个样本取值。以上时间不代表用户按键到可交互画面的延迟。另用[合成帧](../scripts/fixtures/FirstFrame.m)验证调用次序与缓冲释放，100 轮、700 个缓冲全部释放。

## 长截图内存

受控进程采用 Release 优化，编译时开启 `soak`。用专用测试页前台覆盖双屏，开始前及滚动期间检查覆盖。每轮冻结屏幕，选取主屏 1160 × 800，打开悬浮预览，交替向下和向上自动滚动。长图延伸至少 240 px 后结束，等待编辑器实际绘制图块，再回到首页。关闭 200 ms 后检查源图和纹理弱引用全部失效、只剩一个窗口，最后额外空闲 1 秒。

| 批次 | 滚动送达 | 第 4 轮 RSS | 最后空闲 RSS | 堆在用变化 | 最后空闲物理占用 |
| --- | ---: | ---: | ---: | ---: | ---: |
| [首帧修复前 24 轮](evidence/gpui-mac-authorized/live.csv) | 48/48 | 188.23 | 186.84 | +0.18 | 153.95 |
| [修复后 48 轮](evidence/gpui-mac-authorized/fixed.csv) | 96/96 | 182.84 | 183.78 | +0.16 | 136.58 |
| [测量版重编译 24 轮](evidence/gpui-mac-authorized/lifetime.csv) | 48/48 | 183.06 | 182.56 | +0.12 | 153.08 |

内存单位为 MiB，变化以第 4 轮为基准，沿用 [rc.3 口径](GPUI-RC3.md)。原始表以字节计，0 为首次操作前，最后一行为额外空闲。48 轮的堆预留从第 4 轮到最后保持 82.80 MiB。第 48 轮关闭后 RSS 为 188.84 MiB，空闲时降到 183.78 MiB。单独的[静帧回归](evidence/gpui-mac-authorized/still.csv)也通过了 12 轮。

最终 24 轮由 `/usr/bin/time -l` 记录[全程峰值](evidence/gpui-mac-authorized/scroll-summary.csv)，35.34 秒，RSS 最高 201.23 MiB，物理占用最高 262.92 MiB。48 轮中途用 vmmap 读取该进程当时累计的物理峰值为 264.3 MiB。两种内存指标口径不同，不能相加。预热后有小幅堆增长，但未复现每轮保留整帧或渲染窗口的现象。该负载测试的是反复启停和释放，不能外推为任意尺寸长图的内存上限。

另外对原独立 Release 包做 15 轮界面操作，使用内置示例的 490 × 310 选区，步进 6 次得到 490 × 682，关闭后确认放弃测试草稿。[每 100 ms 采样按秒汇总](evidence/gpui-mac-authorized/release-activity.csv)，峰值 RSS 139.39 MiB、物理占用 196.05 MiB。第 3 和第 15 轮的[对象检查](evidence/gpui-mac-authorized/release-objects.csv)均为 1 个 GPUIView、1 个 CAMetalLayer 和 1 个 Metal 命令队列，IOSurface 驻留均为 30.4 MiB。

在构建 11 安装版另做[连续 140 秒采样](evidence/gpui-mac-authorized/b11-memory.csv)。负载包含两次整页滚动、一次长图跨进程粘贴、切屏、识别和带标注复制，采样间隔约 100 ms，按秒汇总。采样 RSS 峰值 248.50 MiB、物理占用峰值 252.81 MiB，最后分别为 153.69 和 70.70 MiB。该批次早于末帧修复，不能用于判断修复后的长图高度。

构建 12 安装后从首页开始[每约 100 ms 采样 118 秒](evidence/gpui-mac-authorized/b12-memory.csv)，覆盖两次整页滚动和跨应用粘贴长图，随后切屏和识别。RSS 采样最高 304.92 MiB，物理占用最高 341.28 MiB。采样结束尚有操作进行，另在[回到工作台后复查](evidence/gpui-mac-authorized/b12-idle.csv)，RSS 降至 200.69 MiB，物理占用降至 130.91 MiB。仅余 1 个 GPUIView、1 个 CAMetalLayer 和 1 个 Metal 命令队列，IOSurface 驻留 30.4 MiB。这组操作包含 974 万像素长图的编辑、编码和粘贴，不能与短行程反复启停直接比较。

发布提交另测[连续 24 轮](https://github.com/AuraStill/Etch/releases/download/v3.0.0-rc.4/continuous-scroll-24.csv)，48 次滚动全部送达。第 4 轮至最终空闲的 RSS 从 183.84 降至 182.09 MiB，堆在用增加 0.12 MiB，预留保持在 82.80 MiB。全程 RSS 峰值为 201.08 MiB。

## 本地 OCR

| 包内辅助进程 | 1300 × 2480 跨片双语样本 | P50 / P95（ms） | 尺寸、字号、明暗与边界矩阵 | P50 / P95（ms） |
| --- | ---: | ---: | ---: | ---: |
| 原预览版 | [72/72](evidence/gpui-mac-authorized/vision.csv) | 449.75 / 505.35 | [25/25](evidence/gpui-mac-authorized/matrix.csv) | 309.42 / 384.82 |
| rc.4 构建 10 | [72/72](evidence/gpui-mac-authorized/rc4-vision.csv) | 463.43 / 497.96 | [25/25](evidence/gpui-mac-authorized/rc4-matrix.csv) | 282.04 / 359.87 |
| 构建 11 安装后，后台并行编译 | [72/72](evidence/gpui-mac-authorized/b11-vision.csv) | 552.21 / 818.18 | [25/25](evidence/gpui-mac-authorized/b11-matrix.csv) | 330.88 / 416.28 |
| 构建 12 安装后 | [72/72](evidence/gpui-mac-authorized/b12-vision.csv) | 465.43 / 531.63 | [25/25](evidence/gpui-mac-authorized/b12-matrix.csv) | 308.01 / 372.28 |

[构建 12 故障注入](evidence/gpui-mac-authorized/b12-faults.csv)仍符合单次重试和连续失败空输出的预期。包内辅助程序在 rc.4 的构建 9 至 12 间逐字节相同。测试核对指定标记及输出结构，不能推断所有文字准确率。旧包另测界面上取消并立即重试 6 次，构建 10 复验一次，三组标记每次各命中 3 处。此次未复现新的随机失败。

[原包](evidence/gpui-mac-authorized/faults.csv)与[修复版](evidence/gpui-mac-authorized/rc4-faults.csv)均对临时编译副本的中间分片注入 Vision 执行失败和通用桥接错误。首次失败只补试一次，补试成功时完整返回，连续失败时分别退出 5 或 7，输出 0 字节。相关历史根因及宽图空结果的处理见 [rc.3](GPUI-RC3.md)。

## 可重复检查

[工作区 46 项常规回归](evidence/gpui-mac-authorized/workspace.csv)、格式、严格 Clippy、带测量功能的 Clippy、Debug 与 Release 通过。另测私有粘贴板、真实 Vision 与 Swift 双语边界样本。旧版 Rust 75 项与 Swift 146 项常规测试通过，各自 2 项条件测试跳过，原版应用仍可独立构建。`./scripts/test-scroll-browser.sh --stress` 重跑 198 组网页轨迹并通过 Vision 位移检查。远程构建请查看对应提交的 GitHub Actions 记录。

```sh
cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets -- -D warnings
cargo clippy --locked -p etch-desktop --all-targets --features soak -- -D warnings
cargo test --locked --workspace
./scripts/test-gpui-first-frame.sh
ETCH_PACKAGE_DIRECTORY=target/rc4-final ./scripts/package-gpui-macos.sh
./scripts/test-gpui-vision.sh 72 "target/rc4-final/Etch Preview.app/Contents/MacOS/EtchOCRHelper"
```

仅在专用 macOS 桌面操作。先退出其他占用测试键的程序。关闭 Etch 时运行 `./scripts/test-gpui-hotkey.sh closed`，打开最终包后按所选预设运行 `default` 或 `alternate`，退出后再测 `closed`。脚本瞬时注册后释放，不写入用户快捷键配置。

```sh
./scripts/build-gpui-test-scene.sh
cargo build --locked --release -p etch-desktop --features soak
# 启动 target/rc2/Etch Test Scene.app，确认每块显示器都有测试页。
# 以下命令需已授权的测试进程，按顺序执行。主屏为 2×，测试页滚动起点为 0。
# 从专用测试页顶部开始，全程滚到末尾并返回，校验每条分隔线
cargo test --locked --release -p etch-platform --lib controlled_full_height -- --ignored --nocapture
cargo test --locked -p etch-platform authorized_desktop_to_private_board -- --ignored --nocapture
/usr/bin/time -l target/release/etch-desktop --soak protected 24
# 以下命令会用标注过的测试图覆盖通用剪贴板，仅在明确允许时运行。
target/release/etch-desktop --soak protected-copy 1
```

在专用测试页按 ⌘V 检查两种解码结果，Esc 退出。脚本不申请撤销授权，不接触系统权限数据库。未覆盖的桌面不得运行实屏测试。

## 交付边界

- 安装位置为 `/Applications/Etch Preview.app`，构建 12，标识 `com.etch.screenshot.preview`，CDHash 为 `6c7074bf57583aadaf64f01ed01899a9815dd06f`。DMG 的 SHA-256 为 `dce5882d593ec8b20535cebbb346bf3cc45aab8c50911edb8880501f420d5ff0`。已验证映像校验和、只读挂载后的嵌套签名、逐文件内容及 Applications 链接，已卸载。未做 Developer ID 签名与公证。
- 安装版系统录屏、外部热键、真实框选、复制归焦和手动长图已通过。重新绑定辅助功能后已验证安装版自动滚动。排查期间只对预览版清理失效的录屏条目，保留接线和默认发布入口。
- 按本次约定，异倍率显示器切换、断连和权限中断恢复采用模拟回归。Windows、Linux 真机后置。其他 macOS 版本与 VoiceOver 全程朗读不在本次实测结论内。
