# Etch 发布签名与升级验收

当前开发版本是 3.0.0-rc.5，构建 214。已发布的 [RC4](GPUI-RC4.md) 和 2.4.1 不变。发布者在受控签名机上使用审核过的提交，私钥留在钥匙串、硬件或签名提供程序中。PR 工作流不接入生产凭据，不发布正式包。

## 升级时的权限

macOS 用代码签名的指定要求（designated requirement，DR）识别不同版本的应用。临时签名可能以当前代码哈希作为身份，这解释了 RC4 更换构建后权限开关仍开启却不能使用的现象。相同文件名和路径不足以证明身份连续。参见 [Apple TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)。

| 用途 | 应用及位置 | macOS 标识 |
| --- | --- | --- |
| 本地调试 | Etch Preview Debug.app | `com.etch.screenshot.preview.debug` |
| 预览 | /Applications/Etch Preview.app | `com.etch.screenshot.preview` |
| 官网分发 | /Applications/Etch.app | `com.etch.screenshot` |

官网包沿用旧版 Etch 的标识，构建号超过 2.4.1 的 213。第一次从临时签名或预览身份切换到正式签名时，系统可能要求重新授权。后续固定发布渠道、团队和标识，使用系统生成的 DR，换证时验证新旧包彼此满足对方的要求。不要放宽 DR、修改隐私数据库或批量清除其他应用的授权。系统策略、用户撤权及系统定期确认仍可能触发提示。

用户升级前先退出应用，保留上一个已验证的包。替换「应用程序」中的同一应用，推出磁盘映像，从安装目录启动。在「历史与设置 → 检查录屏与自动滚动权限」检查两项状态。首次截图按需允许录屏，自动滚动才需要辅助功能。拒绝时仍可打开文件和手动滚动。若旧的临时签名条目无效，仅重新添加实际使用的应用。GPUI 沿用现有预览版的数据目录和快捷键设置，旧版数据可手动导入。预览版与分发版请勿同时写入资料库或争用快捷键。

## macOS 发布

准备 Rust stable、Python 3.9+、Swift 6、macOS SDK 及 Xcode 命令行工具。使用含私钥的 **Developer ID Application** 身份，Apple Development、Developer ID Installer 和临时签名不能替代。分别在 Apple Silicon 和 Intel 构建机执行。只在本机钥匙串配置公证凭据，交互输入敏感信息，不把密码写入 shell 历史、日志或仓库。

```sh
security find-identity -v -p codesigning
xcrun notarytool store-credentials EtchNotary
export ETCH_NOTARY_PROFILE=EtchNotary
export ETCH_SIGN_IDENTITY='<完整 Developer ID Application 名称或证书指纹>'
export ETCH_TEAM_ID='<10 位 Apple Team ID>'
```

第一次建立 Developer ID 分发基线时使用以下命令。首次模式无法验证临时签名到正式签名的授权迁移，需单独实测。签名基线建立后保留每个架构的上一版正式 DMG。

```sh
python3 -B scripts/macos_release.py check --first-signed-release
./scripts/package-gpui-macos.sh --distribution --first-signed-release
```

之后每次升级都应使用上次分发的原始签名包。挂载上一版 DMG，将路径改为只读挂载点的实际路径。

```sh
previous='/Volumes/Etch/Etch.app'
python3 -B scripts/macos_release.py check --previous-app "$previous"
./scripts/package-gpui-macos.sh --distribution --previous-app "$previous"
```

脚本先核验钥匙串身份、Team ID、公证配置、旧版签名和构建号。按内到外顺序签署 OCR 助手及主应用，要求 Hardened Runtime 和安全时间戳。归档应用交给 Apple，接受后附加票据，再签署并提交 DMG。只读挂载最终映像，验证内部签名、票据、Gatekeeper 和可用时的 `syspolicy_check`。任何一步失败停止。成功结果位于 `target/distribution/<版本>/`，JSON 记录提交 ID、构建、架构、升级检查结果及最终 SHA-256。普通打包命令仅输出预览包。

如被拒绝，在签名机运行 `xcrun notarytool log <提交ID> --keychain-profile EtchNotary`，检查错误后重新构建。签名与票据完成后不再修改包内容。详见 [Apple 公证要求](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution) 和 [公证流程](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)。

## Windows x64 发布

需要 PowerShell 7、Rust MSVC、Windows SDK x64 SignTool、NSIS 3.08+。使用当前用户证书库中具备代码签名用途、可信链及可用私钥的证书。硬件或云提供者需要向此环境提供兼容的证书和密钥接口。指纹仅用于选定证书，文件摘要和 RFC 3161 时间戳摘要使用 SHA-256。签名服务地址由发证机构提供。

```powershell
Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert
$env:ETCH_WINDOWS_CERT = '<40 位证书指纹>'
$env:ETCH_WINDOWS_TIMESTAMP_URL = '<发证机构的 RFC 3161 服务地址>'
./scripts/sign-gpui-windows.ps1 -Check
./scripts/package-gpui-windows.ps1 -Distribution
```

脚本只签署暂存副本，保留 Cargo 缓存。依次处理主程序、NSIS 嵌入前的卸载程序、最终安装器。每次签名后核验信任、证书指纹及时间戳。缺少凭据、时间戳失败或签名不受信任都会终止。输出 `target/distribution/<版本>/Etch-<版本>-x64.exe`。参考 [Microsoft SignTool](https://learn.microsoft.com/en-us/windows/win32/seccrypto/signtool) 与 [NSIS 编译命令](https://nsis.sourceforge.io/Docs/Chapter5.html)。

## 发布前复核

- 将 Cargo 工作区版本和锁文件同步到目标版本，每次分发递增 `workspace.metadata.distribution.build`。含 `-rc.` 的版本仅作候选版。核对 CI、目标提交和产物，验收后再发布。
- macOS 在两版安装包上运行 `python3 -B scripts/macos_release.py upgrade --previous-app <旧版.app> --new-app <新版.app>`。保留授权原位升级，重新启动再检查录屏、辅助功能、实体快捷键、框选、标注、复制、滚动和 OCR。记录系统版本、团队、构建号和是否弹窗。DR 通过无法替代实机验证。
- Windows 托管 CI 在临时目录生成测试签名、安装并卸载，核对解包后的签名。测试凭据不加入受信根，不随安装器上传。正式签名机需另验可信发布者和时间戳。Windows、Linux 实机验收后置。
- 仅对最终安装包生成 SHA-256，校验公开下载及发布说明。普通 CI 的预览构件不得作为正式签名包。签名、公证和升级实测记录不全时，保留当前稳定通道。
