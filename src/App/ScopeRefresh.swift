import Foundation

extension ScopeModel {
    func overviewStatus(_ tree: Worktree) -> WorktreeSummary? {
        guard errors[tree] == nil else { return nil }
        return snapshots[tree].map(WorktreeSummary.init) ?? compactStatus[tree]
    }

    func focusedSnapshot(_ tree: Worktree) -> GitSnapshot? {
        guard confirmed.contains(tree), errors[tree] == nil, focus.targets.contains(tree) else { return nil }
        return snapshots[tree]
    }

    func request(_ tree: Worktree, priority: Bool, maxAge: TimeInterval = 0) {
        guard !stopped, library.allows(tree) else { return }
        if maxAge > 0, validated.contains(tree), let value = snapshots[tree], errors[tree] == nil,
           !focus.targets.contains(tree) || confirmed.contains(tree),
           (0..<maxAge).contains(-value.readAt.timeIntervalSinceNow) { return }
        if reading[tree] != nil {
            if maxAge == 0 { needsReread.insert(tree) }
            return
        }
        let ticket = ledger.begin(tree)
        loading.insert(tree)
        let active = focus.targets.contains(tree)
        let started = ProcessInfo.processInfo.systemUptime
        let scope = validated.contains(tree) ? nil : library.options
        reading[tree] = Task(priority: priority ? .userInitiated : .utility) { [weak self, coordinator, resolver] in
            do {
                if let scope {
                    try await resolver.validate(tree, options: scope)
                    try Task.checkCancellation()
                }
                let value = try await coordinator.snapshot(tree, priority: priority, validFor: active ? 0 : maxAge)
                guard let self, !Task.isCancelled, ledger.accept(ticket, tree: value.tree) else { return }
                if validated.insert(tree).inserted && overviewVisible && browsing == tree { updateWatch() }
                snapshots[tree] = value
                if compactStatus[tree] != nil { compactStatus[tree] = nil }
                errors[tree] = nil
                if active && focus.targets.contains(tree) {
                    let first = confirmed.insert(tree).inserted
                    if let session = focus.session {
                        if first { compareVisit(value, generation: ticket.generation) }
                        library.record(value, session: session, selection: focus.targets)
                    }
                    log(first ? "首次状态" : "工作树刷新", "已读取",
                        first ? elapsed : (ProcessInfo.processInfo.systemUptime - started) * 1000, tree: tree)
                }
                complete(tree)
            } catch {
                guard let self, !Task.isCancelled, ledger.accept(ticket, tree: tree) else { return }
                validated.remove(tree)
                errors[tree] = error.localizedDescription
                if active {
                    log("工作树刷新", "读取失败", (ProcessInfo.processInfo.systemUptime - started) * 1000, tree: tree)
                }
                complete(tree)
                if active && ((error as? GitReadError) == .identityChanged || error is GitOwnershipError
                              || error is WorkspaceIssue) {
                    if library.pinned == nil {
                        let session = focus.session
                        reset(to: Focus(phase: .unavailable, mode: focus.mode, session: session,
                                        reason: "工作树身份已失效，请重新确认。\n" + tree.root,
                                        evidence: focus.evidence))
                        checkAgain(force: true)
                    } else {
                        reset(to: Focus(phase: .unavailable, mode: .fixed,
                                        reason: "固定的工作树已失效，请解除固定或重新选择。\n" + tree.root))
                    }
                }
            }
        }
    }

    private func complete(_ tree: Worktree) {
        reading[tree] = nil
        loading.remove(tree)
        if needsReread.remove(tree) != nil { request(tree, priority: focus.targets.contains(tree)) }
        trimSnapshots()
    }

