<h1 align="center">
  <img src="docs/images/gitscope.png" width="100%" alt="GitScope · 切换 Codex 会话，菜单栏跟着换仓库">
</h1>

<p align="center">
  <strong>macOS 14+ · Apple Silicon · 简体中文</strong><br>
  <a href="#快速开始">快速开始</a> · <a href="#界面预览">界面预览</a> · <a href="docs/usage.md">使用指南</a> · <a href="#参与开发">参与开发</a>
</p>

**GitScope** 会跟随 Codex 的本地会话，在 Mac 菜单栏显示对应工作树的 Git 状态。 切回一个项目时，点一下仓库名，就能看到正在用的分支、还没提交的文件，以及离开期间新增的提交。

上图的 `Aurora •3 ↑2` 表示有 **3 个文件改动**，本地分支领先本机记录的 `origin/main` **2 条提交**。点文件名直接看差异，点提交标题查看这次提交改了什么。

## 快速开始

在安装了 Xcode 的 Apple Silicon Mac 上运行以下命令。工程已包含在仓库中，构建时使用本地签名，无需安装 XcodeGen。

```sh
git clone https://github.com/mzssbqd/GitScope.git
cd GitScope
scripts/build.sh release
open tmp/build/Build/Products/Release/GitScope.app
```

也可以用 Xcode 打开 [GitScope.xcodeproj](GitScope.xcodeproj)，选择 **GitScope → My Mac**，按 ⌘R 运行。自行构建的应用未经 Apple 公证。

**跟随 Codex**　打开一个本地项目会话，点菜单栏里的仓库名。默认的「最近会话」来自 Codex 最近记录的本地会话。点仓库名下方的标记，可以核对会话目录和实际工作树路径。

**手动选仓库**　按 ⌘O 添加本地仓库，点图钉固定。这样即使没开 Codex，也能在菜单栏查看改动。点「恢复跟随」即可切回自动识别。

## 界面预览

### 一个会话，三个仓库

假设应用、组件库和网站都在同一个目录下。点「选择整组」可以一起查看三个仓库，也可以只勾选这次用到的仓库，点「确认选择」。下次回到这个会话，GitScope 会记住这组工作树。其他会话可以在同一目录下选另一组。

<p align="center">
  <img src="docs/images/choose.png" width="46%" align="top" alt="为会话选择工作树">
  <img src="docs/images/group.png" width="46%" align="top" alt="在同一个弹窗里分别查看各工作树的改动">
</p>

主工作树和独立工作树分开显示。两个会话同时在同一工作树上执行任务时，弹窗可能显示[同时工作的提醒](docs/usage.md#同时工作的提醒)。它能提醒你检查冲突，无法判定每行代码来自哪个会话。

### 一个文件只暂存了一半

点「查看差异」，选中 `Timeline.swift`。在「未暂存」中能看到刷新间隔从 300 秒改成了 60 秒。切到「已暂存」，就能核对下一次提交会包含哪些改动。这个文件在菜单栏里只计一次。

![浅色模式下，差异视图按新旧行号标出刷新间隔和判断条件的变化](docs/images/changes.png)

### 离开期间，分支上多了什么？

点「提交图」，沿着 `main` 看最近两条提交。选中其中一条，就能看到变更文件和增删行数。想追溯合并前的工作，可以切到「全部本地分支」。

![深色模式下的提交图，feature/clock 合入 main 后又新增了两条提交](docs/images/history.png)

即使没有设置上游，GitScope 也能统计离开期间的新增提交。它会比较同一工作树、同一分支前后两次的提交位置。如果切换了分支或历史发生回退，弹窗会另行提示。菜单栏的领先和落后数使用本机已有的上游记录，GitScope 不会自动运行 `git fetch`。

## 数据与权限

默认跟随和手动查看都无需辅助功能权限。要核对前台窗口，在「设置 → 通用」开启「核对 Codex 窗口标题」并授权。只有窗口标题和会话名能唯一匹配时，才会显示「当前会话」。

GitScope 在本机只读查询 Git 和 Codex 会话元数据，不读取消息正文、不截屏、不监听键盘。项目路径、会话绑定和最近 100 条会话的比较记录保存在本机。遇到重名、多窗口或 Codex 数据格式变化时，可以手动选择并固定工作树。

[会话识别](docs/usage.md#会话识别) · [本机数据](docs/usage.md#本机数据) · [排查问题](docs/usage.md#排查问题) · [快捷键](docs/usage.md#快捷键)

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
