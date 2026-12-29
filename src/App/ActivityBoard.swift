import Foundation
import Observation

/// Owned by the worktree tab. Nothing here selects a repository or changes a binding.
@MainActor @Observable
final class ActivityBoard {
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
    private(set) var trees: [Worktree] = []
    private(set) var editors: [Worktree: [WorktreeEditor]] = [:]
    private(set) var loading = false
    private(set) var inventoryError: String?
    private(set) var sessionError: String?
    @ObservationIgnored private var generation = 0

    func clear() {
        generation &+= 1
        listings = []
        trees = []
        editors = [:]
        inventoryError = nil
        sessionError = nil
        loading = false
    }

    func tree(for row: TreeListing) -> Worktree? {
        guard !row.bare, !row.prunable else { return nil }
        return trees.first { $0.root == WorkspaceScope.stablePath(row.path) }
    }

    func name(of editor: WorktreeEditor) -> String {
        let duplicate = editors.values.joined().contains { $0.name == editor.name && $0.id != editor.id }
        return duplicate ? editor.name + " · " + editor.id.id.suffix(6) : editor.name
    }

    func observe(_ request: Request, model: ScopeModel) async {
        guard !Task.isCancelled else { return }
        clear()
        let token = generation
        defer { if token == generation { clear() } }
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
                if nextInventory <= now || current != stamps {
                    if current != stamps { editors = [:] }
                    let inventory = try await model.resolver.repositoryInventory([request.tree], options: request.options)
                    try Task.checkCancellation()
                    let verified = inventory.trees.filter { !$0.isBare && model.library.allows($0) }
                    stamps = await model.resolver.activityStamps(verified)
                    try Task.checkCancellation()
                    guard token == generation else { return }
                    if listings != inventory.listings { listings = inventory.listings }
                    if trees != verified { editors = [:]; trees = verified }
                    inventoryError = nil
                    nextInventory = now + 30
                }
                let result: [Worktree: [WorktreeEditor]]
                do {
                    guard let reader else { throw CodexReadError.unavailable }
                    result = try await reader.editors(in: trees, bindings: request.bindings,
                                                      exclusions: request.options.excludedNames,
                                                      visits: model.library.visits.map(\.selection.key))
                } catch let error as CodexReadError { throw error }
                catch is CancellationError { return }
                catch { throw CodexReadError.unavailable }
                let latest = await model.resolver.activityStamps(trees)
                try Task.checkCancellation()
                guard token == generation else { return }
                guard latest == stamps else {
                    editors = [:]
                    nextInventory = 0
                    try await Task.sleep(for: .milliseconds(200))
                    continue
                }
                // Only the browsed and followed trees receive filesystem events.
                // Keep sibling counts current during edits and once more when editing stops.
                for tree in Set(editors.keys).union(result.keys) where tree != request.tree &&
                    !model.focus.targets.contains(tree) && !model.loading.contains(tree) {
                    model.request(tree, priority: false, maxAge: result[tree] == editors[tree] ? 6 : 0)
                }
                if result != editors { editors = result }
                sessionError = nil
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, token == generation else { return }
                editors = [:]
                if let error = error as? CodexReadError {
                    sessionError = error.localizedDescription
                } else {
                    nextInventory = 0
                    listings = []
                    trees = []
                    inventoryError = error.localizedDescription
                }
            }
            loading = false
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }
}
