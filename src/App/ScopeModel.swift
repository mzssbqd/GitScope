import Foundation
import Observation

/// The menu follows focus. Browsing the library never mutates focus unless the user pins or binds.
@MainActor @Observable
final class ScopeModel {
    let preferences: Preferences
    let store: LocalStore
    let git: GitClient
    let resolver: WorkspaceResolver
    let reader: any DesktopReadingSource
    let coordinator: RefreshCoordinator
    let events = RepositoryEvents()
    let watchEnabled: Bool
    @ObservationIgnored private(set) var configurationReadable = true
    var library: Library {
        didSet {
            if oldValue != library {
                store.save(library) { [weak self] error in
                    Task { @MainActor in self?.storeWarning = error }
                }
            }
        }
    }
    var storeWarning: String?
    var watcherWarning: String?
    var notice: String?
    var focus = Focus()
    var diagnostics = DiagnosticLog()
    var windowInfo: WindowEvidence?
    var snapshots: [Worktree: GitSnapshot] = [:]
    var compactStatus: [Worktree: WorktreeSummary] = [:]
    var errors: [Worktree: String] = [:]
    var loading = Set<Worktree>()
    var confirmed = Set<Worktree>()
    var summaries: [Worktree: VisitSummary] = [:]
    var browsing: Worktree?
    var overviewVisible = false
    var activityRevision = 0
    var menuPresented = false {
        didSet { if !menuPresented { concurrentSessionCount = nil } }
    }
    private(set) var concurrentSessionCount: Int?
    @ObservationIgnored private var activityUnavailable = false
    var showingSidebar = false {
        didSet {
            guard overviewVisible, showingSidebar != oldValue else { return }
            if showingSidebar { refreshOverview() }
            else { releaseListReads() }
        }
    }
    var settingsPage = 0
    var scanning = false
    var repositoryMembers: [String: [Worktree]] = [:]
    var repositoryListings: [String: [TreeListing]] = [:]
    var repositoryWarnings: [String: String] = [:]
    @ObservationIgnored var repositorySync: Task<Void, Never>?
    @ObservationIgnored var registrationStamps: [String: DirectoryStamp] = [:]
    @ObservationIgnored var lastRegistrationCheck = 0.0
    var inPicker = false
    var pickerChoices: [Worktree] = []
    var pickerWarning: String?

    @ObservationIgnored var ledger = RequestLedger()
    @ObservationIgnored var lastSignal: DesktopSignal?
    @ObservationIgnored var lastForeground = false
    @ObservationIgnored var sampleVersion: UInt64 = 0
    @ObservationIgnored var loop: Task<Void, Never>?
    @ObservationIgnored var resolving: Task<Void, Never>?
    @ObservationIgnored var reading: [Worktree: Task<Void, Never>] = [:]
    @ObservationIgnored var comparing: [Worktree: Task<Void, Never>] = [:]
    @ObservationIgnored var needsReread: Set<Worktree> = []
    @ObservationIgnored var validated = Set<Worktree>()
    @ObservationIgnored var projectScan: Task<Void, Never>?
    @ObservationIgnored var pickerScan: Task<Void, Never>?
    @ObservationIgnored var baseline: Visit?
    @ObservationIgnored var focusStart = ProcessInfo.processInfo.systemUptime
    @ObservationIgnored var lastRecovery = ProcessInfo.processInfo.systemUptime
    @ObservationIgnored var lastOverview = 0.0
    @ObservationIgnored var transientCount = 0
    @ObservationIgnored var stopped = false

    init(store: LocalStore, reader: any DesktopReadingSource, preferences: Preferences,
         git: GitClient = GitClient(), resolver: WorkspaceResolver? = nil,
         coordinator: RefreshCoordinator? = nil, watchEnabled: Bool = true) {
        self.preferences = preferences
        self.git = git
        self.store = store
        self.reader = reader
        self.resolver = resolver ?? WorkspaceResolver(git: git)
        self.coordinator = coordinator ?? RefreshCoordinator { try await git.snapshot($0) }
        self.watchEnabled = watchEnabled
        do { library = try store.load() }
        catch {
            library = Library()
            configurationReadable = false
            storeWarning = error.localizedDescription
        }
    }

