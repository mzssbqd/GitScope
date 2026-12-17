import AppKit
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
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private(set) var model: ScopeModel!
    private(set) var item: NSStatusItem!
    private(set) var popover = NSPopover()
    private(set) var overviewWindow: NSWindow?
    private(set) var settingsWindow: NSWindow?
    private(set) var browser = BrowserState()
    private var lastLabel: MenuLabel?
    private var verification = false
    private var login: LoginController!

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
    }

    private func configure(_ scope: ScopeModel) {
        model = scope
        login = LoginController(SMAppService.mainApp)
        installMenu()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if verification { item.isVisible = false }
        if let button = item.button {
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.target = self
            button.action = #selector(togglePopover)
        }
        popover.behavior = .transient
        popover.animates = false
        let host = MenuHost(rootView: PopoverView(model: scope, actions: actions))
        host.noninteractive = verification
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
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
        let edit = submenu("编辑")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = menu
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

    @objc private func screenLayoutChanged() { apply(MenuLabel.compose(model, width: statusWidth)) }

    private func apply(_ label: MenuLabel) {
        guard label != lastLabel, let button = item.button else { return }
        lastLabel = label
        let image = NSImage(systemSymbolName: label.symbol, accessibilityDescription: "GitScope")
            ?? NSImage(systemSymbolName: "scope", accessibilityDescription: "GitScope")
        image?.isTemplate = true
        button.image = image
        button.imagePosition = label.title.isEmpty ? .imageOnly : .imageLeading
        button.title = label.title.isEmpty ? "" : " " + label.title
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

    func displayPopover(at anchor: NSView) {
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
        popover.performClose(nil)
        if !choosing { openOverview(nil, page: .changes) }
        if !verification { NSApp.activate() }
        SystemAction.folder(title: choosing ? "为当前会话添加工作树" : "选择仓库或项目父目录") { [weak self] path in
            guard let self else { return }
            if choosing {
                if model.focus.session?.key == key { model.openPicker(manual: path) }
                if !popover.isShown, let button = item.button {
                    displayPopover(at: button)
                }
            } else { model.addProject(path) }
        }
    }

    func openOverview(_ target: Worktree?, page: DetailPage) {
        popover.performClose(nil)
        if let tree = target ?? model.browsing ?? model.focus.targets.first ?? model.knownTrees.first {
            if target != nil { browser.search = ""; browser.filter = .all }
            browser.select(tree, model: model, page: page)
        }
        if !model.overviewVisible { model.setOverviewVisible(true) }
        if overviewWindow == nil {
            overviewWindow = window("GitScope · 全部仓库", size: NSSize(width: 1100, height: 700),
                                    minimum: NSSize(width: 720, height: 510),
                                    content: OverviewView(model: model, browser: browser, actions: actions))
        }
        present(overviewWindow)
    }

    @objc func openSettings() {
        popover.performClose(nil)
        login.refresh()
        if settingsWindow == nil {
            settingsWindow = window("GitScope 设置", size: NSSize(width: 610, height: 535),
                                    minimum: NSSize(width: 570, height: 500),
                                    content: SettingsView(model: model, login: login, actions: actions))
        }
        present(settingsWindow)
    }

    private func window<V: View>(_ title: String, size: NSSize, minimum: NSSize, content: V) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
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
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === overviewWindow {
            model.setOverviewVisible(false)
        } else if window === settingsWindow {
            settingsWindow = nil
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard model != nil, !verification else { return true }
        openOverview(nil, page: .changes)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        model?.stop()
        if let item { NSStatusBar.system.removeStatusItem(item) }
    }
}
