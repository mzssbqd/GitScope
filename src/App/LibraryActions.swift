import Foundation

extension ScopeModel {
    var groups: [ProjectGroup] {
        var seen = Set<Worktree>()
        var result: [ProjectGroup] = []
        func add(_ directory: String, trees: [Worktree], nested: Bool, keepEmpty: Bool = false) {
            let items = trees.filter { library.allows($0) && seen.insert($0).inserted }
            if items.isEmpty && !keepEmpty { return }
            result.append(ProjectGroup(directory: directory, trees: items, nested: nested))
        }
        add(":focused", trees: focus.targets, nested: false)
        for group in library.projects {
            add(group.directory, trees: group.trees, nested: group.nested, keepEmpty: true)
        }
        add(":choices", trees: focus.candidates, nested: false)
        add(":recent", trees: library.visits.flatMap(\.selection.trees), nested: false)
        return result
    }

    var knownTrees: [Worktree] { groups.flatMap(\.trees) }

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
        library.projects.removeAll { $0.id == group.id }
        let remaining = Set(knownTrees)
        for tree in group.trees where !remaining.contains(tree) {
            reading.removeValue(forKey: tree)?.cancel()
            loading.remove(tree)
            needsReread.remove(tree)
            snapshots[tree] = nil
            compactStatus[tree] = nil
            errors[tree] = nil
            validated.remove(tree)
            Task { await coordinator.invalidate(tree) }
        }
        if let browsing, !remaining.contains(browsing) { browse(nil) }
    }

    func updateScope(roots: [String], exclusions: [String]) {
        projectScan?.cancel()
        scanning = false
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
