# GitScope

在 Mac 菜单栏跟随本地 Codex 会话并查看 Git 工作树状态。使用系统 Git 和 SQLite。产品范围及验收标准见[原始交付方案](docs/GitScope-macOS-交付方案.md)。

工程面向 Apple Silicon。使用 Xcode 构建，入口位于 src/，测试位于 tests/，构建脚本位于 scripts/。tmp/ 与 outputs/ 分别存放过程文件及本机交付物，不纳入版本管理。
