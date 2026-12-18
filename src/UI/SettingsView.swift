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

    private let pages = [
        ("通用", "slider.horizontal.3"),
        ("扫描范围", "folder.badge.gearshape"),
        ("会话绑定", "point.3.connected.trianglepath.dotted"),
        ("本机诊断", "waveform.path.ecg")
    ]

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("设置").font(.system(size: 18, weight: .semibold))
                    .padding(.leading, 12).padding(.top, 46).padding(.bottom, 14)
                ForEach(pages.indices, id: \.self) { index in
                    let selected = model.settingsPage == index
                    Button { model.settingsPage = index } label: {
                        HStack(spacing: 10) {
                            Image(systemName: pages[index].1).frame(width: 19)
                            Text(pages[index].0)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 14.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Ink.blue : Ink.main)
                        .padding(.horizontal, 12).frame(height: 38)
                        .background(selected ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
                Spacer()
                Button(action: actions.exit) {
                    Label("退出 GitScope", systemImage: "power")
                }.buttonStyle(.plain).padding(.leading, 12).padding(.bottom, 10)
                let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
                let revision = Bundle.main.infoDictionary?["GitScopeRevision"] as? String ?? ""
                Text("GitScope  \(version)").font(Ink.caption).foregroundStyle(Ink.muted)
                    .help(revision).padding(.leading, 12).padding(.bottom, 20)
            }.padding(.horizontal, 10).frame(width: 172).background(Ink.sidebar)
            Hairline(vertical: true)
            VStack(alignment: .leading, spacing: 0) {
                Text(pages[model.settingsPage].0).font(Ink.headline)
                    .frame(height: 54, alignment: .bottomLeading).padding(.leading, 6).padding(.bottom, 14)
                Group {
                    switch model.settingsPage {
                    case 1: scanning
                    case 2: bindings
                    case 3: diagnostics
                    default: general
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.padding(.horizontal, 16)
        }
        .background(Ink.canvas).foregroundStyle(Ink.main)
        .frame(minWidth: 740, minHeight: 510).ignoresSafeArea().tint(Ink.blue)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login.refresh()
        }
    }

    private var general: some View {
        @Bindable var preferences = model.preferences
        return ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                settingGroup("应用入口") {
                    SettingsSwitch(title: "在菜单栏显示", detail: "从屏幕顶部查看分支、改动与最近提交",
                                   icon: "menubar.rectangle", tint: Ink.teal, value: $preferences.presence.menuBar)
                    Hairline()
                    SettingsSwitch(title: "在扩展坞显示", detail: "点击 Dock 图标打开主窗口，右键可进入设置",
                                   icon: "dock.rectangle", tint: Ink.blue, value: $preferences.presence.dock)
                    if preferences.presence.bothHidden {
                        Hairline()
                        HStack {
                            Label("两个入口均已隐藏。可从 Finder 重新打开。", systemImage: "eye.slash")
                                .foregroundStyle(Ink.gold).font(.callout).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button("恢复两个入口") { preferences.presence = AppPresence() }
                                .buttonStyle(ScopeButtonStyle(compact: true))
                        }.padding(14)
                    }
                    Hairline()
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("菜单栏内容").fontWeight(.medium)
                            Text("图标被挤出时可选“仅图标”").foregroundStyle(Ink.muted).font(Ink.caption)
                        }
                        Spacer()
                        HStack(spacing: 2) {
                            ForEach(DisplayDensity.allCases) { item in
                                ScopeChoice(label: item.rawValue, selected: preferences.density == item) {
                                    preferences.density = item
                                }
                            }
                        }.padding(3).frame(width: 205).background(Ink.inset, in: RoundedRectangle(cornerRadius: 8))
                            .disabled(!preferences.presence.menuBar).opacity(preferences.presence.menuBar ? 1 : 0.5)
                    }.padding(.horizontal, 15).padding(.vertical, 10)
                    Hairline()
                    HStack {
                        Text("外观").fontWeight(.medium)
                        Spacer()
                        HStack(spacing: 2) {
                            ForEach(InterfaceTheme.allCases) { theme in
                                ScopeChoice(label: theme.rawValue, symbol: theme == .system ? "circle.lefthalf.filled" :
                                                (theme == .light ? "sun.max" : "moon"), selected: theme == preferences.theme) {
                                    preferences.theme = theme
                                }
                            }
                        }.padding(3).frame(width: 294).background(Ink.inset, in: RoundedRectangle(cornerRadius: 9))
                    }.padding(.horizontal, 15).padding(.vertical, 9)
                }
                settingGroup("会话与启动") {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(model.library.pinned == nil ? "跟随本地会话" : "已固定工作树").fontWeight(.semibold)
                            if let target = model.library.pinned {
                                Text(target.root).font(Ink.caption).lineLimit(1).truncationMode(.middle).help(target.root)
                            } else {
                                Text(model.focus.shortTitle).font(Ink.caption).foregroundStyle(Ink.muted)
                            }
                        }
                        Spacer()
                        Group {
                            if model.library.pinned != nil {
                                Button("恢复跟随") { model.unpin() }
                            } else if let tree = model.focus.targets.first, model.focus.targets.count == 1 {
                                Button("固定此工作树") { model.pin(tree) }
                            } else {
                                Button("选择工作树…") { actions.overview(nil, .changes) }
                            }
                        }.buttonStyle(ScopeButtonStyle(compact: true))
                    }.padding(.horizontal, 15).padding(.vertical, 10)
                    Hairline()
                    SettingsSwitch(title: "核对 Codex 窗口标题", detail: "标题与唯一会话名匹配时显示“当前会话”，需要辅助功能权限。",
                                   icon: "macwindow", tint: Ink.teal, value: $preferences.verifyTitle)
                        .onChange(of: preferences.verifyTitle) { _, _ in model.poll(refresh: true) }
                    if preferences.verifyTitle && model.windowInfo?.trusted != true {
                        HStack {
                            Text("暂未授权，仍可使用最近路由、手选和固定。").font(.callout).foregroundStyle(Ink.muted)
                            Spacer()
                            Button("前往辅助功能设置") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                    NSWorkspace.shared.open(url)
                                }
                            }.buttonStyle(.link)
                        }.padding(.horizontal, 15).padding(.bottom, 13)
                    }
                    Hairline()
                    SettingsSwitch(title: "登录 Mac 时启动", detail: "登录后在后台运行 GitScope", icon: "power",
                                   tint: Ink.blue, value: Binding(get: { login.enabled }, set: { enabled in
                        Task { await login.set(enabled) }
                    })).disabled(login.changing)
                    if let error = login.error { ReadIssue(message: error).font(.callout).padding(12) }
                    if login.status == .requiresApproval {
                        Button("在系统设置中确认登录项") { SMAppService.openSystemSettingsLoginItems() }.padding(12)
                    }
                }
                Label("只读本机 Git 状态。上游数据来自本地跟踪引用。", systemImage: "lock")
                    .font(.caption).foregroundStyle(Ink.muted)
            }.padding(.horizontal, 3).padding(.top, 2).padding(.bottom, 14)
        }
    }

    private func settingGroup<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Ink.main).padding(.leading, 14)
            VStack(alignment: .leading, spacing: 0) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .island(radius: 12)
        }
    }

    private func settingsList<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) { content() }
                .padding(.horizontal, 3).padding(.top, 2).padding(.bottom, 14)
        }
    }

    private func settingsCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        settingGroup(title) {
            VStack(alignment: .leading, spacing: 14) { content() }.frame(maxWidth: .infinity, alignment: .leading)
                .font(.system(size: 14)).padding(17).buttonStyle(ScopeButtonStyle(compact: true))
        }
    }

    private var scanning: some View {
        settingsList {
            settingsCard("允许扫描的位置") {
                Text(model.library.allowedRoots.isEmpty ?
                     "默认在当前本地会话目录和手选项目内识别 Git 仓库，向下最多三层。添加位置后将仅允许这些目录及其子目录。" :
                     "只扫描以下目录及其子目录。移除全部位置后恢复默认范围。")
                    .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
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
            settingsCard("额外排除的目录名") {
                Text("递归扫描默认跳过依赖、缓存、构建目录和符号链接。自定义排除按完整目录名匹配，忽略大小写。")
                    .foregroundStyle(Ink.muted)
                let name = exclusion.trimmingCharacters(in: .whitespacesAndNewlines)
                HStack {
                    TextField("例如 Archives", text: $exclusion).textFieldStyle(.plain)
                        .padding(.horizontal, 12).frame(height: 34).background(Ink.inset, in: Capsule())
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
        }
    }

    nonisolated private static func validate(_ directory: String) async throws -> String {
        try WorkspaceScope(ScanOptions()).directory(directory)
    }

    private var bindings: some View {
        settingsList {
            settingsCard("已保存的选择") {
                Text("同一目录下的各条会话分别记忆。清除后，下次识别将重新核对。不会删除 Git 文件或 Codex 数据。")
                    .foregroundStyle(Ink.muted)
                if model.library.bindings.isEmpty { Text("还没有手动绑定的会话。").foregroundStyle(Ink.muted) }
                ForEach(model.library.bindings, id: \.key) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(name(item.key)).bold()
                            ForEach(item.trees) { tree in
                                Text(tree.root).font(.callout).foregroundStyle(Ink.muted)
                                    .lineLimit(1).truncationMode(.middle).help(tree.root)
                            }
                        }
                        Spacer()
                        Button("清除") { model.clearBinding(item.key) }
                    }
                }
            }
            settingsCard("观察记录") {
                Text("仅在本机保留最近 100 条会话的工作树和比较用提交哈希。清除后将从下一次读取开始记录。")
                    .foregroundStyle(Ink.muted)
                Button("清除观察记录") {
                    model.library.visits.removeAll()
                    model.baseline = nil
                    model.summaries.removeAll()
                }.disabled(model.library.visits.isEmpty)
            }
            settingsCard("本机记录文件") {
                if let warning = model.storeWarning { ReadIssue(message: warning) }
                LabeledContent("记录文件") {
                    Text(model.store.file.path).lineLimit(1).truncationMode(.middle)
                        .font(Ink.caption).help(model.store.file.path).textSelection(.enabled)
                }
            }
        }
    }

    private func name(_ key: SessionKey) -> String {
        let suffix = " · " + String(key.id.suffix(8))
        if let session = model.focus.session, session.key == key { return (session.name ?? "选中会话") + suffix }
        return "本地会话" + suffix
    }

    private var diagnostics: some View {
        @Bindable var preferences = model.preferences
        return VStack(alignment: .leading, spacing: 11) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Text("匿名诊断").font(.system(size: 15, weight: .semibold))
                    ScopeSwitch(title: "记录匿名诊断", detail: "仅在内存里保存最近 100 条", value: $preferences.diagnostics)
                        .frame(width: 42, height: 25)
                        .onChange(of: preferences.diagnostics) { _, enabled in
                            if !enabled { model.diagnostics = DiagnosticLog() }
                        }
                    Spacer()
                    if checking { ProgressView().controlSize(.small) }
                    Button("清空") { model.diagnostics = DiagnosticLog() }.buttonStyle(ScopeButtonStyle(compact: true))
                    Button("运行自检") {
                        checking = true
                        Task {
                            let overview = await model.inspect()
                            checks = actions.entryChecks() + overview
                            checking = false
                        }
                    }.disabled(checking).buttonStyle(ScopeButtonStyle(kind: .primary, compact: true))
                }
                if !checks.isEmpty {
                    Hairline()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(checks) { check in
                                HStack {
                                    Image(systemName: check.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                        .foregroundStyle(check.ok ? Ink.teal : Ink.gold)
                                    Text(check.name).frame(width: 100, alignment: .leading)
                                    Text(check.outcome).foregroundStyle(Ink.muted).lineLimit(2).help(check.outcome)
                                    Spacer(minLength: 0)
                                }
                            }
                        }.font(.system(size: 13.5))
                    }.frame(maxHeight: 156)
                }
                Text("最近 100 条仅保存在内存中。首次读取耗时从发现路由起算，不含客户端写入延迟。")
                    .font(.system(size: 13)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }.padding(17).island(radius: 12)
            VStack(spacing: 0) {
                eventRow(nil).foregroundStyle(Ink.muted).background(Ink.inset)
                Hairline()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if model.diagnostics.events.isEmpty {
                            Text(preferences.diagnostics ? "暂无记录" : "已暂停记录").foregroundStyle(Ink.muted).padding(26)
                        }
                        ForEach(model.diagnostics.events) { row in
                            eventRow(row)
                            Hairline().padding(.leading, 12)
                        }
                    }
                }
            }.island(radius: 12)
            Text("自然切换本地会话后，可核对匿名会话和工作树编号。自检只反映检查时的结果。")
                .font(.system(size: 13)).foregroundStyle(Ink.muted).padding(.horizontal, 8)
        }.padding(.bottom, 14)
    }

    private func eventRow(_ row: DiagnosticEvent?) -> some View {
        HStack(spacing: 12) {
            Text(row.map { String(format: "%.1f", $0.elapsed) } ?? "秒").frame(width: 48, alignment: .leading)
            Text(row.map { ($0.foreground ? "前台 " : "后台 ") + ($0.windows.map(String.init) ?? "?") } ?? "窗口")
                .frame(width: 54, alignment: .leading)
            Text(row.map { ($0.session.map(String.init) ?? "–") + " / " + ($0.tree.map(String.init) ?? "–") } ?? "会话 / 树")
                .frame(width: 66)
            let label = row.map { $0.category + " · " + $0.outcome } ?? "读取结果"
            Text(label).frame(maxWidth: .infinity, alignment: .leading).help(label)
            Text(row.map { String(format: "%.1f", $0.milliseconds) } ?? "毫秒")
                .frame(width: 62, alignment: .trailing)
        }
        .font(.system(size: 13, weight: row == nil ? .semibold : .regular).monospacedDigit())
        .lineLimit(1).padding(.horizontal, 15).frame(height: 35)
    }
}

