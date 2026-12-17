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
│   │   ├── LibraryActions.swift  手动绑定、项目组和扫描范围管理
│   │   ├── Diagnostics.swift     本机自检及显式登录项操作
│   │   └── BundleCheck.swift     解压成品的非激活隔离验收入口
│   ├── Core/Models.swift         会话、工作树、绑定、状态、提交和解析结果
│   ├── Codex/                    只读 SQLite 适配器、所有者范围及窗口证据
│   ├── Workspace/                工作树归属、移交判断及有界目录扫描
│   ├── Git/                      系统 Git 进程、输出解析与只读查询
│   ├── Refresh/                  会话采样、刷新调度、FSEvents 及离开摘要
│   ├── Storage/                  版本化本机记录及偏好
│   ├── History/                  提交父子关系、分支线布局与绘制
│   ├── UI/                       弹窗、原生文件表格、全局窗口、差异和设置
│   ├── Resources/GitScope.icns   签入工程的原生图标
│   └── Info.plist                菜单栏应用标志和构建标识
├── tests/                XCTest 测试，按模块分组，数据和仓库在运行时临时创建
├── scripts/              构建、打包、隔离验收与图标源程序
├── docs/                 工程导览和归档设计
├── logs/                 可续接的项目开发记录
├── tmp/                  本机生成的构建、测试和验证材料，忽略
└── outputs/              可直接使用的成品和本机验收记录，忽略
```

## 运行链路

1. `Entry` 启动 `AppDelegate`，后者创建 `NSStatusItem`、`NSPopover` 和主线程上的 `ScopeModel`。主窗口和设置按需创建。常规启动只使用本机用户的数据路径。
2. `DesktopReader` 组合 `CodexWindow` 与 `CodexAdapter`。在单个只读连接上比较各库的 `data_version`，必要时重读。全局路由和线程元数据必须在一次稳定的版本区间内匹配。
3. `WorkspaceResolver` 根据会话、手选绑定、路径证据和 Git 身份输出选择、待选列表或错误。主工作树和独立工作树按根目录、专用与公共 Git 目录及文件系统身份区分。历史观察不能代替显式绑定。
4. `RefreshCoordinator` 合并工作树读取，限制并发并优先处理当前选择。`GitProcess` 统一约束所有 Git 子进程。`RequestLedger` 在返回主线程时再次匹配选择序号、目标和请求号。文件事件在后台按路径合并，共用引用的工作树一起失效。
5. `PopoverView` 只使用当前选择已核验的快照。`OverviewView` 使用独立的 `BrowserState` 浏览其他仓库。`ChangeTable` 复用原生表格行，`DiffPane` 按文件、暂存区和快照取消过期差异。`HistoryView` 分页时固定到同一 HEAD。
6. `LocalStore` 串行、原子写入 GitScope 自有的 JSON。诊断只保存短期匿名编号。所有启动、测试、打包命令见[项目入口](../README.md)。
