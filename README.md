<h1 align="center">
  <img src="docs/images/gitscope.png" width="100%" alt="GitScope · 切换 Codex 会话，菜单栏跟着换仓库">
</h1>

<p align="center">
  macOS 14 及以上 · Apple Silicon · 简体中文<br>
  <a href="#从源码构建">从源码构建</a> · <a href="docs/usage.md">使用指南</a> · <a href="docs/project-structure.md">工程导览</a>
</p>

**GitScope** 在 Mac 菜单栏显示 Codex 本地会话对应的 Git 工作树。主窗口默认打开提交图。左侧抽屉显示各工作树的编辑会话与文件改动，顶部「Token 用量」可按日期查看本机用量。

`Aurora •3 ↑2` 表示 Aurora 有 3 个文件改动，当前分支领先本机记录的上游 2 条提交。GitScope 只读访问仓库，不会自动执行 `git fetch`。

## 从源码构建

首次构建时，Xcode 通过 Swift Package Manager 获取用于读取压缩日志的 Zstandard。以下命令会把当前工作树设为本机的更新来源，并将正式版安装到「应用程序」。

```sh
git clone https://github.com/mzssbqd/GitScope.git
cd GitScope
git config --local gitscope.installRoot "$PWD"
scripts/build.sh release
open /Applications/GitScope.app
```

以后在同一目录运行 `scripts/build.sh` 即可更新。也可用 [GitScope.xcodeproj](GitScope.xcodeproj) 的共享 GitScope 方案构建 Release。新版通过签名检查后替换原应用。如果 GitScope 正在运行，会在后台重新启动。更新保留本机设置。构建使用本地签名，未经 Apple 公证。

Debug 构建、单元测试和其他工作树的构建不会安装。若只想编译，首次构建时跳过 `git config`，或执行 `git config --local --unset gitscope.installRoot` 关闭自动安装。此时 Release 产物位于 `tmp/build/Build/Products/GitScope.noindex/Release/GitScope.app`。

运行 `scripts/build.sh review` 可生成 `outputs/review/GitScope Review.app`。检查版使用独立的应用标识、偏好设置和项目记录，可与正式版并行运行，不会安装到「应用程序」。

启动后，在 Codex 桌面端打开本地项目会话。要单独查看一个仓库，按 ⌘O 添加目录，点图钉即可固定。手动模式无需运行 Codex。

## 提交图

从顶部的当前 HEAD 沿分支线向下看，能找到每次提交的父提交。左上角可切换到「全部本地分支」。点提交展开详情，再点文件名查看这次提交的代码差异。

![竖向提交图中 feature/library 分叉后合入 main](docs/images/history.png)

回到同一会话时，GitScope 会比较两次访问时的 HEAD。工作树和分支相同、旧提交仍是新提交的祖先时，就能统计离开期间新增的提交，即使这个分支没有设置上游。

## 工作树

点左上角仓库名或按 ⌃⌘S 展开抽屉。点分支切换工作树，点绿色铅笔查看[正在修改的会话](docs/usage.md#正在修改的会话)，点文件数或冲突数查看代码差异。搜索支持仓库、分支、路径和会话名。

![提交图左侧的四棵工作树和编辑会话](docs/images/worktrees.png)

一个会话可以关联多个仓库。下图中的应用、组件库和网站放在同一个父目录下。选择整组后，三个仓库各自显示分支和文件状态。另一个会话即使从同一目录启动，也能单独选择其中一个仓库。

<p align="center">
  <img src="docs/images/choose.png" width="46%" align="top" alt="为会话选择 Aurora、AuroraKit 和 AuroraWeb">
  <img src="docs/images/group.png" width="46%" align="top" alt="三个仓库分别显示工作树、分支和改动状态">
</p>

侧边栏默认展开当前仓库，主工作树排在首行。点仓库名可展开或收起其他分支。展开侧边栏后，GitScope 会自动同步工作树的新增和移除。多个会话同时在同一工作树上执行任务时，弹窗可显示[并行任务提醒](docs/usage.md#同时工作的提醒)。

## Token 用量

从顶部进入「Token 用量」。点日历里的一天，查看当天每小时的用量。点一根柱子，可以比较这段时间里各会话或工作树的[用量构成](docs/usage.md#token-用量)。

![项目用量趋势、日历热力图、活跃时段和会话用量](docs/images/usage.png)

## 文件差异

「改动」页在宽窗里左右对照修改前后的代码，窄窗切换为单列。红色表示删除，绿色表示新增，行内更深的底色标出具体改动。点右侧的色条可跳到相应位置。

部分暂存的文件只列一次。切换「已暂存」和「未暂存」，可以分别查看下一次提交包含的改动和留在工作区的改动。

![Timeline.swift 的未暂存差异](docs/images/changes.png)

## 本机数据与权限

默认的「最近会话」依据 Codex 的本地会话记录。开启「核对 Codex 窗口标题」需要辅助功能权限，只有窗口标题与会话名唯一匹配时才显示「当前会话」。[会话识别规则](docs/usage.md#会话识别)

GitScope 只读查询本地会话元数据、任务状态和活动时间。打开左侧抽屉时，会用近期编辑路径核对工作树归属。只有进入「Token 用量」才从关联会话的本机日志读取用量。用量只在内存中汇总。项目路径、会话绑定和最近 100 条会话的比较记录保存在本机。存储位置和清除方法见[本机数据](docs/usage.md#本机数据)。

## 参与开发

[Entry.swift](src/App/Entry.swift) 启动应用，[ScopeModel](src/App/ScopeModel.swift) 接收会话变化，[WorkspaceResolver](src/Workspace/WorkspaceResolver.swift) 定位工作树，[RefreshCoordinator](src/Refresh/RefreshCoordinator.swift) 调度 Git 查询。完整目录和数据流见[工程导览](docs/project-structure.md)。

```sh
scripts/build.sh debug
scripts/build.sh test
```

<details>
<summary>隔离测试、截图与打包</summary>

先构建 Release 版本。以下示例使用已安装的应用。验证脚本使用 Python 3 标准库、系统 Git、临时仓库和模拟的 Codex 数据库，在后台检查会话切换与新增提交统计。

```sh
scripts/verify-bundle.py /Applications/GitScope.app \
  --idle 20 --switches 20 --background-rounds 10 \
  --capture tmp/validation/views
```

`--background-rounds` 取正偶数。省略 `--capture` 可跳过截图。

打包前确认工作区干净，输出目录尚不存在。打包目录只保留 ZIP 和校验文件。已开启自动安装时，打包校验通过后也会更新「应用程序」里的 GitScope。

```sh
scripts/package.sh outputs/local-check
(cd outputs/local-check && shasum -a 256 -c *.zip.sha256)
```

新增或移动 Swift 文件后，运行 `xcodegen generate`，同步提交 [project.yml](project.yml) 和生成的工程。

</details>

[常见问题](docs/usage.md#排查问题) · [快捷键](docs/usage.md#快捷键)
