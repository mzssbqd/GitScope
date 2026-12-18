<h1 align="center">
  <img src="docs/images/gitscope.png" width="100%" alt="GitScope · 切换 Codex 会话，菜单栏跟着换仓库。示例仓库 Aurora 有 3 个文件改动，领先上游 2 条提交。">
</h1>

<p align="center">
  <strong>macOS 14+　·　Apple Silicon　·　简体中文</strong>
</p>

<p align="center">
  <a href="#快速开始">快速开始</a> · <a href="#界面预览">界面预览</a> · <a href="docs/usage.md">使用指南</a> · <a href="#参与开发">参与开发</a>
</p>

**GitScope** 是一款原生 macOS 菜单栏应用。切换 Codex 本地会话时，它会定位对应的 Git 工作树。点开仓库名，就能看到当前分支、未提交的改动，以及离开这段时间新增了几条提交。

- **一个会话，多个仓库。** 前后端仓库在同一目录时，可以单选或整组查看。每条会话分别记住选择。
- **一个仓库，多个工作树。** 主工作树和独立工作树分开显示。在主窗口翻看其他仓库，菜单栏仍跟随原来的会话。
- **不用 Codex 也能用。** 添加本地项目，点图钉固定工作树。GitScope 只读查看 Git 状态和历史，无需模型密钥。

## 快速开始

准备一台运行 macOS 14 或更高版本的 Apple Silicon Mac，安装 Xcode，确认系统 Git 可用。下载或克隆源码后，在项目根目录运行以下命令。

```sh
scripts/build.sh release
open tmp/build/Build/Products/Release/GitScope.app
```

也可以在 Xcode 中打开 `GitScope.xcodeproj`，选择 **GitScope → My Mac**，按 ⌘R 运行。工程已包含在仓库中，无需安装 XcodeGen 或下载 Swift 包。当前构建使用本地 ad hoc 签名，未经 Apple 公证。

| 想做什么 | 第一次使用 |
| --- | --- |
| 跟随 Codex | 在 Codex 桌面端打开本地项目会话。能唯一定位时，菜单栏会显示仓库名。出现候选时，核对路径和分支后点「确认选择」。 |
| 手动查看 | 在 GitScope 中按 ⌘O，选择仓库或包含多个仓库的父目录。点图钉固定，点「恢复跟随」切回自动识别。 |
| 调整显示 | 按 ⌘, 打开「通用」，选择菜单栏或 Dock 入口、显示密度和浅色或深色外观。 |

默认显示的「最近会话」来自 Codex 最近记录的本地会话。开启「核对 Codex 窗口标题」并授予辅助功能权限后，只有唯一窗口标题与唯一会话名匹配时才显示「当前会话」。[查看识别依据与例外情况](docs/usage.md#会话识别)

## 界面预览

以下界面由 GitScope 在本地示例仓库中渲染。假设你刚从 `Atlas-work` 切回 `Aurora`，菜单栏显示 **`最近 Aurora •3 ↑2`**。

### 哪些改动还没暂存？

点「查看差异」，选中 `Timeline.swift`。右侧的「未暂存」显示刷新间隔从 300 秒改成了 60 秒。切到「已暂存」就能核对已准备提交的部分。这个文件同时出现在两种分类中，菜单栏的 `•3` 只把它算一次。

![浅色模式下，三个文件中有一个部分暂存。差异视图按新旧行号标出刷新间隔和判断条件的变化。](docs/images/changes.png)

### 离开期间，分支上多了什么？

点「提交图」，可以看到合并 `feature/clock` 后，`main` 又多了缓存和跨天刷新两条提交。选中提交可查看变更文件和增删行数。切到「全部本地分支」可扩展历史范围，搜索会匹配已载入的提交摘要、哈希、作者和引用名称。

![深色模式下的提交图。feature/clock 合入 main，之后新增两条提交，最新一条修复了跨天后的日期刷新。](docs/images/history.png)

这里恰好有两个 **2**。菜单栏的 `↑2` 表示当前分支领先本地保存的 `origin/main` 两条提交。弹窗的「离开期间新增 2 条提交」比较的是同一会话上次和这次看到的提交。GitScope 不主动执行 `git fetch`，也无法根据共享工作树判断提交来自哪个会话。

## 数据与权限

GitScope 在本机只读查询 Codex 的会话元数据和工作树信息，不读取消息正文，不截屏，不监听键盘。默认跟随和手动浏览都无需辅助功能权限。

项目路径、会话绑定、固定目标和最近 100 条会话的比较记录保存在本机。遇到多窗口、工作树归属不明或客户端数据格式变化时，GitScope 会提示确认。你仍可以手动选择并固定仓库。

[多仓库与工作树](docs/usage.md#多仓库与工作树) · [本机数据](docs/usage.md#本机数据) · [排查问题](docs/usage.md#排查问题) · [快捷键](docs/usage.md#快捷键)

## 参与开发

GitScope 使用 SwiftUI 和 AppKit 构建。从 [Entry.swift](src/App/Entry.swift) 和 [AppDelegate.swift](src/App/AppDelegate.swift) 了解启动流程。[ScopeModel](src/App/ScopeModel.swift) 接收会话变化，[WorkspaceResolver](src/Workspace/WorkspaceResolver.swift) 定位工作树，[RefreshCoordinator](src/Refresh/RefreshCoordinator.swift) 调度 Git 读取。完整目录和数据流见[工程导览](docs/project-structure.md)。

```sh
scripts/build.sh debug
scripts/build.sh test
```

<details>
<summary><strong>隔离验收、离屏截图和本地打包</strong></summary>

先按「快速开始」构建 Release 版本。验收脚本使用 Python 3 标准库、系统 Git、临时仓库和模拟的 Codex 数据库。下列命令在后台运行，不切换真实会话。

```sh
scripts/verify-bundle.py tmp/build/Build/Products/Release/GitScope.app \
  --idle 20 --switches 20 --background-rounds 10 \
  --capture tmp/validation/views
```

`--idle` 指定空闲测量秒数，`--switches` 指定模拟会话切换次数。`--background-rounds` 接受正偶数，每轮向后台的临时工作树提交一条记录，检查菜单栏目标和返回时的新增提交统计。省略 `--capture` 可跳过截图。

打包需要干净的 Git 工作区和一个尚不存在的输出目录。脚本会重新构建、验证签名、逐文件核对解压内容，并生成 SHA-256 校验文件。

```sh
scripts/package.sh outputs/local-check
(cd outputs/local-check && shasum -a 256 -c *.zip.sha256)
```

新增或移动 Swift 文件时，使用 XcodeGen 运行 `xcodegen generate`，同步提交 [project.yml](project.yml) 和生成的工程。

</details>

反馈问题时，请附上 macOS 和 GitScope 版本、复现步骤、预期结果及实际提示。涉及会话识别时，可补充 Codex 版本和窗口数量。分享截图前请遮住私人路径、会话标题和代码。