    func start() {
        stopped = false
        if let pinned = library.pinned { showPinned(pinned) }
        poll()
    }

    func stop() {
        stopped = true
        sampleVersion &+= 1
        loop?.cancel()
        projectScan?.cancel()
        repositorySync?.cancel()
        cancelSelection()
        store.flush()
    }

    /// A refresh restarts the loop, so it never stacks a second timer on a slow SQLite read.
    func poll(refresh: Bool = false) {
        guard !stopped else { return }
        loop?.cancel()
        sampleVersion &+= 1
        let version = sampleVersion
        loop = Task { [weak self] in
            var first = true
            while let self, !self.stopped, self.sampleVersion == version, !Task.isCancelled {
                if library.pinned == nil || menuPresented || (first && refresh) {
                    let input = await reader.sample(force: first, verifyTitle: preferences.verifyTitle)
                    guard sampleVersion == version, !Task.isCancelled else { return }
                    accept(input, revalidate: first && refresh)
                    if menuPresented {
                        await updateConcurrency(input)
                        guard sampleVersion == version, !Task.isCancelled else { return }
                    }
                }
                maintenance()
                first = false
                let delay = pollDelay
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            }
        }
    }

    /// Only a visible, confirmed single checkout needs activity data. A change of
    /// selection or a cancelled poll must invalidate all in-flight results.
    private func updateConcurrency(_ input: DesktopReading) async {
        guard input.window.running, case .local(let anchor) = input.observation.signal,
              focus.session == anchor || focus.mode == .fixed, focus.phase == .ready, !inPicker,
              focus.targets.count == 1, let tree = focus.targets.first, !tree.isBare,
              focusedSnapshot(tree) != nil else {
            concurrentSessionCount = nil
            return
        }
        let generation = ledger.generation
        let bindings = library.bindings
        let started = ProcessInfo.processInfo.systemUptime
        let count: Int?
        do {
            count = try await reader.workingSessions(in: tree, anchor: anchor, bindings: bindings)
        } catch {
            // Incompatible, busy or changing metadata cannot support a warning.
            count = nil
        }
        guard !Task.isCancelled, menuPresented, ledger.generation == generation else { return }
        guard !inPicker, bindings == library.bindings, focus.targets == [tree],
              focusedSnapshot(tree) != nil else {
            concurrentSessionCount = nil
            return
        }
        if activityUnavailable != (count == nil) {
            activityUnavailable = count == nil
            log("并行任务", activityUnavailable ? "状态不可核对，已隐藏提醒" : "恢复核对",
                (ProcessInfo.processInfo.systemUptime - started) * 1000)
        }
        concurrentSessionCount = count.flatMap { $0 >= 2 ? $0 : nil }
    }

    private var pollDelay: Int {
        if menuPresented, windowInfo?.running == true, library.pinned != nil || !lastForeground { return 900 }
        if library.pinned != nil || windowInfo?.frontmost != true { return 2400 }
        if transientCount > 0 { return min(2400, 160 * (1 << min(transientCount - 1, 4))) }
        return 400
    }

