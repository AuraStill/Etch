# Etch Preview 3.0.0-rc.4 使用指南

预览版提供 macOS、Windows 和 Linux 安装包。macOS 最低系统版本为 13，本轮实机环境为 Apple Silicon、macOS 27.4。Windows 和 Linux 已通过 CI 测试和打包，尚未完成实机验收。Etch 2.4.1 继续作为 macOS 稳定版。

## 安装与更新

从 [3.0.0-rc.4 发布页](https://github.com/AuraStill/Etch/releases/tag/v3.0.0-rc.4) 下载对应安装包和 `SHA256SUMS`。在同一目录中核对文件名和 SHA-256，核对失败时请停止安装。预览包尚未使用 Apple Developer ID、公证或 Windows 代码签名证书。

### macOS · Apple Silicon

```sh
grep 'arm64.dmg$' SHA256SUMS | shasum -a 256 -c -
```

打开 `Etch-Preview-3.0.0-rc.4-arm64.dmg`，将 Etch Preview.app 拖入「应用程序」，推出映像后启动。可以保留稳定版。若两个版本使用相同的全局键，请先退出其中一个或在首页更换预设。已装构建 12 且校验一致的 Mac 可以继续使用原安装和权限。

### Windows · x64

在 PowerShell 中运行以下命令，确认哈希与校验文件中对应行一致，再打开安装程序。应用安装在当前用户目录，从开始菜单启动，可在系统「已安装的应用」中卸载。

```powershell
Get-FileHash .\Etch-Preview-3.0.0-rc.4-x64.exe -Algorithm SHA256
Select-String -Path .\SHA256SUMS -Pattern 'x64.exe$'
```

### Linux · Ubuntu 24.04 amd64

```sh
grep 'amd64.deb$' SHA256SUMS | sha256sum -c -
sudo apt install ./Etch-Preview-3.0.0-rc.4-amd64.deb
```

安装后从应用菜单启动 Etch Preview，或运行 `etch-preview`。Wayland 的截图和快捷键受桌面门户与合成器支持情况影响。自动滚动不可用时可使用手动滚动。

Windows 和 Linux 的离线识字依赖本机 Tesseract。将 `tesseract` 加入 PATH 并用 `tesseract --list-langs` 检查 `eng`、`chi_sim` 和 `chi_tra`。修改环境变量后重新启动应用。

## 第一次截图

Windows 与 Linux X11 默认按 Ctrl Shift 5 截图，可改为 Ctrl Shift 6。Wayland 在首页申请全局键，按桌面环境提示完成。下文以 macOS 为例，Windows 与 Linux 的常用编辑组合键使用 Ctrl 代替 ⌘。


可以先选「用示例练习全屏框选」，无需读取桌面。正式截图时在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中允许 **Etch Preview**，较早系统中该项称为「屏幕录制」。仅自动滚动另需在「辅助功能」中允许同一应用。修改后完全退出预览版并重新启动。

在「历史与设置 → 检查录屏与自动滚动权限」可查看系统返回的状态。检查不会读取画面或发送滚动事件。在这里选择「授权自动滚动」可单独发起申请。框选长图时，首次点击「自动 ↑」或「自动 ↓」也会在未授权时提出申请。此时采集暂停，已拼接内容会保留。回到原页面后再点一次自动方向，或点「继续」手动滚动。

| 目标 | 操作 |
| --- | --- |
| 截图并复制 | 按 ⌥ 空格。框选前按 Tab 切屏，拖动选区后按 Enter 复制。按 E 转到编辑器 |
| 添加注释 | A 拖出箭头，T 输入文字，N 拖出带引线的备注，S 连点编号 |
| 编辑已有标注 | V 选择，双击文字、备注或步骤修改内容，方向键微调，⌘Z 撤销 |
| 拼接长图 | 框选后先按 L，再滚动目标页面或选择自动方向。空格暂停或恢复，Enter 完成。可在编辑器标注后复制 |
| 提取文字 | O 识别，拖选或 ⌘A 全选，Enter 校对，⌘C 复制选字。Esc 逐层退出，失败时按 O 重试 |
| 本地历史 | 从「历史与设置」按需开启最近三张，默认关闭。导入和撤销导入均保留旧版文件 |

## 常见情况

- **开关已打开，更新后仍提示未授权。** 本地签名随可执行文件的变化而变化，系统可能保留了旧签名的授权。先退出预览版，推出旧的安装映像，核对授权对象是当前安装路径。若保留多个相同应用标识的开发包，可先将不用的副本压缩归档并移出应用搜索范围，再选择需要运行的版本。如果仍失败，在对应权限列表中仅移除失效的 **Etch Preview** 条目，再用「＋」选取当前应用并启用。可用 ⌘⇧G 输入 `/Applications/Etch Preview.app`。不要移除正式版 Etch 或重置其他应用的权限。
- **热键不可用。** 在首页更换为 Ctrl Shift 5。更换失败会保留原有绑定，也可以使用首页的「框选截图」。
- **自动滚动暂停。** 先检查选区中心是否仍在原页面内。回到最后一段已拼接内容，保留上下两帧重叠后继续。无法恢复时点「完成」，保留已确认的连续部分。
- **回到旧版。** 退出 Etch Preview，打开原来的 Etch.app。预览版有独立的数据目录，移除预览应用不会清理原版的设置和历史。

[实测数据与限制](GPUI-RC4.md) · [迁移与开发](GPUI-MIGRATION.md) · [平台差异](GPUI-ACCEPTANCE.md)
