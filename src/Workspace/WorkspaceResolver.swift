import Darwin
import Foundation

protocol WorkspaceProbing: Sendable {
    func probe(_ directory: String) async throws -> Worktree?
    func worktrees(_ tree: Worktree) async throws -> [TreeListing]
}

extension GitClient: WorkspaceProbing {}

/// Resolves identity only. A branch, a commit date or a dirty file never identifies a session.
actor WorkspaceResolver {
    private struct Target: Equatable {
        let tree: Worktree
        let locked: Bool
    }

    private struct Discovery {
        var targets: [Target] = []
        var warnings: [String] = []
        var owner: Worktree?
        var cached = false
        var hasDirectoryMatch = false
        var verifiedTransfer = false

        var trees: [Worktree] { targets.map(\.tree) }

        mutating func append(_ target: Target) {
            if !targets.contains(where: { $0.tree == target.tree }) { targets.append(target) }
        }
    }

    private struct CacheEntry {
        let options: ScanOptions
        let stamps: [DirectoryStamp]
        let discovery: Discovery
        let timestamp = ProcessInfo.processInfo.systemUptime

        init?(options: ScanOptions, stamps: [DirectoryStamp], discovery: Discovery) {
            self.options = options
            self.discovery = discovery
            var sources = stamps
            for tree in discovery.trees where !tree.isBare && tree.gitDir != tree.root + "/.git" {
                // Reverse ownership can change without a single edit in the scanned directory.
                for file in tree.isLinked ? ["gitdir", "commondir"] : ["config"] {
                    guard let stamp = DirectoryStamp(tree.gitDir + "/" + file) else { return nil }
                    sources.append(stamp)
                }
            }
            self.stamps = sources
        }

        func valid(for requested: ScanOptions) -> Bool {
            options == requested && ProcessInfo.processInfo.systemUptime - timestamp < 20 &&
                stamps.allSatisfy(\.isCurrent)
        }
    }

    private let git: any WorkspaceProbing
    private var cache: [String: CacheEntry] = [:]
    private var lastSelection: [SessionKey: SessionBinding] = [:]
    private var pending: [SessionKey: UUID] = [:]
    private var latestScan: [String: UUID] = [:]

    init(git: GitClient) { self.git = git }
    init(probe: any WorkspaceProbing) { self.git = probe }

    func clear(_ key: SessionKey) {
        lastSelection.removeValue(forKey: key)
        pending.removeValue(forKey: key)
    }

    func validate(_ tree: Worktree, options: ScanOptions) async throws {
        _ = try await validate([tree], scope: WorkspaceScope(options))
    }

    func registrationStamp(_ tree: Worktree) -> DirectoryStamp? {
        DirectoryStamp(tree.commonDir + "/worktrees")
    }

    /// A sibling can switch branches without changing the browsed checkout or its HEAD hash.
    func activityStamps(_ trees: [Worktree]) -> [DirectoryStamp?] {
        guard let first = trees.first else { return [] }
        return [registrationStamp(first)] + trees.flatMap {
            [DirectoryStamp($0.gitDir + "/HEAD"), DirectoryStamp($0.gitDir + "/logs/HEAD"),
             DirectoryStamp($0.root + "/.git")]
        }
    }

    /// Sidebar discovery is independent of the session's selection and bindings.
    func repositoryTrees(_ known: [Worktree], options: ScanOptions) async throws -> [Worktree] {
        try await repositoryInventory(known, options: options).trees
    }

    func repositoryInventory(_ known: [Worktree], options: ScanOptions) async throws
        -> (trees: [Worktree], listings: [TreeListing]) {
        guard let first = known.first else { return ([], []) }
        let scope = WorkspaceScope(options)
        var anchor = first
        // A saved linked checkout may already have been removed. Only use the
        // inferred main checkout if its common directory still has the same identity.
        if first.isLinked {
            let common = URL(fileURLWithPath: first.commonDir, isDirectory: true)
            let root = common.lastPathComponent == ".git" ? common.deletingLastPathComponent().path : common.path
            if let path = try? scope.directory(root), path == root,
               let main = try? await git.probe(path), main.root == path, !main.isLinked,
               main.repositoryID == first.repositoryID {
                anchor = main
            }
        }
        guard try scope.directory(anchor.root) == anchor.root else { throw GitReadError.identityChanged }
        let rows = try await git.worktrees(anchor)
        let root = WorkspaceScope.stablePath(anchor.root)
        guard rows.contains(where: { !$0.prunable && WorkspaceScope.stablePath($0.path) == root })
        else { throw GitOwnershipError.invalidRegistration }

        let previous = Dictionary(grouping: known, by: { WorkspaceScope.stablePath($0.root) })
        var trees = [anchor]
        for row in rows {
            try Task.checkCancellation()
            let path = WorkspaceScope.stablePath(row.path)
            guard path != root else { continue }
            do {
                guard !row.prunable, try scope.directory(row.path) == path else {
                    throw GitOwnershipError.invalidRegistration
                }
                _ = try WorkspaceScope.marker(in: path)
                guard let tree = try await git.probe(path), tree.root == path,
                      tree.repositoryID == anchor.repositoryID else { throw GitReadError.identityChanged }
                trees.append(tree)
            } catch {
                try propagateCancellation(error)
                // A registered but temporarily unreadable tree still needs its error row.
                if let saved = previous[path]?.first { trees.append(saved) }
            }
        }
        // Git can omit registrations when their metadata is unreadable. Only
        // discard a missing row once its private registration is gone as well.
        let directories = Set(trees.map(\.gitDir))
        for tree in known where tree.isLinked && !directories.contains(tree.gitDir) {
            var info = stat()
            if lstat(tree.gitDir, &info) == 0 || errno != ENOENT {
                throw GitOwnershipError.invalidRegistration
            }
        }
        return (trees, rows)
    }

    func scan(_ directory: String, options: ScanOptions, force: Bool) async throws -> ScanResult {
        let scope = WorkspaceScope(options)
        do {
            let path = try scope.directory(directory)
            let result = try await discover(path, scope: scope, force: force)
            return ScanResult(trees: result.trees, warnings: result.warnings)
        } catch {
            try propagateCancellation(error)
            return ScanResult(trees: [], warnings: [error.localizedDescription])
        }
    }

    /// Editing a previous choice must include the original external worktree attachments.
    /// Browsing these candidates never changes the last automatic selection.
    func scan(_ session: LocalSession, options: ScanOptions, force: Bool) async throws -> ScanResult {
        let scope = WorkspaceScope(options)
        do {
            let cwd = try scope.directory(session.cwd)
            let result = try await candidates(session, cwd: cwd, previous: nil, scope: scope, force: force)
            return ScanResult(trees: result.trees, warnings: result.warnings)
        } catch {
            try propagateCancellation(error)
            return ScanResult(trees: [], warnings: [error.localizedDescription])
        }
    }

    func resolve(_ session: LocalSession, binding: SessionBinding?,
                 options: ScanOptions, force: Bool, previousVisit: SessionBinding? = nil) async throws -> Resolution {
        try Task.checkCancellation()
        let key = session.key
        let ticket = UUID()
        pending[key] = ticket
        defer { if pending[key] == ticket { pending.removeValue(forKey: key) } }
        let explicit = binding?.key == key ? binding : nil
        let recorded = previousVisit?.key == key ? previousVisit : nil
        let previous = explicit ?? lastSelection[key] ?? recorded
        let scope = WorkspaceScope(options)
        let evidence = SessionBinding.resolvePaths(session)
        let result: Resolution
        do {
            switch Result(catching: { try scope.directory(session.cwd) }) {
            case .success(let cwd):
                result = try await resolve(session, cwd: cwd, previous: previous, explicit: explicit != nil,
                                           evidence: evidence, scope: scope, force: force)
            case .failure(let issue):
                guard let choice = explicit, !choice.trees.isEmpty, choice.cwd == session.cwd,
                      Set(choice.attachments) == Set(session.attachments), choice.resolvedPaths == evidence,
                      let base = WorkspaceScope.canonical(session.cwd),
                      choice.trees.allSatisfy({ $0.root != base && WorkspaceScope.contains($0.root, in: base) })
                else { throw issue }
                // Home, a volume root or a parent outside the allowed list must never be scanned.
                // An explicitly chosen, narrower descendant can be validated on its own.
                let verified = try await validate(choice.trees, scope: scope)
                result = .selected(choice.trees, reason: describe("已核对手动选择的子目录", verified))
            }
        } catch {
            try propagateCancellation(error)
            result = .unavailable(error.localizedDescription)
        }
        try Task.checkCancellation()
        guard pending[key] == ticket else { throw CancellationError() }
        if case let .selected(trees, _) = result {
            guard SessionBinding.resolvePaths(session) == evidence else {
                return .unavailable("识别期间路径指向已变化，请刷新后重新确认。")
            }
            lastSelection[key] = SessionBinding(session: session, trees: trees, resolvedPaths: evidence)
        }
        return result
    }

    private func resolve(_ session: LocalSession, cwd: String, previous: SessionBinding?,
                         explicit: Bool, evidence: [String: String], scope: WorkspaceScope, force: Bool) async throws -> Resolution {
        var failure: String?
        if let previous {
            if previous.cwd != session.cwd || Set(previous.attachments) != Set(session.attachments)
                || previous.resolvedPaths != evidence {
                let changed = previous.resolvedPaths?.first(where: { evidence[$0.key] != $0.value })
                let path = changed?.value ?? previous.trees.first?.root ?? previous.cwd
                failure = "会话目录或工作树附件已变化，请重新确认。原路径 · \(path)"
            } else if explicit && !previous.trees.isEmpty {
                do {
                    let verified = try await validate(previous.trees, scope: scope)
                    return .selected(previous.trees, reason: describe("已按此会话的选择恢复", verified))
                } catch {
                    try propagateCancellation(error)
                    failure = "原选择已失效，请重新确认。\(error.localizedDescription)"
                }
            }
        }

        let mayTransfer = !explicit && previous?.resolvedPaths != nil
        var found = try await candidates(session, cwd: cwd, previous: mayTransfer ? previous : nil,
                                         scope: scope, force: force || failure != nil)
        if found.verifiedTransfer && found.targets.count == 1 && found.warnings.isEmpty {
            return .selected(found.trees, reason: describe("工作目录和附件已共同移交至独立工作树", found.targets))
        }
        if failure == nil, let missing = previous?.trees.first(where: { !found.trees.contains($0) }) {
            failure = "原工作树已变化，请重新确认 · \(missing.root)"
        }
        if let failure { found.warnings.insert(failure, at: 0) }
        if found.targets.isEmpty {
            return .unavailable(found.warnings.first ?? "没有发现 Git 仓库 · \(cwd)")
        }
        if let warning = found.warnings.first {
            return .choose(found.trees, reason: warning)
        }
        guard found.targets.count == 1 else {
            let reason = session.attachments.isEmpty ? "目录包含多个仓库，请选择此会话使用的工作树" :
                "工作目录与附件存在多个候选，请确认此会话使用的工作树"
            return .choose(found.trees, reason: reason)
        }
        guard found.hasDirectoryMatch else {
            return .choose(found.trees, reason: "只有附件指向工作树，请确认当前归属")
        }

        let reason = found.owner == nil ? "项目目录中的唯一仓库" :
            (session.attachments.isEmpty ? "会话工作目录所属工作树" : "工作目录与工作树附件一致")
        if found.cached {
            // Never activate a path solely on the strength of a cached parent-directory scan.
            do {
                found.targets = try await validate(found.trees, scope: scope)
            } catch {
                try propagateCancellation(error)
                cache.removeValue(forKey: cwd)
                return .unavailable("原工作树已失效，请重新扫描。\(error.localizedDescription)")
            }
        }
        return .selected(found.trees, reason: describe(reason, found.targets))
    }

    private func candidates(_ session: LocalSession, cwd: String, previous: SessionBinding?,
                            scope: WorkspaceScope, force: Bool) async throws -> Discovery {
        var found = try await discover(cwd, scope: scope, force: force)
        // Creating .git above the scanned directory leaves every descendant stamp unchanged.
        if found.cached, found.targets.count == 1, !scope.options.nested,
           let current = try await inspect(cwd, scope: scope, exact: false) {
            cache.removeValue(forKey: cwd)
            found = Discovery(targets: [current], owner: current.tree)
        }
        found.hasDirectoryMatch = !found.targets.isEmpty
        for attachment in Set(session.attachments).sorted(by: { $0.root < $1.root }) {
            do {
                let path = try scope.directory(attachment.root)
                let target: Target
                if !found.cached, let known = found.targets.first(where: { $0.tree.root == path }) {
                    target = known
                } else {
                    guard let checked = try await inspect(path, scope: scope, exact: true) else {
                        throw WorkspaceIssue("附件已不再指向工作树 · \(attachment.root)")
                    }
                    target = checked
                    found.append(target)
                }
                if let raw = attachment.workspaceRoot {
                    let base = try scope.directory(raw)
                    if base != cwd && base != path && !WorkspaceScope.contains(path, in: base) {
                        guard let related = try await inspect(base, scope: scope, exact: false),
                              related.tree.commonDir == target.tree.commonDir else {
                            throw WorkspaceIssue("工作树与原项目不一致 · \(raw)")
                        }
                        // Follow a transfer only when the new directory and attachment match
                        // a registered linked tree and the original identity is still valid.
                        if let previous, previous.trees == [related.tree],
                           session.attachments.count == 1, !previous.attachments.contains(attachment),
                           WorkspaceScope.canonical(previous.cwd) == base, related.tree.root == base,
                           target.tree.isLinked, found.owner == target.tree, path == cwd {
                            found.verifiedTransfer = true
                        }
                    }
                }
            } catch {
                try propagateCancellation(error)
                found.warnings.append("附件待确认 · \(attachment.root)。\(error.localizedDescription)")
            }
        }
        return found
    }

    private func validate(_ trees: [Worktree], scope: WorkspaceScope) async throws -> [Target] {
        var result: [Target] = []
        for tree in trees {
            let path = try scope.directory(tree.root)
            do {
                guard let checked = try await inspect(path, scope: scope, exact: true), checked.tree == tree else {
                    throw WorkspaceIssue("工作树身份已变化 · \(tree.root)")
                }
                result.append(checked)
            } catch {
                try propagateCancellation(error)
                if error is WorkspaceIssue { throw error }
                throw WorkspaceIssue("\(error.localizedDescription) · \(tree.root)")
            }
        }
        return result
    }

    private func inspect(_ path: String, scope: WorkspaceScope, exact: Bool) async throws -> Target? {
        try Task.checkCancellation()
        _ = try WorkspaceScope.marker(in: path)
        guard let tree = try await git.probe(path) else { return nil }
        guard WorkspaceScope.contains(path, in: tree.root), !exact || tree.root == path,
              try scope.directory(tree.root) == tree.root else {
            throw WorkspaceIssue("Git 返回的工作树与路径不一致 · \(path)")
        }
        if tree.root != path { _ = try WorkspaceScope.marker(in: tree.root) }
        if tree.isLinked {
            let rows = try await git.worktrees(tree)
            let physicalRoot = WorkspaceScope.physical(tree.root)
            guard let entry = rows.first(where: { $0.path == tree.root || $0.path == physicalRoot }),
                  !entry.prunable, !entry.bare else {
                throw WorkspaceIssue("独立工作树已失效或未登记 · \(tree.root)")
            }
            return Target(tree: tree, locked: entry.locked)
        }
        return Target(tree: tree, locked: false)
    }

    private func discover(_ path: String, scope: WorkspaceScope, force: Bool) async throws -> Discovery {
        try Task.checkCancellation()
        if !force, let entry = cache[path], entry.valid(for: scope.options) {
            var found = entry.discovery
            found.cached = true
            return found
        }
        cache.removeValue(forKey: path)
        let ticket = UUID()
        latestScan[path] = ticket
        defer { if latestScan[path] == ticket { latestScan.removeValue(forKey: path) } }
        var result = Discovery()
        if let owner = try await inspect(path, scope: scope, exact: false) {
            result.owner = owner.tree
            result.append(owner)
            if !scope.options.nested || owner.tree.isBare { return result }
        }
        let index = try WorkspaceIndex.discover(in: path, scope: scope)
        result.warnings = index.warnings
        for child in index.paths.sorted() {
            do {
                let canonical = try scope.directory(child)
                guard WorkspaceScope.contains(canonical, in: path),
                      let target = try await inspect(canonical, scope: scope, exact: true) else {
                    throw WorkspaceIssue("工作树标记失效 · \(child)")
                }
                result.append(target)
            } catch {
                try propagateCancellation(error)
                if result.warnings.count < 3 { result.warnings.append(error.localizedDescription) }
            }
        }
        try Task.checkCancellation()
        if !index.stamps.allSatisfy(\.isCurrent) {
            result.warnings.append("扫描期间目录已变化，请重新扫描")
        } else if result.warnings.isEmpty, latestScan[path] == ticket, result.owner == nil {
            if cache.count >= 12, let first = cache.min(by: { $0.value.timestamp < $1.value.timestamp }) {
                cache.removeValue(forKey: first.key)
            }
            cache[path] = CacheEntry(options: scope.options, stamps: index.stamps, discovery: result)
        }
        return result
    }

    private func describe(_ text: String, _ targets: [Target]) -> String {
        targets.contains(where: \.locked) ? "\(text) · 含已锁定工作树" : text
    }

    private func propagateCancellation(_ error: Error) throws {
        if error is CancellationError { throw error }
        try Task.checkCancellation()
    }
}