    private func maintenance() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastRecovery > 30 {
            lastRecovery = now
            if focus.phase == .unavailable, let pinned = library.pinned, library.allows(pinned) {
                showPinned(pinned)
            } else if watcherWarning != nil || focus.targets.contains(where: { errors[$0] != nil }) {
                refreshVisible()
                updateWatch()
            }
        }
        if overviewVisible && now - lastOverview > 30 {
            refreshOverview()
        } else if overviewVisible && showingSidebar && now - lastRegistrationCheck > 2 {
            lastRegistrationCheck = now
            syncRepositories(onlyChanged: true)
        }
    }

    func accept(_ reading: DesktopReading, revalidate: Bool = false) {
        let window = reading.window
        let observation = reading.observation
        // Keep window titles only for the lifetime of a single comparison.
        let metadata = WindowEvidence(running: window.running, frontmost: window.frontmost,
                                      count: window.count, trusted: window.trusted)
        let windowChanged = windowInfo != metadata
        if windowChanged { windowInfo = metadata }
        let entered = window.frontmost && !lastForeground
        lastForeground = window.frontmost
        guard library.pinned == nil else {
            if revalidate, let pinned = library.pinned {
                if focus.phase == .unavailable { showPinned(pinned) }
                else { refreshVisible() }
            }
            return
        }
        guard configurationReadable else {
            let message = "无法验证已保存的扫描范围，自动识别已暂停。可手动添加项目并固定工作树。"
            if focus.reason != message { reset(to: Focus(phase: .unavailable, reason: message)) }
            return
        }
        // Background route updates are not evidence of a focus switch. Preserve uncertain
        // states too, so opening GitScope cannot silently override a multi-window warning.
        if !window.frontmost, window.running, lastSignal != nil {
            if focus.session != nil, focus.mode != .last { focus.mode = .last }
            if revalidate {
                if let active = focus.session,
                   case .local(let incoming) = observation.signal, active.key == incoming.key {
                    if incoming != active {
                        lastSignal = .local(incoming)
                        resolve(incoming, mode: .last, evidence: observation.reason, force: true)
                    } else {
                        checkAgain(force: true)
                    }
                } else { refreshVisible() }
            }
            return
        }
        transientCount = reading.transient ? transientCount + 1 : 0
        let signal = observation.signal
        let changed = signal != lastSignal
        let mode: FocusMode = !window.frontmost ? .last : (observation.verified ? .current : .recent)
        let previous = lastSignal
        lastSignal = signal
        if changed || entered || revalidate || windowChanged {
            switch signal {
            case .local(let session):
                if case .local(let old) = previous,
                   old.key == session.key, old.cwd == session.cwd, old.attachments == session.attachments {
                    if focus.mode != mode { focus.mode = mode }
                    if focus.session?.name != session.name { focus.session = session }
                    if focus.evidence != observation.reason { focus.evidence = observation.reason }
                    if revalidate || entered { checkAgain(force: revalidate) }
                } else {
                    resolve(session, mode: mode, evidence: observation.reason, force: revalidate)
                }
                log("本地路由", observation.verified ? "标题已核验" : "仅路由", reading.duration)
            case .inactive(let reason):
                reset(to: Focus(phase: .inactive, reason: reason))
                log("其他页面", window.running ? "无本地项目" : "客户端退出", reading.duration)
            case .uncertain(let reason):
                reset(to: Focus(phase: .unavailable, reason: reason))
                log("会话信号", "待确认", reading.duration)
            }
        }
    }

    func reset(to next: Focus) {
        cancelSelection()
        focus = next
        trimSnapshots()
        focusStart = ProcessInfo.processInfo.systemUptime
        if let session = next.session { baseline = library.visit(for: session.key) }
        if overviewVisible {
            refreshOverview()
            updateWatch()
        }
    }

    func cancelSelection() {
        concurrentSessionCount = nil
        ledger.nextSelection()
        resolving?.cancel()
        resolving = nil
        for task in reading.values { task.cancel() }
        for task in comparing.values { task.cancel() }
        reading.removeAll()
        comparing.removeAll()
        needsReread.removeAll()
        confirmed.removeAll()
        loading.removeAll()
        summaries.removeAll()
        baseline = nil
        pickerScan?.cancel()
        inPicker = false
        pickerChoices = []
        pickerWarning = nil
        events.stop()
        watcherWarning = nil
    }

    private func resolve(_ session: LocalSession, mode: FocusMode, evidence: String, force: Bool) {
        reset(to: Focus(mode: mode, session: session, evidence: evidence))
        checkAgain(force: force)
    }

    func checkAgain(force: Bool) {
        guard configurationReadable else { return }
        guard let session = focus.session, library.pinned == nil else { refreshVisible(); return }
        resolving?.cancel()
        let generation = ledger.generation
        let binding = library.binding(for: session.key)
        let previous = library.visit(for: session.key)?.selection
        let options = library.options
        resolving = Task { [weak self, resolver] in
            let started = ProcessInfo.processInfo.systemUptime
            do {
                let result = try await resolver.resolve(session, binding: binding, options: options,
                                                        force: force, previousVisit: previous)
                guard let self, generation == ledger.generation, !Task.isCancelled else { return }
                apply(result, duration: (ProcessInfo.processInfo.systemUptime - started) * 1000)
            } catch is CancellationError {
                return
            } catch {
                guard let self, generation == ledger.generation, !Task.isCancelled else { return }
                apply(.unavailable(error.localizedDescription), duration: (ProcessInfo.processInfo.systemUptime - started) * 1000)
            }
        }
    }

    private func apply(_ result: Resolution, duration: Double) {
        resolving = nil
        switch result {
        case .selected(let trees, let reason):
            guard !trees.isEmpty, trees.allSatisfy(library.allows) else {
                apply(.unavailable("工作树不在当前允许的路径范围内，请检查扫描设置。"), duration: duration)
                return
            }
            if focus.targets != trees && !focus.targets.isEmpty {
                reset(to: Focus(mode: focus.mode, session: focus.session, evidence: focus.evidence))
            }
            focus.targets = trees
            validated.formUnion(trees)
            focus.candidates = []
            focus.phase = .ready
            focus.reason = reason
            log("目标解析", library.bindingFor(focus.session) == nil ? "唯一匹配" : "恢复绑定", duration)
            updateWatch()
            for tree in trees { request(tree, priority: true) }
            syncRepositories()
        case .choose(let choices, let reason):
            let choices = choices.filter(library.allows)
            guard !choices.isEmpty else {
                apply(.unavailable("候选工作树不在允许范围内，请检查扫描设置。"), duration: duration)
                return
            }
            validated.formUnion(choices)
            reset(to: Focus(phase: .choice, mode: focus.mode, session: focus.session,
                            candidates: choices, reason: reason, evidence: focus.evidence))
            log("目标解析", "需要选择", duration)
            loadPreviews(choices)
        case .unavailable(let message):
            reset(to: Focus(phase: .unavailable, mode: focus.mode, session: focus.session,
                            reason: message, evidence: focus.evidence))
            log("目标解析", "未能确认", duration)
        }
    }

    func pin(_ tree: Worktree) {
        guard library.allows(tree) else { notice = "此目录已超出允许范围。"; return }
        library.pinned = tree
        showPinned(tree)
    }

    func showPinned(_ tree: Worktree) {
        guard library.allows(tree) else {
            reset(to: Focus(phase: .unavailable, mode: .fixed,
                            reason: "固定目录已排除，请解除固定或调整允许位置。\n" + tree.root))
            return
        }
        reset(to: Focus(mode: .fixed, reason: "正在核对固定工作树"))
        let generation = ledger.generation
        let options = library.options
        resolving = Task { [weak self, resolver] in
            do {
                try await resolver.validate(tree, options: options)
                guard let self, !Task.isCancelled, ledger.generation == generation else { return }
                validated.insert(tree)
                focus = Focus(phase: .ready, mode: .fixed, targets: [tree], reason: "已固定到此工作树")
                updateWatch()
                request(tree, priority: true)
                syncRepositories()
            } catch {
                guard let self, !Task.isCancelled, ledger.generation == generation else { return }
                focus = Focus(phase: .unavailable, mode: .fixed, reason: "固定工作树待确认 · " + error.localizedDescription)
            }
        }
    }

    func unpin() {
        library.pinned = nil
        lastSignal = nil
        reset(to: Focus())
        poll(refresh: true)
    }

    var elapsed: Double { (ProcessInfo.processInfo.systemUptime - focusStart) * 1000 }

    func log(_ category: String, _ result: String, _ duration: Double, tree: Worktree? = nil) {
        guard preferences.diagnostics else { return }
        diagnostics.append(window: windowInfo, focus: focus, category: category, outcome: result,
                           milliseconds: duration, target: tree)
    }
}

extension Library {
    func bindingFor(_ session: LocalSession?) -> SessionBinding? {
        session.flatMap { binding(for: $0.key) }
    }
}
