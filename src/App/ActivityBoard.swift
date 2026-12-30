import Foundation
import Observation

/// Shared by the repository drawer and the Token page. No selection or binding is changed here.
@MainActor @Observable
final class ActivityBoard {
    struct Request: Equatable {
        let tree: Worktree?
        let branch: String?
        let head: String?
        let options: ScanOptions
        let bindings: [SessionBinding]
        let revision: Int
        let profile: String?

        @MainActor init(snapshot: GitSnapshot?, model: ScopeModel) {
            tree = snapshot?.tree
            branch = snapshot?.branch
            head = snapshot?.head
            options = model.library.options
            bindings = model.library.bindings
            revision = model.activityRevision
            profile = model.focus.session?.key.profile
        }
    }

    private(set) var context: Request?
    private(set) var listings: [TreeListing] = []
    private(set) var trees: [Worktree] = []
    private var treesByRoot: [String: Worktree] = [:]
    private var listingsByRoot: [String: TreeListing] = [:]
    let usage = UsageBoard()
    private(set) var activity = SessionActivity()
    var editors: [Worktree: [WorktreeEditor]] { activity.editors }
    private(set) var loading = false
    private(set) var inventoryError: String?
    private(set) var sessionError: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var lastRefresh = 0

    func clear(keepingDisclosure: Bool = false) {
        generation &+= 1
        usage.clear(keepingDisclosure: keepingDisclosure)
        context = nil
        setInventory(listings: [], trees: [])
        activity = SessionActivity()
        inventoryError = nil
        sessionError = nil
        loading = false
    }

    private func setInventory(listings: [TreeListing], trees: [Worktree]) {
        if self.listings != listings {
            listingsByRoot = Dictionary(listings.map { (WorkspaceScope.stablePath($0.path), $0) },
                                        uniquingKeysWith: { first, _ in first })
            self.listings = listings
        }
        if self.trees != trees {
            treesByRoot = Dictionary(trees.map { ($0.root, $0) }, uniquingKeysWith: { first, _ in first })
            activity = SessionActivity()
            self.trees = trees
        }
    }

    func tree(for row: TreeListing) -> Worktree? {
        guard !row.bare, !row.prunable else { return nil }
        return treesByRoot[WorkspaceScope.stablePath(row.path)]
    }

    func listing(for tree: Worktree) -> TreeListing? { listingsByRoot[tree.root] }

    func name(of editor: WorktreeEditor) -> String {
        let duplicate = editors.values.joined().contains { $0.name == editor.name && $0.id != editor.id }
        return duplicate ? editor.name + " · " + editor.id.id.suffix(6) : editor.name
    }

    func observe(_ request: Request, model: ScopeModel) async {
        guard !Task.isCancelled else { return }
        clear(keepingDisclosure: true)
        let token = generation
        defer { if token == generation { clear(keepingDisclosure: true) } }
        let reader = model.reader.makeActivityReader()
        loading = true
        var nextInventory = 0.0
        var stamps: [DirectoryStamp?] = []
        while !Task.isCancelled, token == generation, model.overviewVisible, model.browsing == request.tree {
            do {
                let now = ProcessInfo.processInfo.systemUptime
                let current = await model.resolver.activityStamps(trees)
                try Task.checkCancellation()
                guard token == generation else { return }
                let changed = current != stamps
                let refreshing = nextInventory <= now || changed
                if refreshing, let anchor = request.tree {
                    if changed { activity = SessionActivity() }
                    let inventory = try await model.resolver.repositoryInventory([anchor], options: request.options)
                    try Task.checkCancellation()
                    let verified = inventory.trees.filter { !$0.isBare && model.library.allows($0) }
                    stamps = await model.resolver.activityStamps(verified)
                    try Task.checkCancellation()
                    guard token == generation else { return }
                    setInventory(listings: inventory.listings, trees: verified)
                    if context != request { context = request }
                    if verified.isEmpty { usage.showProject() }
                    inventoryError = nil
                    nextInventory = now + 30
                }
                // Status filters cover the whole repository, including offscreen or filtered rows.
                // Closing the sidebar cancels its reads, so resume any missing sibling summaries.
                let force = changed || request.revision != lastRefresh
                lastRefresh = request.revision
                for tree in trees where tree != request.tree && !model.focus.targets.contains(tree) &&
                    !model.loading.contains(tree) {
                    let missing = model.overviewStatus(tree) == nil && model.errors[tree] == nil
                    if missing || force || (refreshing && !model.showingSidebar) {
                        model.request(tree, priority: false, maxAge: force ? 0 : 30)
                    }
                }
                let result: SessionActivity
                do {
                    guard let reader else { throw CodexReadError.unavailable }
                    // Other repositories are eligible for editing indicators only while the drawer
                    // is visible. Their sessions never enter this project's Token report.
                    let others = model.showingSidebar ? model.knownTrees.filter {
                        $0.repositoryID != request.tree?.repositoryID && !$0.isBare &&
                            model.overviewStatus($0) != nil && model.repositoryWarnings[$0.repositoryID] == nil
                    } : []
                    result = try await reader.activity(in: trees + others, bindings: request.bindings,
                                                      exclusions: request.options.excludedNames,
                                                      visits: model.library.visits.map(\.selection.key))
                } catch let error as CodexReadError { throw error }
                catch is CancellationError { return }
                catch { throw CodexReadError.unavailable }
                let latest = await model.resolver.activityStamps(trees)
                try Task.checkCancellation()
                guard token == generation else { return }
                guard latest == stamps else {
                    activity = SessionActivity()
                    nextInventory = 0
                    try await Task.sleep(for: .milliseconds(200))
                    continue
                }
                // Only the browsed and followed trees receive filesystem events.
                // Keep sibling counts current during edits and once more when editing stops.
                for tree in Set(editors.keys).union(result.editors.keys) where tree != request.tree &&
                    !model.focus.targets.contains(tree) && !model.loading.contains(tree) {
                    model.request(tree, priority: false, maxAge: result.editors[tree] == editors[tree] ? 6 : 0)
                }
                if result != activity { activity = result }
                sessionError = nil
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, token == generation else { return }
                activity = SessionActivity()
                if let error = error as? CodexReadError {
                    sessionError = error.localizedDescription
                } else {
                    nextInventory = 0
                    setInventory(listings: [], trees: [])
                    inventoryError = error.localizedDescription
                }
            }
            loading = false
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }
}