    func trimSnapshots() {
        // Only the menu and the open inspector need complete snapshots. Keep counts
        // and branch labels when dropping the file list so filters stay accurate.
        let keep = Set(focus.targets + (overviewVisible ? [browsing].compactMap { $0 } : []))
        let limit = overviewVisible && showingSidebar ? 48 : 8
        if snapshots.count > limit || snapshots.values.contains(where: { $0.files.count > 512 && !keep.contains($0.tree) }) {
            let inactive = snapshots.values.filter { !keep.contains($0.tree) }.sorted { $0.readAt > $1.readAt }
            var room = max(0, limit - keep.count)
            for old in inactive {
                if old.files.count <= 512 && room > 0 { room -= 1; continue }
                compactStatus[old.tree] = WorktreeSummary(old)
                snapshots[old.tree] = nil
            }
            if compactStatus.count > 128 && compactStatus.count.isMultiple(of: 64) {
                let visible = Set(knownTrees + pickerChoices)
                compactStatus = compactStatus.filter { visible.contains($0.key) }
            }
        }
    }

    private func compareVisit(_ value: GitSnapshot, generation: UInt64) {
        let tree = value.tree
        comparing[tree] = Task { [weak self, git, baseline] in
            let summary = await VisitSummary.compare(baseline, with: value) { tree, old, new in
                try await git.countSince(tree, old: old, new: new)
            }
            guard let self, !Task.isCancelled, ledger.generation == generation else { return }
            summaries[tree] = summary
            comparing[tree] = nil
        }
    }

    func loadPreviews(_ trees: [Worktree]) {
        for tree in trees.prefix(16) { request(tree, priority: false, maxAge: 20) }
    }

    func updateWatch() {
        guard watchEnabled, !stopped else { return }
        var targets = focus.targets.filter(library.allows)
        if let browsing, overviewVisible && validated.contains(browsing)
            && !targets.contains(browsing) && library.allows(browsing) {
            targets.append(browsing)
        }
        let active = events.follow(targets) { [weak self] change in
            guard let self, !stopped else { return }
            switch change {
            case .refresh(let affected):
                refreshVisible(affected: affected)
            case .revalidate:
                log("目录监听", "重新核对", 0)
                // A moved root can invalidate the stream even at the same path.
                events.stop()
                updateWatch()
                if overviewVisible, let browsing, !focus.targets.contains(browsing) {
                    request(browsing, priority: true)
                }
                poll(refresh: true)
            }
        }
        watcherWarning = active ? nil : "目录监听不可用。将定期重试，也可以手动刷新。"
    }

    func refreshVisible(affected: Set<Worktree>? = nil) {
        for target in focus.targets where affected?.contains(target) != false {
            request(target, priority: true)
        }
        if overviewVisible, let browsing, !focus.targets.contains(browsing),
           affected?.contains(browsing) != false {
            request(browsing, priority: true)
        }
    }

    func refreshOverview(force: Bool = false) {
        guard overviewVisible else { return }
        if force { activityRevision &+= 1 }
        lastOverview = ProcessInfo.processInfo.systemUptime
        if let browsing, !focus.targets.contains(browsing) {
            request(browsing, priority: true, maxAge: force ? 0 : 8)
        }
        guard showingSidebar else { return }
        syncRepositories()
        for tree in knownTrees where tree != browsing && !focus.targets.contains(tree) {
            request(tree, priority: false, maxAge: force ? 0 : 30)
        }
    }

    func browse(_ tree: Worktree?) {
        guard let tree else { browsing = nil; updateWatch(); return }
        guard library.allows(tree) else { notice = "此工作树已排除，无法读取。"; return }
        browsing = tree
        trimSnapshots()
        request(tree, priority: true, maxAge: 3)
        updateWatch()
    }

    func setOverviewVisible(_ visible: Bool) {
        overviewVisible = visible
        updateWatch()
        if visible { refreshOverview() }
        else { releaseListReads() }
    }

    /// A collapsed list needs no background status queries. Do not interrupt
    /// an open inspector or previews in the independent session picker.
    func releaseListReads() {
        repositorySync?.cancel()
        repositorySync = nil
        var keep = Set(focus.targets + focus.candidates + pickerChoices)
        if overviewVisible, let browsing { keep.insert(browsing) }
        for tree in Array(reading.keys) where !keep.contains(tree) {
            reading.removeValue(forKey: tree)?.cancel()
            loading.remove(tree)
            needsReread.remove(tree)
        }
        trimSnapshots()
    }
}
