import SwiftUI
import ServiceManagement

struct SettingsView: View {
    let model: ScopeModel
    let login: LoginController
    let actions: WindowActions
    @State private var exclusion = ""
    @State private var pathWarning: String?
    @State private var checks: [CheckItem] = []
    @State private var checking = false

    var body: some View {
        @Bindable var session = model
        return VStack(spacing: 0) {
            Picker("设置页", selection: $session.settingsPage) {
                Text("通用").tag(0)
                Text("扫描范围").tag(1)
                Text("会话绑定").tag(2)
                Text("本机诊断").tag(3)
            }
            .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 475).padding(.vertical, 13)
            Divider()
            switch model.settingsPage {
            case 1: scanning
            case 2: bindings
            case 3: diagnostics
            default: general
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 555, minHeight: 475)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login.refresh()
        }
    }

    private var general: some View {
        @Bindable var preferences = model.preferences
        return Form {
            Section("应用入口") {
                Toggle("在菜单栏显示", isOn: $preferences.presence.menuBar)
                Toggle("在扩展坞显示", isOn: $preferences.presence.dock)
                if preferences.presence.bothHidden {
                    Text("两个入口均已隐藏。可从 Finder 重新打开 GitScope 恢复。")
                    Button("恢复两个入口") { preferences.presence = AppPresence() }
                }
                Picker("外观", selection: $preferences.theme) {
                    ForEach(InterfaceTheme.allCases) { Text($0.rawValue).tag($0) }
                }
            }
            Section("菜单栏") {
                Picker("显示内容", selection: $preferences.density) {
                    ForEach(DisplayDensity.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                LabeledContent("跟随方式") {
                    if let target = model.library.pinned {
                        Text(target.name).lineLimit(1).help(target.root)
                        Button("恢复跟随") { model.unpin() }
                    } else {
                        Text("跟随本地会话").foregroundStyle(.secondary)
                        if let tree = model.focus.targets.first, model.focus.targets.count == 1 {
                            Button("固定此工作树") { model.pin(tree) }
                        } else {
                            Button("选择工作树…") { actions.overview(nil, .changes) }
                        }
                    }
                }
                Toggle("登录 Mac 时启动", isOn: Binding(get: { login.enabled }, set: { enabled in
                    Task { await login.set(enabled) }
                })).disabled(login.changing)
                if let error = login.error { ReadIssue(message: error).font(.callout) }
                if login.status == .requiresApproval {
                    Button("在系统设置中确认登录项") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            Section("会话识别") {
                Toggle("使用焦点窗口标题交叉校验", isOn: $preferences.verifyTitle)
                    .onChange(of: preferences.verifyTitle) { _, _ in model.poll(refresh: true) }
                Text("默认依据本机最新路由，标记为“最近会话”。启用标题校验且窗口和会话名称唯一匹配时，才标记为“当前会话”。")
                    .font(.callout).foregroundStyle(.secondary)
                if preferences.verifyTitle && model.windowInfo?.trusted != true {
                    Text("本应用尚未获得辅助功能权限，仍可使用路由识别、手选和固定。").foregroundStyle(.secondary)
                    Button("前往辅助功能设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
            Section {
                LabeledContent("GitScope " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")) {
                    Text("构建 " + String((Bundle.main.infoDictionary?["GitScopeRevision"] as? String ?? "").prefix(12)))
                        .font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                }
                Text("只读取本机状态。上游数字来自本地跟踪引用。").font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }

    private var scanning: some View {
        Form {
            Section("允许扫描的位置") {
                Text(model.library.allowedRoots.isEmpty ?
                     "默认在当前本地会话目录和手选项目内识别 Git 仓库，向下最多三层。添加位置后将仅允许这些目录及其子目录。" :
                     "只扫描以下目录及其子目录。移除全部位置后恢复默认范围。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(model.library.allowedRoots, id: \.self) { item in
                    HStack {
                        Text(item).lineLimit(1).truncationMode(.middle).help(item)
                        Spacer()
                        IconButton("移除允许位置", "minus.circle") {
                            model.updateScope(roots: model.library.allowedRoots.filter { $0 != item },
                                              exclusions: model.library.excludedNames)
                        }
                    }
                }
                Button("添加允许位置…") {
                    SystemAction.folder(title: "允许扫描此目录") { path in
                        Task {
                            do {
                                let location = try await Self.validate(path)
                                pathWarning = nil
                                if !model.library.allowedRoots.contains(location) {
                                    model.updateScope(roots: model.library.allowedRoots + [location],
                                                      exclusions: model.library.excludedNames)
                                }
                            } catch { pathWarning = error.localizedDescription }
                        }
                    }
                }
                if let pathWarning { ReadIssue(message: pathWarning) }
            }
            Section("额外排除的目录名") {
                Text("递归扫描默认跳过依赖、缓存、构建目录和符号链接。自定义排除按完整目录名匹配，忽略大小写。")
                    .foregroundStyle(.secondary)
                let name = exclusion.trimmingCharacters(in: .whitespacesAndNewlines)
                HStack {
                    TextField("例如 Archives", text: $exclusion)
                    Button("排除") {
                        model.updateScope(roots: model.library.allowedRoots, exclusions: model.library.excludedNames + [name])
                        exclusion = ""
                    }.disabled(name.isEmpty || name.contains("/") || [".",".."].contains(name)
                        || model.library.excludedNames.contains { $0.lowercased() == name.lowercased() })
                }
                ForEach(model.library.excludedNames, id: \.self) { name in
                    HStack {
                        Text(name)
                        Spacer()
                        IconButton("取消排除", "minus.circle") {
                            model.updateScope(roots: model.library.allowedRoots,
                                              exclusions: model.library.excludedNames.filter { $0 != name })
                        }
                    }
                }
            }
        }.formStyle(.grouped)
    }

    nonisolated private static func validate(_ directory: String) async throws -> String {
        try WorkspaceScope(ScanOptions()).directory(directory)
    }

    private var bindings: some View {
        Form {
            Section("已保存的选择") {
                Text("同一目录下的各条会话分别记忆。清除后，下次识别将重新核对。不会删除 Git 文件或 Codex 数据。")
                    .foregroundStyle(.secondary)
                if model.library.bindings.isEmpty { Text("还没有手动绑定的会话。").foregroundStyle(.secondary) }
                ForEach(model.library.bindings, id: \.key) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(name(item.key)).bold()
                            ForEach(item.trees) { tree in
                                Text(tree.root).font(.callout).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle).help(tree.root)
                            }
                        }
                        Spacer()
                        Button("清除") { model.clearBinding(item.key) }
                    }
                }
            }
            Section("观察记录") {
                Text("仅在本机保留最近 100 条会话的工作树和比较用提交哈希。清除后将从下一次读取开始记录。")
                    .foregroundStyle(.secondary)
                Button("清除观察记录") {
                    model.library.visits.removeAll()
                    model.baseline = nil
                    model.summaries.removeAll()
                }.disabled(model.library.visits.isEmpty)
            }
            Section {
                if let warning = model.storeWarning { ReadIssue(message: warning) }
                LabeledContent("记录文件") {
                    Text(model.store.file.path).lineLimit(1).truncationMode(.middle)
                        .font(.caption).help(model.store.file.path).textSelection(.enabled)
                }
            }
        }.formStyle(.grouped)
    }

    private func name(_ key: SessionKey) -> String {
        let suffix = " · " + String(key.id.suffix(8))
        if let session = model.focus.session, session.key == key { return (session.name ?? "选中会话") + suffix }
        return "本地会话" + suffix
    }

    private var diagnostics: some View {
        @Bindable var preferences = model.preferences
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle("记录匿名诊断", isOn: $preferences.diagnostics)
                    .onChange(of: preferences.diagnostics) { _, enabled in
                        if !enabled { model.diagnostics = DiagnosticLog() }
                    }
                Spacer()
                Button("清空") { model.diagnostics = DiagnosticLog() }
                Button("运行自检") {
                    checking = true
                    Task { checks = await model.inspect(); checking = false }
                }.disabled(checking).buttonStyle(.borderedProminent)
            }
            Text("仅在内存保留最近 100 条记录。时间从本次观察开始计算。首次状态耗时从读到路由起算，不含桌面端写入延迟。")
                .font(.callout).foregroundStyle(.secondary)
            if checking { ProgressView().controlSize(.small) }
            if !checks.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(checks) { check in
                        HStack {
                            Image(systemName: check.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(check.ok ? .green : .orange)
                            Text(check.name).frame(width: 100, alignment: .leading)
                            Text(check.outcome).foregroundStyle(.secondary).lineLimit(2).help(check.outcome)
                        }
                    }
                }.font(.callout)
            }
            Table(model.diagnostics.events) {
                TableColumn("秒") { row in Text(String(format: "%.1f", row.elapsed)) }.width(48)
                TableColumn("窗口") { row in
                    Text(row.foreground ? "前台 " + (row.windows.map(String.init) ?? "?") : "后台")
                }.width(48)
                TableColumn("会话 / 树") { row in
                    Text((row.session.map(String.init) ?? "–") + " / " + (row.tree.map(String.init) ?? "–"))
                }.width(60)
                TableColumn("读取结果") { row in Text(row.category + " · " + row.outcome).lineLimit(1) }
                TableColumn("毫秒") { row in Text(String(format: "%.1f", row.milliseconds)) }.width(58)
            }.font(.caption.monospacedDigit())
            Text("自检只核对本机当前状态。可切换本地会话后返回这里，对照匿名会话和工作树编号。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(16)
    }
}
