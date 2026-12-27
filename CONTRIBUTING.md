# 参与贡献 (Contributing to Etch)

欢迎向 Etch 提交 Issue、功能建议和 Pull Request！在开始编码前，请阅读以下开发指南。

根目录 Rust + GPUI 桌面预览版的开发与验收见[迁移计划](docs/GPUI-MIGRATION.md)和[项目技能](.agents/skills/etch-desktop/SKILL.md)。以下约定适用于现有 macOS 版本及其共享核心。改动共享核心时同时执行两套回归。

## 1. 本地开发环境

- **macOS 13+**（Apple Silicon）
- **Xcode**（包含 Swift 6 工具链）
- **Rust stable**（通过 [rustup](https://rustup.rs/) 安装，需包含 `rustfmt` 与 `clippy` 组件）

## 2. 克隆与验证基线

```bash
git clone https://github.com/AuraStill/Etch.git
cd Etch
./scripts/test-native.sh
```

所有变更在提交 PR 前必须通过 `./scripts/test-native.sh`（0 警告、0 失败）。

## 3. 架构约定与代码规范

- 请先阅读 [docs/NATIVE-ARCHITECTURE.md](docs/NATIVE-ARCHITECTURE.md) 了解模块边界与跨语言内存所有权规则。
- **Rust (`native/RustCore/`)**：
  - 提交前运行 `cargo fmt --manifest-path native/RustCore/Cargo.toml`；
  - 严禁触发 `cargo clippy --all-targets -- -D warnings` 警告；
  - FFI 边界必须做空指针、整数溢出检查并用 `catch_unwind` 隔离 panic；禁止跨分配器释放内存。
- **Objective-C (`native/NativeSupport/`)**：
  - 开启 ARC 与 `-Werror=unguarded-availability-new`；
  - 异步回调向调用方交接 `CGImageRef` / 像素缓冲时必须确保超时或失败路径零泄漏。
- **Swift (`native/Sources/EtchKit/`)**：
  - 开启 `-warnings-as-errors`；
  - 避免在生产路径引入强制解包（`!`）；
  - 渲染热路径留在 AppKit / CoreGraphics，SwiftUI 仅用于按需加载的首页与设置界面。

## 4. 提交 Pull Request 流程

1. 从 `main` 切出语义化分支（如 `feat/rounded-callout`、`fix/scroll-footer-trim`）。
2. 为新功能或 Bug 修复补充对应的 Rust 或 Swift 单元测试。
3. 运行 `./scripts/test-native.sh` 与 `./scripts/build-native.sh` 确认构建与测试全部通过。
4. 填写 PR 模板并说明改动动机、验证方式与（如有 UI 变动）前后截图。
