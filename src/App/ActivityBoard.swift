import Foundation
import Observation

/// The inspector, including manual and pinned selections, owns one short-lived
/// historical reader. It never changes focus or creates a session binding.
@MainActor @Observable
final class ActivityBoard {
    enum Filter: String, CaseIterable { case all = "全部", edited = "有编辑", running = "运行中" }

    struct Request: Equatable {
        let tree: Worktree
        let branch: String?
        let head: String?
        let options: ScanOptions
        let bindings: [SessionBinding]
        let revision: Int
        let profile: String?

        @MainActor init(snapshot: GitSnapshot, model: ScopeModel) {
            tree = snapshot.tree
            branch = snapshot.branch
            head = snapshot.head
            options = model.library.options
            bindings = model.library.bindings
            revision = model.activityRevision
            profile = model.focus.session?.key.profile
        }
    }

    private(set) var listings: [TreeListing] = []
    private(set) var checkouts: [ActivityCheckout] = []
    private(set) var activity = SessionActivity()
    private(set) var loading = false
    private(set) var inventoryError: String?
    private(set) var sessionError: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var context: Request?
    @ObservationIgnored private var pendingCheckout: Worktree?

    var search = ""
    var filter = Filter.all
    var target: ActivityTarget? {
        didSet { if target != oldValue { file = nil } }
    }
    var file: Data?
    var selection: SessionKey?

    var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    func containsQuery(_ link: SessionLink) -> Bool {
        let term = query
        return !term.isEmpty && (link.target.branch.label.localizedCaseInsensitiveContains(term)
            || link.files.contains { $0.path.localizedCaseInsensitiveContains(term) })
    }

    var filtered: [SessionEntry] {
        let term = query
        let entries = target.map { activity.matches($0, file: file).map(\.session) } ?? activity.sessions
        return entries.filter { entry in
            if filter == .running && !entry.running { return false }
            let titleMatches = term.isEmpty || entry.name.localizedCaseInsensitiveContains(term)
            return entry.links.contains { link in
                (target == nil || target == link.target)
                    && (filter != .edited || link.evidence == .edited)
                    && (filter != .running || target == nil || link.recentlyActive)
                    && (titleMatches || containsQuery(link))
            }
        }
    }

    func show(_ key: SessionKey? = nil, on target: ActivityTarget? = nil, file: Data? = nil, search: String = "") {
        pendingCheckout = nil
        selection = key
        self.target = target
        self.file = file
        self.search = search
        filter = .all
    }

    func showCheckout(_ tree: Worktree) {
        show(on: checkouts.first { $0.tree == tree }?.target)
        if target == nil { pendingCheckout = tree }
    }

    func clear() {
        generation &+= 1
        context = nil
        activity = SessionActivity()
        listings = []
        checkouts = []
        inventoryError = nil
        sessionError = nil
        loading = false
        show()
    }

    func checkout(for row: TreeListing) -> ActivityCheckout? {
        checkouts.first { $0.tree.root == WorkspaceScope.stablePath(row.path) }
    }

    func observe(_ request: Request, model: ScopeModel) async {
        if let context, context.tree.repositoryID != request.tree.repositoryID
            || context.options != request.options || context.profile != request.profile
            || context.bindings != request.bindings {
            clear()
        }
        context = request
        generation &+= 1
        let token = generation
        let reader = model.reader.makeActivityReader()
        loading = true
        var nextInventory = 0.0
        var stamps: [DirectoryStamp?] = []
        while !Task.isCancelled, token == generation, model.overviewVisible, model.browsing == request.tree {
            do {
                let now = ProcessInfo.processInfo.systemUptime
                let current = await model.resolver.activityStamps(checkouts.map(\.tree))
                try Task.checkCancellation()
                if nextInventory <= now || current != stamps {
                    let inventory = try await model.resolver.repositoryInventory([request.tree], options: request.options)
                    try Task.checkCancellation()
                    guard token == generation else { return }
                    let verified = inventory.trees.compactMap { tree -> (Worktree, TreeListing)? in
                        guard !tree.isBare && model.library.allows(tree) else { return nil }
                        guard let row = inventory.listings.first(where: {
                            !$0.prunable && WorkspaceScope.stablePath($0.path) == tree.root
                        }) else { return nil }
                        return (tree, row)
                    }
                    stamps = await model.resolver.activityStamps(verified.map { $0.0 })
                    var fresh: [ActivityCheckout] = []
                    for (tree, row) in verified {
                        try Task.checkCancellation()
                        let timeline = (try? await model.git.branchTimeline(tree, listing: row)) ?? BranchTimeline()
                        fresh.append(ActivityCheckout(tree: tree, listing: row, timeline: timeline))
                    }
                    try Task.checkCancellation()
                    guard token == generation else { return }
                    if listings != inventory.listings { listings = inventory.listings }
                    if fresh != checkouts {
                        if fresh.map(\.target) != checkouts.map(\.target) { activity = SessionActivity() }
                        checkouts = fresh
                    }
                    if let pendingCheckout, let checkout = fresh.first(where: { $0.tree == pendingCheckout }) {
                        target = checkout.target
                        self.pendingCheckout = nil
                    }
                    inventoryError = nil
                    nextInventory = now + 30
                }
                guard let reader else { throw CodexReadError.unavailable }
                let result = try await reader.sessions(in: checkouts, bindings: request.bindings,
                                                       exclusions: request.options.excludedNames,
                                                       visits: model.library.visits.map(\.selection.key))
                let latest = await model.resolver.activityStamps(checkouts.map(\.tree))
                try Task.checkCancellation()
                guard token == generation else { return }
                guard latest == stamps else {
                    nextInventory = 0
                    try await Task.sleep(for: .milliseconds(200))
                    continue
                }
                if result != activity { activity = result }
                sessionError = nil
                if let target, !checkouts.contains(where: { $0.target == target }),
                   !result.sessions.contains(where: { entry in
                    entry.links.contains { $0.target == target }
                }) { self.target = nil }
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, token == generation else { return }
                if let error = error as? CodexReadError {
                    sessionError = error == .unavailable ? "打开 Codex 本地会话后重试" : error.localizedDescription
                } else {
                    nextInventory = 0
                    listings = []
                    checkouts = []
                    inventoryError = error.localizedDescription
                }
                activity = SessionActivity()
            }
            loading = false
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }
}
