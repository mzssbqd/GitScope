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
    private var lastLabel: MenuLabel?
    private var collapsedLabel = false
    private var lastDensity: DisplayDensity?
    private var verification = false
    private var login: LoginController!
    private var menuBarToggle: NSMenuItem?
    private var dockToggle: NSMenuItem?
    private var checkingVisibility = false

    private lazy var actions = WindowActions(
        overview: { [weak self] tree, page in self?.openOverview(tree, page: page) },
        settings: { [weak self] in self?.openSettings() },
        selectFolder: { [weak self] in self?.selectProject() },
        addCandidate: { [weak self] in self?.chooseDirectory(forSession: true) },
        dismiss: { [weak self] in self?.popover.performClose(nil) },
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
            openOverview(nil, page: .changes)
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
        let application = submenu("GitScope")
        application.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        application.addItem(.separator())
        application.addItem(withTitle: "退出 GitScope", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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
        menu.addItem(withTitle: "打开 GitScope", action: #selector(showAll), keyEquivalent: "").target = self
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

    private func checkMenuSpace() {
        guard !verification, item.isVisible, let button = item.button, !button.title.isEmpty,
              let window = button.window, let screen = window.screen, window.frame.width > 0 else { return }
        // A notched display can retire status items beyond the right "ear".
        // Never let this transient layout choice overwrite the user's density setting.
        let boundary = screen.auxiliaryTopRightArea?.minX ?? screen.frame.minX
        let outside = window.frame.minX < boundary - 1 || window.frame.maxX > screen.frame.maxX + 1
        guard outside else { return }
        collapsedLabel = true
        button.title = ""
        button.imagePosition = .imageOnly
    }

    private func apply(_ label: MenuLabel) {
        if lastDensity != model.preferences.density {
            lastDensity = model.preferences.density
            collapsedLabel = false
            lastLabel = nil
        }
        guard label != lastLabel, let button = item.button else { return }
        lastLabel = label
        let image = NSImage(systemSymbolName: label.symbol, accessibilityDescription: "GitScope")
            ?? NSImage(systemSymbolName: "scope", accessibilityDescription: "GitScope")
        image?.isTemplate = true
        button.image = image
        let title = collapsedLabel ? "" : label.title
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        button.title = title.isEmpty ? "" : " " + title
        if !title.isEmpty && !verification {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.checkMenuSpace() }
        }
        button.toolTip = label.help
        button.setAccessibilityLabel("GitScope " + label.title)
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
        guard popover.contentViewController == nil else { return }
        let host = MenuHost(rootView: PopoverView(model: model, actions: actions))
        host.noninteractive = verification
        host.view.appearance = NSApp.appearance
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
    }

    func popoverDidClose(_ notification: Notification) {
        // Release scheduled relative-time labels, scrolling content and the choice list.
        // Keep a strong reference until AppKit has finished its close callbacks.
        DispatchQueue.main.async { [weak self] in
            guard let self, !popover.isShown else { return }
            popover.contentViewController = nil
            if model.inPicker, !browser.sessionPanel { model.closePicker() }
        }
    }

    func displayPopover(at anchor: NSView) {
        preparePopover()
        if let view = popover.contentViewController?.view {
            view.layoutSubtreeIfNeeded()
            popover.contentSize = view.fittingSize
        }
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        if !verification { popover.contentViewController?.view.window?.makeKey() }
    }

    @objc private func showAll() { openOverview(nil, page: .changes) }

    @objc private func selectProject() { chooseDirectory(forSession: false) }

    private func chooseDirectory(forSession choosing: Bool) {
        let key = model.focus.session?.key
        let fromMenu = popover.isShown
        popover.performClose(nil)
        if !choosing { openOverview(nil, page: .changes) }
        if !verification { NSApp.activate() }
        SystemAction.folder(title: choosing ? "为当前会话添加工作树" : "选择仓库或项目父目录") { [weak self] path in
            guard let self else { return }
            if choosing {
                if model.focus.session?.key == key { model.openPicker(manual: path) }
                if fromMenu && item.isVisible && !popover.isShown, let button = item.button {
                    displayPopover(at: button)
                }
            } else { model.addProject(path) }
        }
    }

    func openOverview(_ target: Worktree?, page: DetailPage) {
        popover.performClose(nil)
        if let tree = target ?? model.browsing ?? model.focus.targets.first {
            if target != nil { browser.search = ""; browser.filter = .all }
            browser.select(tree, model: model, page: page)
        }
        if !model.overviewVisible { model.setOverviewVisible(true) }
        if overviewWindow == nil {
            overviewWindow = window("GitScope · 全部仓库", size: NSSize(width: 1160, height: 735),
                                    minimum: NSSize(width: 760, height: 545),
                                    content: OverviewView(model: model, browser: browser, actions: actions))
        }
        present(overviewWindow)
    }

    @objc func openSettings() {
        popover.performClose(nil)
        login.refresh()
        if settingsWindow == nil {
            settingsWindow = window("GitScope 设置", size: NSSize(width: 820, height: 640),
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
        window.backgroundColor = .scope(0xebedf3, 0x11141c)
        window.tabbingMode = .disallowed
        window.delegate = self
        window.contentMinSize = minimum
        let host = NSHostingController(rootView: content)
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(size)
        if !verification {
            window.center()
            window.setFrameAutosaveName(title)
        }
        return window
    }

    private func present(_ window: NSWindow?) {
        guard !verification else {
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
            browser.sessionPanel = false
            overviewWindow = nil
        } else if window === settingsWindow {
            settingsWindow = nil
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard model != nil else { return true }
        openOverview(nil, page: .changes)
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