private struct SettingsSwitch: View {
    let title: String
    let detail: String
    let icon: String
    let tint: Color
    @Binding var value: Bool
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium)).foregroundStyle(tint)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Ink.main)
                Text(detail).font(Ink.caption).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            ScopeSwitch(title: title, detail: detail, value: $value).frame(width: 42, height: 25)
        }.padding(.horizontal, 15).padding(.vertical, 9)
    }
}

/// Native switch semantics, full-track hit target and a persistent on-color in inactive windows.
final class SettingsSwitchButton: NSButton {
    var apply: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setButtonType(.switch)
        title = ""
        isBordered = false
        target = self
        action = #selector(changed)
        focusRingType = .exterior
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: 42, height: 25) }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 13, yRadius: 13).fill()
    }
    override func draw(_ dirtyRect: NSRect) {
        let on = state == .on
        let tint = on ? NSColor.scope(0x4168d7, 0x426ad7) : .scope(0x969eac, 0x656e7e)
        tint.withAlphaComponent(isEnabled ? (isHighlighted ? 0.83 : 1) : 0.46).setFill()
        drawFocusRingMask()
        let side = bounds.height - 5
        NSColor.white.setFill()
        NSBezierPath(ovalIn: CGRect(x: on ? bounds.maxX - side - 2.5 : 2.5, y: 2.5, width: side, height: side)).fill()
    }

    @objc private func changed() { apply?(state == .on) }
}

private struct ScopeSwitch: NSViewRepresentable {
    let title: String
    let detail: String
    @Binding var value: Bool

    func makeNSView(context: Context) -> SettingsSwitchButton { SettingsSwitchButton(frame: .zero) }

    func updateNSView(_ button: SettingsSwitchButton, context: Context) {
        button.setAccessibilityLabel(title)
        button.setAccessibilityHelp(detail)
        button.toolTip = detail
        button.isEnabled = context.environment.isEnabled
        button.state = value ? .on : .off
        button.apply = { [binding = $value] changed in binding.wrappedValue = changed }
        button.needsDisplay = true
    }
}
