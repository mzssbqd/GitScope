import Foundation

struct SidebarRepository: Identifiable {
    let id: String
    var trees: [Worktree]
    let projects: [ProjectGroup]

    var directory: String {
        if let main = trees.first(where: { !$0.isLinked }) { return main.root }
        let common = URL(fileURLWithPath: trees[0].commonDir, isDirectory: true)
        return common.lastPathComponent == ".git" ? common.deletingLastPathComponent().path : common.path
    }

    var name: String { URL(fileURLWithPath: directory).lastPathComponent }
}

extension ScopeModel {
    /// Project directories are scan settings, not section identifiers. A parent
    /// directory can contribute to several repositories and vice versa.
    var groups: [SidebarRepository] {
        var sources = focus.targets
        sources += library.projects.flatMap(\.trees)
        sources += focus.candidates
        sources += library.visits.flatMap(\.selection.trees)
        var seen = Set<Worktree>()
        var order: [String] = []
        var seeds: [String: [Worktree]] = [:]
        for tree in sources where library.allows(tree) && seen.insert(tree).inserted {
            if seeds[tree.repositoryID] == nil { order.append(tree.repositoryID) }
            seeds[tree.repositoryID, default: []].append(tree)
        }
        return order.compactMap { id in
            let members = repositoryMembers[id] ?? seeds[id] ?? []
            let trees = members.filter(library.allows).sorted {
                if $0.isLinked != $1.isLinked { return !$0.isLinked }
                return $0.root.localizedStandardCompare($1.root) == .orderedAscending
            }
            guard !trees.isEmpty else { return nil }
            let projects = library.projects.filter { $0.trees.contains { $0.repositoryID == id } }
            return SidebarRepository(id: id, trees: trees, projects: projects)
        }
    }

    var knownTrees: [Worktree] { groups.flatMap(\.trees) }

    func syncRepositories(onlyChanged: Bool = false) {
        guard overviewVisible, showingSidebar, !stopped else { return }
        if onlyChanged && repositorySync != nil { return }
        repositorySync?.cancel()
        let repositories = groups
        let options = library.options
        let stamps = registrationStamps
        repositorySync = Task(priority: .utility) { [weak self, resolver] in
            for repository in repositories {
                guard !Task.isCancelled else { return }
                let id = repository.id
                let stamp = await resolver.registrationStamp(repository.trees[0])
                if onlyChanged, stamps[id] == stamp { continue }
                do {
                    let inventory = try await resolver.repositoryInventory(repository.trees, options: options)
                    guard let self, !Task.isCancelled else { return }
                    registrationStamps[id] = stamp
                    repositoryWarnings[id] = nil
                    if repositoryListings[id] != inventory.listings { repositoryListings[id] = inventory.listings }
                    applyMembership(inventory.trees, to: repository)
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    repositoryWarnings[id] = error.localizedDescription
                }
            }
            if !Task.isCancelled { self?.repositorySync = nil }
        }
    }

    private func applyMembership(_ trees: [Worktree], to repository: SidebarRepository) {
        let members = Set(trees)
        let old = Set(repository.trees)
        if repositoryMembers[repository.id] != trees { repositoryMembers[repository.id] = trees }
        for tree in members.subtracting(old) where !focus.targets.contains(tree) {
            request(tree, priority: false, maxAge: 30)
        }
        let removed = old.subtracting(members)
        guard !removed.isEmpty else { return }
        for tree in removed where !focus.targets.contains(tree) { discardStatus(tree) }
        if let browsing, removed.contains(browsing) { browse(nil) }

        // Keep monitoring the repository when a manually added checkout goes away.
        // Never rewrite session evidence, explicit bindings or a pinned target.
        guard let main = trees.first(where: { !$0.isLinked }) else { return }
        var projects = library.projects
        for project in repository.projects where project.trees.count == 1 {
            let tree = project.trees[0]
            guard tree.isLinked, removed.contains(tree), project.directory == tree.root,
                  let index = projects.firstIndex(of: project) else { continue }
            if let replacement = trees.first(where: { $0.root == tree.root }) {
                projects[index].trees = [replacement]
            } else if projects.contains(where: { $0.trees.contains(main) || $0.id == main.root }) {
                projects.remove(at: index)
            } else {
                projects[index] = ProjectGroup(directory: main.root, trees: [main], nested: false)
            }
        }
        if projects != library.projects { library.projects = projects }
    }

    func bind(_ trees: [Worktree], key: SessionKey) {
        guard let session = focus.session, session.key == key, library.pinned == nil, !trees.isEmpty,
              trees.allSatisfy(library.allows), Set(trees).count == trees.count else {
            notice = "会话或目录范围已变化，请重新选择。"
            return
        }
        library.bind(session, to: trees)
        reset(to: Focus(mode: focus.mode, session: session, evidence: focus.evidence))
        checkAgain(force: true)
    }

