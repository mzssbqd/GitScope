# GitScope 工程导览

单进程 AppKit 菜单栏应用，主要界面使用 SwiftUI。Xcode 工程包含一个应用目标和一个无宿主单元测试目标。测试直接编译应用源码，排除进程入口和应用图标，不会因运行 XCTest 自动打开正式应用。

```text
GitScope/
├── GitScope.xcodeproj/   已生成的应用、测试目标和共享 scheme
├── project.yml           XcodeGen 工程定义、架构、系统库、版本和签名设置
├── src/
│   ├── App/
│   │   ├── Entry.swift           单实例检查、启动策略与 AppKit 事件循环
│   │   ├── AppDelegate.swift     菜单栏、弹窗、窗口、唤醒与生命周期
│   │   ├── ScopeModel.swift      前台信号、选择序号、解析、固定与恢复
│   │   ├── ScopeRefresh.swift    缓存消费、监听、历史比较和界面更新
│   │   ├── ActivityBoard.swift   当前仓库的工作树清单、状态刷新和编辑会话
│   │   ├── UsageBoard.swift      用量读取、统计时段、分组和选中的会话
│   │   ├── LibraryActions.swift  手动绑定、项目组和扫描范围管理
│   │   ├── Diagnostics.swift     本机自检及显式登录项操作
│   │   └── BundleCheck.swift     解压成品的非激活隔离验收入口
│   ├── Core/
│   │   ├── TokenUsage.swift      累计读数、派生基线、分时用量和分组汇总
│   │   ├── TokenActivity.swift   本地日历、逐小时用量和时段筛选
│   │   └── Models.swift          会话、工作树、绑定、状态、提交和解析结果
│   ├── Codex/                    只读 SQLite 适配器、所有者范围及窗口证据
│   │   ├── SessionIndex.swift    按当前任务的近期编辑路径核对工作树
│   │   ├── TokenLogReader.swift  按账户和标识核对日志，根据编辑路径与命令执行目录分配用量
│   │   ├── TokenLogStream.swift  分块读取 JSONL，按需在内存中解压 Zstandard 日志
│   │   └── WorktreeActivity.swift 按任务状态、近期事件及实际工作树核对并行会话
│   ├── Workspace/                工作树归属、移交判断及有界目录扫描
│   ├── Git/                      系统 Git 进程、输出解析与只读查询
│   ├── Refresh/                  会话采样、刷新调度、FSEvents 及离开摘要
│   ├── Storage/                  版本化本机记录及偏好
│   ├── History/                  提交父子关系、分支线布局与绘制
│   ├── UI/
│   │   ├── Style.swift           深浅色、对比色、仓库图标和控件
│   │   ├── Presentation.swift    状态栏文案、路径与数量展示
│   │   ├── OverviewView.swift    主导航、仓库列表、查看目标和会话选择
│   │   ├── WorktreesView.swift   抽屉里的工作树、编辑会话和 Git 状态
│   │   ├── TokenUsageView.swift  用量页、统计范围和记录明细
│   │   ├── TokenCharts.swift     分时柱状图、用量日历和活跃时段
│   │   ├── SessionUsageView.swift 会话与工作树用量排序、构成图和记录范围
│   │   ├── PopoverView.swift     会话依据、文件预览、提交小图和候选选择
│   │   ├── HistoryView.swift     提交范围、分页、搜索与详情
│   │   ├── ChangeTable.swift     原生文件列表与行复用
│   │   ├── FileChangesView.swift 文件筛选、暂存区和历史差异预览
│   │   ├── PatchPages.swift      差异读取、原文分页和显示范围
│   │   ├── PatchLayout.swift     有界解析差异块、新旧行号及增删数
│   │   ├── PatchComparison.swift 对齐增删行、定位行内变化和选区
│   │   ├── PatchCanvas.swift     原生文本排版、同步滚动和改动分布
│   │   └── SettingsView.swift    入口、外观、扫描、绑定和诊断
│   ├── Resources/                原生应用图标和 Zstandard 许可声明
│   └── Info.plist                菜单栏应用标志和构建标识
├── tests/                XCTest 测试，按模块分组，数据和仓库在运行时临时创建
├── scripts/              构建、安装、打包、隔离验收与图标源程序
│   ├── build.sh          命令行构建与单元测试
│   ├── finish-build.sh   命令行和 Xcode 共用的临时应用注销及安装条件检查
│   ├── install.swift     签名校验、应用替换、后台重启及失败回退
│   └── package.sh        校验解压副本并输出 ZIP 和校验文件
├── docs/                 工程导览和归档设计
├── logs/                 可续接的项目开发记录
├── tmp/                  本机生成的构建、测试和验证材料，忽略
└── outputs/              可直接使用的成品和本机验收记录，忽略
```

