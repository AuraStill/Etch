# Etch

处理 Etch 工程、产品交互或验收任务前，先从磁盘读取 [项目技能](.agents/skills/etch-desktop/SKILL.md) 和 [迁移计划与当前进度](docs/GPUI-MIGRATION.md)。每次上下文压缩后恢复工作、切换到新的实现或验收阶段时都重新读取这两份文件，并以最新用户要求及工作树为准。若环境没有自动发现技能，直接读取文件。

新桌面应用使用根目录 Cargo workspace。现有 macOS 版本在 `native/`，其 Rust 静态库保有独立构建目录。涉及旧版时查阅 [现有架构](docs/NATIVE-ARCHITECTURE.md) 和 [贡献约定](CONTRIBUTING.md)。阶段完成时更新迁移计划的验证记录，区分已通过和未实测的平台。
