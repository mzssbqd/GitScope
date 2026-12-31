import AppKit
import Carbon.HIToolbox
import Observation
import ServiceManagement
import SwiftUI

@MainActor
private final class MenuHost: NSHostingController<PopoverView> {
    var noninteractive = false

    override func viewWillAppear() {
        if noninteractive, let host = view.window {
            // Keep AppKit from focusing the repository filter in an offscreen test popover.
            host.initialFirstResponder = view
            host.ignoresMouseEvents = true
            host.alphaValue = 0
            host.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        }
        super.viewWillAppear()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    private(set) var model: ScopeModel!
    private(set) var item: NSStatusItem!
    private(set) var popover = NSPopover()
    private(set) var overviewWindow: NSWindow?
    private(set) var settingsWindow: NSWindow?
    private(set) var browser = BrowserState()
    let menuPanel = MenuPanelState()
    private var lastLabel: MenuLabel?
    private var collapsedLabel = false
    private var lastDensity: DisplayDensity?
    private var verification = false
    private var login: LoginController!
    private var menuBarToggle: NSMenuItem?
    private var dockToggle: NSMenuItem?
    private var checkingVisibility = false
    private(set) var settingsOpen = false
    private var releaseMenu: Task<Void, Never>?
    private var releaseOverview: Task<Void, Never>?
    private var releaseSettings: Task<Void, Never>?

    /// Absorb a rapid reopen without keeping an invisible window or popup alive indefinitely.
    private func afterClose(_ body: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(2000)) } catch { return }
            body()
        }
    }

    private lazy var actions = WindowActions(
        overview: { [weak self] tree, page in
            if tree == nil { self?.showAll() }
            else {
                if page == .changes { self?.browser.fileQuery = "" }
                self?.openOverview(tree, page: page)
            }
        },
        worktrees: { [weak self] tree in self?.showWorktrees(tree) },
        preview: { [weak self] tree, item in self?.openPreview(tree, item: item) },
        settings: { [weak self] in self?.openSettings() },
        selectFolder: { [weak self] in self?.selectProject() },
        addCandidate: { [weak self] in self?.chooseDirectory(forSession: true) },
        dismiss: { [weak self] in self?.popover.performClose(nil) },
        entryChecks: { [weak self] in self?.entryChecks() ?? [] },
        exit: { NSApp.terminate(nil) }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.dropFirst().first == "--verify-bundle" {
            verification = true
            do {
                let check = try BundleCheck(arguments: CommandLine.arguments)
                configure(check.model)
                Task { await check.run(self) }
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(64)
            }
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        configure(ScopeModel(store: LocalStore(directory: LocalStore.applicationDirectory),
                             reader: DesktopReader(home: home), preferences: Preferences()))
        let event = NSAppleEventManager.shared().currentAppleEvent
        let loginLaunch = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
            == OSType(keyAELaunchedAsLogInItem)
        if !loginLaunch && !CommandLine.arguments.contains("--background") {
            openOverview(nil, page: .history)
        }
        if CommandLine.arguments.contains("--report-presence") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.reportPresence() }
        }
    }

    private func configure(_ scope: ScopeModel) {
        model = scope
        login = LoginController(SMAppService.mainApp)
        installMenu()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        scope.preferences.onPresenceChange = { [weak self] value in self?.applyPresence(value) }
        scope.preferences.onThemeChange = { [weak self] value in self?.applyTheme(value) }
        applyPresence(scope.preferences.presence)
        applyTheme(scope.preferences.theme)
        if let button = item.button {
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.target = self
            button.action = #selector(togglePopover)
        }
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        trackStatus()
        if !verification {
            let workspace = NSWorkspace.shared.notificationCenter
            workspace.addObserver(self, selector: #selector(activated(_:)),
                                  name: NSWorkspace.didActivateApplicationNotification, object: nil)
            workspace.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
            workspace.addObserver(self, selector: #selector(exited(_:)),
                                  name: NSWorkspace.didTerminateApplicationNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(screenLayoutChanged),
                                                   name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        scope.start()
    }

    private func installMenu() {
        let menu = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let menuItem = NSMenuItem()
            menu.addItem(menuItem)
            let children = NSMenu(title: title)
            menuItem.submenu = children
            return children
        }
        let application = submenu(Bundle.main.gitScopeName)
        application.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        application.addItem(.separator())
        application.addItem(withTitle: "退出 " + Bundle.main.gitScopeName, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = submenu("文件")
        file.addItem(withTitle: "全部仓库", action: #selector(showAll), keyEquivalent: "1").target = self
        file.addItem(withTitle: "添加项目…", action: #selector(selectProject), keyEquivalent: "o").target = self
        file.addItem(withTitle: "刷新", action: #selector(wake), keyEquivalent: "r").target = self
        file.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let view = submenu("显示")
        menuBarToggle = view.addItem(withTitle: "在菜单栏显示", action: #selector(toggleMenuBar), keyEquivalent: "")
        menuBarToggle?.target = self
        dockToggle = view.addItem(withTitle: "在扩展坞显示", action: #selector(toggleDock), keyEquivalent: "")
        dockToggle?.target = self
        view.addItem(.separator())
        view.addItem(withTitle: "恢复两个入口", action: #selector(restorePresence), keyEquivalent: "").target = self
        let edit = submenu("编辑")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = menu
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "打开 " + Bundle.main.gitScopeName, action: #selector(showWorkspace), keyEquivalent: "").target = self
        menu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let toggle = menu.addItem(withTitle: "在菜单栏显示", action: #selector(toggleMenuBar), keyEquivalent: "")
        toggle.target = self
        toggle.state = model?.preferences.presence.menuBar == true ? .on : .off
        return menu
    }

    @objc private func toggleMenuBar() { model.preferences.presence.menuBar.toggle() }
    @objc private func toggleDock() { model.preferences.presence.dock.toggle() }
    @objc private func restorePresence() { model.preferences.presence = AppPresence() }

    private func applyTheme(_ theme: InterfaceTheme) {
        switch theme {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        popover.appearance = NSApp.appearance
        popover.contentViewController?.view.appearance = NSApp.appearance
    }

    private func applyPresence(_ value: AppPresence) {
        menuBarToggle?.state = value.menuBar ? .on : .off
        dockToggle?.state = value.dock ? .on : .off
        if !value.menuBar && popover.isShown { popover.performClose(nil) }
        if value.menuBar { collapsedLabel = false; lastLabel = nil }
        let live = !verification || checkingVisibility
        item.isVisible = live && value.menuBar
        if live && value.menuBar && item.button?.action != nil { screenLayoutChanged() }
        let desired: NSApplication.ActivationPolicy = live ? (value.dock ? .regular : .accessory) : .prohibited
        guard NSApp.activationPolicy() != desired else { return }
        let front = NSApp.keyWindow
        let restoreWindow = !verification && NSApp.isActive && front?.isVisible == true
        guard NSApp.setActivationPolicy(desired) else {
            model.notice = "系统没有应用扩展坞设置，请重新切换。"
            let actual = NSApp.activationPolicy() == .regular
            if !verification && value.dock != actual { model.preferences.presence.dock = actual }
            return
        }
        // Changing from a Dock app to an accessory can hide the active settings window.
        if restoreWindow, let front {
            DispatchQueue.main.async { [weak self, weak front] in
                guard let self, let front, front === self.settingsWindow || front === self.overviewWindow,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
                      || NSApp.isHidden else { return }
                if NSApp.isHidden { NSApp.unhideWithoutActivation() }
                front.orderFront(nil)
            }
        }
    }

    /// The regular offline checks never register visible items in the user's menu or Dock.
    func checkSystemPresence(_ enabled: Bool) {
        guard verification else { return }
        checkingVisibility = enabled
        applyPresence(model.preferences.presence)
    }

    private func trackStatus() {
        let value = withObservationTracking {
            MenuLabel.compose(model, width: statusWidth)
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackStatus() }
        }
        apply(value)
    }

    private var statusWidth: CGFloat {
        let screen = item.button?.window?.screen ?? NSScreen.main
        let width = screen?.frame.width ?? 1340
        if let right = screen?.auxiliaryTopRightArea {
            return min(232, max(90, right.width * 0.35))
        }
        return min(250, max(100, width * 0.16))
    }

    @objc private func screenLayoutChanged() {
        collapsedLabel = false
        lastLabel = nil
        apply(MenuLabel.compose(model, width: statusWidth))
    }

    /// Only report registration, button readiness and layout evidence. Never log the title or project.
    private var menuFits: Bool? {
        guard let window = item.button?.window, let screen = window.screen, window.frame.width > 0 else { return nil }
        let boundary = screen.auxiliaryTopRightArea?.minX ?? screen.frame.minX
        return window.frame.minX >= boundary - 1 && window.frame.maxX <= screen.frame.maxX + 1
    }

    private var buttonReady: Bool {
        guard let button = item.button else { return false }
        return button.bounds.width > 0 && button.image != nil && button.action != nil && button.isEnabled
    }

    private func checkMenuSpace() {
        guard !verification, item.isVisible, let button = item.button, !button.title.isEmpty,
              menuFits == false else { return }
        // A notched display can retire status items beyond the right "ear".
        // Keep the user's density when compacting transiently.
        collapsedLabel = true
        button.title = ""
        button.imagePosition = .imageOnly
    }

    private func entryChecks() -> [CheckItem] {
        let desired = model.preferences.presence
        let dock = NSApp.activationPolicy() == .regular
        let menuOK = item.isVisible == desired.menuBar && (!item.isVisible || (buttonReady && menuFits != false))
        let text: String
        if !menuOK { text = "系统状态不一致或空间不足，可切换仅图标后重试" }
        else if !item.isVisible { text = "已按设置隐藏" }
        else if menuFits == nil { text = "系统已注册，暂无法核对屏幕位置" }
        else { text = collapsedLabel ? "已注册，空间不足时临时收为图标" : "已注册，按钮位于屏幕范围内" }
        return [
            CheckItem(name: "菜单栏入口", outcome: text, ok: menuOK),
            CheckItem(name: "扩展坞入口", outcome: dock ? "应用已注册到 Dock" : "后台辅助应用模式", ok: dock == desired.dock)
        ]
    }

    private func reportPresence() {
        let values: [String: Bool] = [
            "menuRegistered": item.isVisible, "menuButtonReady": buttonReady,
            "layoutKnown": menuFits != nil, "fitsScreen": menuFits == true,
            "temporaryIcon": collapsedLabel, "dockRegistered": NSApp.activationPolicy() == .regular,
            "mainWindowVisible": overviewWindow?.isVisible == true, "activated": NSApp.isActive
        ]
        do {
            var status = try JSONEncoder().encode(values)
            status.append(10)
            try FileHandle.standardOutput.write(contentsOf: status)
        } catch { NSLog("GitScope could not write the entry status report.") }
    }

    private func apply(_ label: MenuLabel) {
        if lastDensity != model.preferences.density {
            lastDensity = model.preferences.density
            collapsedLabel = false
            lastLabel = nil
        }
        guard label != lastLabel, let button = item.button else { return }
        lastLabel = label
        let image = NSImage(systemSymbolName: label.symbol, accessibilityDescription: Bundle.main.gitScopeName)
            ?? NSImage(systemSymbolName: "scope", accessibilityDescription: Bundle.main.gitScopeName)
        image?.isTemplate = true
        button.image = image
        let title = collapsedLabel ? "" : label.title
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        button.title = title.isEmpty ? "" : " " + title
        if !title.isEmpty && !verification {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.checkMenuSpace() }
        }
        button.toolTip = Bundle.main.isGitScopeReview ? Bundle.main.gitScopeName + "\n" + label.help : label.help
        button.setAccessibilityLabel(Bundle.main.gitScopeName + " " + label.title)
        button.setAccessibilityHelp(label.help)
    }

    @objc private func activated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if app.bundleIdentifier == "com.openai.codex" || model.windowInfo?.frontmost == true { model.poll() }
    }

    @objc private func exited(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.bundleIdentifier == "com.openai.codex" { model.poll() }
    }

    @objc private func wake() {
        if model.overviewVisible && browser.page == .history {
            browser.history.refresh(allLocal: browser.history.allLocal)
        }
        model.poll(refresh: true)
        if model.overviewVisible { model.refreshOverview(force: true) }
    }

    @objc private func togglePopover() {
        guard let button = item.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        model.poll(refresh: true)
        displayPopover(at: button)
    }

    func preparePopover() {
        releaseMenu?.cancel()
        guard popover.contentViewController == nil else { return }
        let host = MenuHost(rootView: PopoverView(model: model, actions: actions, panel: menuPanel))
        host.noninteractive = verification
        host.view.appearance = NSApp.appearance
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
    }

    func popoverDidClose(_ notification: Notification) {
        model.menuPresented = false
        menuPanel.reset()
        if model.inPicker && !browser.sessionPanel { model.closePicker() }
        releaseMenu?.cancel()
        releaseMenu = afterClose { [weak self] in
            guard let self, !popover.isShown else { return }
            popover.contentViewController = nil
        }
    }

    func displayPopover(at anchor: NSView) {
        preparePopover()
        if let view = popover.contentViewController?.view {
            view.layoutSubtreeIfNeeded()
            popover.contentSize = view.fittingSize
        }
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        model.menuPresented = popover.isShown
        if !verification { popover.contentViewController?.view.window?.makeKey() }
    }

    func showWorktrees(_ tree: Worktree?) {
        openOverview(tree, page: browser.page)
        browser.revealWorktrees(model)
    }

    @objc func showAll() {
        model.showingSidebar = true
        openOverview(nil, page: browser.page)
    }

    @objc private func showWorkspace() { openOverview(nil, page: browser.page) }

    @objc private func selectProject() { chooseDirectory(forSession: false) }

    private func chooseDirectory(forSession choosing: Bool) {
        let key = model.focus.session?.key
        let fromMenu = popover.isShown
        popover.performClose(nil)
        if !choosing { openOverview(nil, page: model.overviewVisible ? browser.page : .history) }
        if !verification { NSApp.activate() }
        SystemAction.folder(title: choosing ? "为当前会话添加工作树" : "选择仓库或项目父目录") { [weak self] path in
            guard let self else { return }
            if choosing {
                if model.focus.session?.key == key { model.openPicker(manual: path) }
                if fromMenu && item.isVisible && !popover.isShown, let button = item.button {
                    displayPopover(at: button)
                }
            } else {
                browser.search = ""
                browser.filter = .all
                model.addProject(path)
            }
        }
    }

    /// A visible menu can change between mouse down and mouse up. Revalidate
    /// the tree and path or hash before navigating, never substitute the first row.
    func openPreview(_ tree: Worktree, item: MenuPreview) {
        guard let snapshot = model.focusedSnapshot(tree) else { return }
        switch item {
        case .file(let path):
            guard snapshot.files.contains(where: { $0.id == path }) else { return }
            openOverview(tree, page: .changes)
            browser.fileQuery = ""
            browser.cachedPatch = false
            browser.selectedFile = path
            browser.fileListShown = nil
        case .commit(let hash):
            let rows = menuPanel.history(for: snapshot)?.rows ?? []
            guard let commit = snapshot.commits.first(where: { $0.hash == hash })
                    ?? rows.first(where: { $0.id == hash })?.commit else { return }
            openOverview(tree, page: .history)
            // Isolate the new inspector from a search or a disappearing history
            // view still owned by the previous checkout.
            let reader = HistoryReader(rows: rows)
            reader.select(commit)
            browser.history = reader
        }
    }

    func openOverview(_ target: Worktree?, page: DetailPage) {
        releaseOverview?.cancel()
        popover.performClose(nil)
        browser.page = page
        if let target {
            if let width = overviewWindow?.contentView?.bounds.width, width < BrowserState.sidebarSplitWidth {
                model.showingSidebar = false
            }
            browser.search = ""
            browser.filter = .all
            if model.focus.targets == [target] { browser.follow(target, model: model) }
            else { browser.select(target, model: model, page: page) }
        } else { browser.selectInitial(model) }
        if overviewWindow == nil {
            overviewWindow = window(Bundle.main.gitScopeName + " · 全部仓库", size: NSSize(width: 1080, height: 694),
                                    minimum: NSSize(width: 760, height: 545),
                                    content: OverviewView(model: model, browser: browser, actions: actions))
        }
        // Size the empty host first. Mount the browser only when the window has its final frame.
        if !model.overviewVisible { model.setOverviewVisible(true) }
        present(overviewWindow)
    }

    @objc func openSettings() {
        releaseSettings?.cancel()
        settingsOpen = true
        popover.performClose(nil)
        login.refresh()
        if settingsWindow == nil {
            settingsWindow = window(Bundle.main.gitScopeName + " 设置", size: NSSize(width: 820, height: 640),
                                    minimum: NSSize(width: 750, height: 530),
                                    content: SettingsView(model: model, login: login, actions: actions))
        }
        present(settingsWindow)
    }

    private func window<V: View>(_ title: String, size: NSSize, minimum: NSSize, content: V) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(Ink.canvas)
        window.tabbingMode = .disallowed
        window.delegate = self
        window.contentMinSize = minimum
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        window.contentView = host
        if verification {
            window.ignoresMouseEvents = true
            window.alphaValue = 0
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
            window.animationBehavior = .none
            window.collectionBehavior = [.transient, .ignoresCycle]
        } else {
            window.center()
            window.setFrameAutosaveName(title)
        }
        return window
    }

    private func present(_ window: NSWindow?) {
        guard !verification else {
            // Reopen the actual AppKit window behind the desktop. A closed window that
            // receives only layout passes cannot deliver the next willClose notification.
            if let window, !window.isVisible, window.alphaValue == 0 && window.ignoresMouseEvents {
                window.orderBack(nil)
            }
            window?.contentView?.layoutSubtreeIfNeeded()
            return
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === overviewWindow {
            model.setOverviewVisible(false)
            browser.history.clear()
            browser.board.clear()
            browser.page = .history
            browser.sessionPanel = false
            releaseOverview?.cancel()
            releaseOverview = afterClose { [weak self] in
                guard let self, !model.overviewVisible else { return }
                overviewWindow = nil
            }
        } else if window === settingsWindow {
            settingsOpen = false
            releaseSettings?.cancel()
            releaseSettings = afterClose { [weak self] in
                guard let self, !settingsOpen else { return }
                settingsWindow = nil
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard model != nil else { return true }
        openOverview(nil, page: browser.page)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        model?.stop()
        if let item { NSStatusBar.system.removeStatusItem(item) }
    }
}