    func clearBinding(_ key: SessionKey) {
        library.clearBinding(key)
        let current = focus.session?.key == key
        if current { reset(to: Focus(mode: focus.mode, session: focus.session, evidence: focus.evidence)) }
        Task { [weak self, resolver] in
            await resolver.clear(key)
            guard let self, current, focus.session?.key == key, library.binding(for: key) == nil else { return }
            checkAgain(force: true)
        }
    }

    func openPicker(nested: Bool = false, manual: String? = nil) {
        guard let session = focus.session, library.pinned == nil else { return }
        pickerScan?.cancel()
        inPicker = true
        pickerWarning = nil
        var options = library.options
        options.nested = nested
        let existing = focus.candidates + focus.targets + (manual == nil ? [] : pickerChoices)
        let generation = ledger.generation
        pickerScan = Task { [weak self, resolver] in
            do {
                let result: ScanResult
                if let manual { result = try await resolver.scan(manual, options: options, force: true) }
                else { result = try await resolver.scan(session, options: options, force: true) }
                guard let self, !Task.isCancelled, generation == ledger.generation else { return }
                var seen = Set<Worktree>()
                validated.formUnion(result.trees)
                pickerChoices = (result.trees + existing).filter { self.library.allows($0) && seen.insert($0).inserted }
                pickerWarning = result.warnings.first
                if pickerChoices.isEmpty && pickerWarning == nil { pickerWarning = "所选目录下未发现 Git 仓库。" }
                loadPreviews(pickerChoices)
                pickerScan = nil
            } catch is CancellationError { return }
            catch {
                guard let self, !Task.isCancelled else { return }
                pickerWarning = error.localizedDescription
                pickerScan = nil
            }
        }
    }

    func closePicker() {
        pickerScan?.cancel()
        pickerScan = nil
        inPicker = false
        pickerChoices = []
        pickerWarning = nil
    }

    func addProject(_ directory: String, nested: Bool = false) {
        projectScan?.cancel()
        scanning = true
        notice = nil
        var options = library.options
        options.nested = nested
        projectScan = Task { [weak self, resolver] in
            do {
                let result = try await resolver.scan(directory, options: options, force: true)
                guard let self, !Task.isCancelled else { return }
                scanning = false
                if let warning = result.warnings.first { notice = warning }
                guard !result.trees.isEmpty else {
                    if notice == nil { notice = "此目录下没有找到 Git 仓库。" }
                    return
                }
                library.setProject(ProjectGroup(directory: directory, trees: result.trees, nested: nested))
                validated.formUnion(result.trees)
                if browsing == nil, result.trees.count == 1, focus.phase == .inactive {
                    browse(result.trees[0])
                }
                if showingSidebar { refreshOverview(force: true) }
                else { showingSidebar = true }
            } catch is CancellationError { return }
            catch {
                guard let self, !Task.isCancelled else { return }
                scanning = false
                notice = error.localizedDescription
            }
        }
    }

    func removeProject(_ group: ProjectGroup) {
        projectScan?.cancel()
        scanning = false
        repositorySync?.cancel()
        repositorySync = nil
        let previous = Set(knownTrees)
        library.projects.removeAll { $0.id == group.id }
        let remaining = Set(knownTrees)
        for tree in previous.subtracting(remaining) { discardStatus(tree) }
        if let browsing, !remaining.contains(browsing) { browse(nil) }
        syncRepositories()
    }

    private func discardStatus(_ tree: Worktree) {
        reading.removeValue(forKey: tree)?.cancel()
        loading.remove(tree)
        needsReread.remove(tree)
        snapshots[tree] = nil
        compactStatus[tree] = nil
        errors[tree] = nil
        validated.remove(tree)
        Task { await coordinator.invalidate(tree) }
    }

    func updateScope(roots: [String], exclusions: [String]) {
        projectScan?.cancel()
        scanning = false
        repositorySync?.cancel()
        repositorySync = nil
        repositoryMembers.removeAll()
        repositoryWarnings.removeAll()
        registrationStamps.removeAll()
        repositoryListings.removeAll()
        library.allowedRoots = roots
        library.excludedNames = exclusions
        validated.removeAll()
        if let browsing, !library.allows(browsing) { self.browsing = nil }
        snapshots = snapshots.filter { library.allows($0.key) }
        compactStatus = compactStatus.filter { library.allows($0.key) }
        errors = errors.filter { library.allows($0.key) }
        if let tree = library.pinned { showPinned(tree) }
        else {
            lastSignal = nil
            reset(to: Focus())
            poll(refresh: true)
        }
    }
}