## 运行链路

1. `Entry` 启动 `AppDelegate`，后者创建 `NSStatusItem`、`NSPopover` 和主线程上的 `ScopeModel`。菜单栏由 `isVisible` 控制，Dock 由 `setActivationPolicy` 切换。手动打开会进入主窗口，登录或 `--background` 启动保持后台。关闭主窗口立即释放历史数据，窗口和弹窗视图保留两秒以复用。常规启动只使用本机用户的数据路径。
2. `DesktopReader` 组合 `CodexWindow` 与 `CodexAdapter`。在单个只读连接上比较各库的 `data_version`，必要时重读。全局路由和线程元数据必须在一次稳定的版本区间内匹配。单仓弹窗可见时，`WorktreeActivity` 另外核对最多 64 条符合路径和账户条件的候选会话。逐条查询最新任务，只统计仍在执行且 90 秒内有活动的独立会话。并行计数只保存在内存中，关窗或切换选择时清除。活动库不可用时不影响路由识别。
3. `WorkspaceResolver` 根据会话、手选绑定、路径证据和 Git 身份输出选择、待选列表或错误。主工作树和独立工作树按根目录、专用与公共 Git 目录及文件系统身份区分。历史观察不能代替显式绑定。
4. `RefreshCoordinator` 合并工作树读取，限制并发并优先处理当前选择。`GitProcess` 统一约束所有 Git 子进程。`RequestLedger` 在返回主线程时再次匹配选择序号、目标和请求号。文件事件在后台按路径合并，共用引用的工作树一起失效。
5. `PopoverView` 只使用当前选择已核验的快照。点击改动路径或提交标题时，`AppDelegate.openPreview` 按工作树、原始路径字节或完整哈希再次核对目标。`OverviewView` 的 `BrowserState` 自动跟随单个已确认目标，手动浏览其他仓库时保持查看位置。收起仓库列表后，`ScopeRefresh` 不再刷新整个项目列表。`ChangeTable` 复用原生表格行，`DiffPane` 按文件、暂存区和快照取消过期差异。`HistoryReader` 固定当前 HEAD 或一组本地分支起点，每次读取 60 条提交。搜索保留图的父子连线，提交详情按需加载。
6. 左侧抽屉或用量页打开时，`ActivityBoard` 每三秒核对一次编辑会话。`WorktreeActivity` 核对最近任务，`SessionIndex` 按最近 90 秒内成功编辑的路径匹配工作树，排除切换分支前的编辑。抽屉可查看其他仓库的编辑会话，用量统计只使用当前仓库核验过的工作树。
7. 仅在「Token 用量」页，`UsageBoard` 每 15 秒独立复核用量。`CodexAdapter` 限定账户和工作树，`TokenLogReader` 校验日志标识后读取累计用量。`TokenLog.measure` 按会话计算有效增量，按每笔增量对应的工作树分别汇总。`TokenTimeline` 和 `TokenDistribution` 分别汇总滚动时段、本地日期和小时。点选日期或时段直接筛选内存里的汇总结果。切换仓库、关窗或离开用量页时释放日志缓存。
8. `LocalStore` 串行、原子写入 GitScope 自有的 JSON。诊断只保存短期匿名编号。常用启动、测试、打包命令见[项目入口](../README.md)。

## 隔离验收选项

`scripts/verify-bundle.py` 默认使用测试专用偏好域、模拟数据库与临时仓库。应用窗口位于桌面下方，全透明且不接收鼠标事件。以下几项分别运行，避免截图干扰计时。

- `--quiet-idle 60` 在打开界面前关闭主线程计时探针，记录 60 秒的进程 CPU、物理内存和 Git 命令数。`--idle 60` 另行开启 16 毫秒探针采样主线程间隔。
- `--check-entries` 操作设置内的原生开关，短暂向系统注册并隐藏测试进程的菜单栏和 Dock 图标。默认跳过实际注册。
- `--profile-windows 40` 单独进行 40 轮窗口开合和提交阅读压力测试，报告首次与重复操作用时、主线程间隔、窗口释放与内存。
- `--recreate-windows 12` 待上一个窗口完全释放后重新打开，交替查看 3 项与 5,001 项改动的仓库，计时至文件列表和第一份差异正文就绪。
