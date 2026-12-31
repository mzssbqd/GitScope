import Foundation
import Observation

/// The JSONL scan runs independently of the three-second editor checks and Git refreshes.
@MainActor @Observable
final class UsageBoard {
    struct Request: Equatable {
        let trees: [Worktree]
        let period: TokenPeriod
        let context: ActivityBoard.Request
    }

    var period = TokenPeriod.month {
        didSet { if oldValue != period { selection = nil } }
    }
    private(set) var tree: Worktree?
    private(set) var byTree = false
    private(set) var selection: TokenSlice?
    var selectedSessionID: String?
    private(set) var unavailableEditor = false

    var group: TokenGroup? {
        if let tree { return report?.worktrees[tree] }
        return report?.project
    }

    private(set) var report: TokenReport?
    private(set) var error: String?
    @ObservationIgnored private var logs = TokenLogReader()
    @ObservationIgnored private var revision = 0

    func clear(keepingDisclosure: Bool = false) {
        revision &+= 1
        logs = TokenLogReader()
        report = nil
        error = nil
        if !keepingDisclosure {
            showProject()
            selection = nil
        }
    }

    func showProject(byTree: Bool = false) {
        tree = nil
        self.byTree = byTree
        selectedSessionID = nil
        unavailableEditor = false
    }

    func open(_ tree: Worktree, sessionID: String? = nil) {
        self.tree = tree
        byTree = false
        selectedSessionID = sessionID
        unavailableEditor = false
    }

    /// Open the complete session even if its usage spans several checkouts.
    func openEditor(_ id: String) {
        showProject()
        selection = nil
        selectedSessionID = id
        if let report { resolveSelection(in: report) }
    }

    func toggle(_ slice: TokenSlice) {
        if selection == slice, case .hour(let date, _) = slice { selection = .day(date) }
        else { selection = selection == slice ? nil : slice }
        selectedSessionID = nil
        unavailableEditor = false
    }

    func clearSelection() { selection = nil }

    @discardableResult
    func stepBack() -> Bool {
        if selectedSessionID != nil || unavailableEditor {
            selectedSessionID = nil
            unavailableEditor = false
        } else if case .hour(let date, _) = selection {
            selection = .day(date)
        } else if selection != nil {
            selection = nil
        } else if tree != nil || byTree {
            showProject()
        } else { return false }
        return true
    }

    private func resolveSelection(in report: TokenReport) {
        if let id = selectedSessionID {
            let source = tree.map { report.worktrees[$0]?.sessions ?? [] } ?? report.project.sessions
            if !source.contains(where: { $0.id == id }) {
                selectedSessionID = nil
                unavailableEditor = true
            }
        }
        if case .interval(let index) = selection {
            if !report.timeline.values.indices.contains(index) {
                selection = nil
            } else if let old = self.report {
                let calendar = report.dates.calendar
                if report.period == .week || report.period == .month {
                    let day = old.timeline.boundary(index)
                    selection = report.timeline.values.indices.first {
                        calendar.isDate(day, inSameDayAs: report.timeline.boundary($0))
                    }.map(TokenSlice.interval)
                } else if report.period == .today && old.timeline.start != report.timeline.start {
                    selection = nil
                }
            }
        }
    }

    func observe(_ request: Request, model: ScopeModel) async {
        guard !Task.isCancelled else { return }
        revision &+= 1
        let ticket = revision
        defer {
            // A period change cancels this task before its replacement can reuse the log cache.
            if ticket == revision && Task.isCancelled && request.period == period {
                clear(keepingDisclosure: true)
            }
        }
        report = nil
        error = nil
        guard !request.trees.isEmpty else { return }
        if let tree, !request.trees.contains(tree) { showProject() }
        guard let reader = model.reader.makeActivityReader() else {
            error = CodexReadError.unavailable.localizedDescription
            return
        }
        let options = request.context.options
        let bindings = request.context.bindings
        while !Task.isCancelled, ticket == revision, model.overviewVisible, model.browsing == request.context.tree {
            do {
                let visits = model.library.visits.map(\.selection.key)
                let sources = try await reader.tokenSources(in: request.trees, bindings: bindings,
                                                            exclusions: options.excludedNames, visits: visits)
                try Task.checkCancellation()
                guard ticket == revision else { return }
                let result = try await logs.report(for: sources, period: request.period)
                try Task.checkCancellation()
                // A switch of account or workspace during a slow initial scan invalidates it.
                let latest = try await reader.tokenSources(in: request.trees, bindings: bindings,
                                                           exclusions: options.excludedNames, visits: visits)
                guard latest == sources else { throw CodexReadError.transitioning }
                guard !Task.isCancelled, ticket == revision else { return }
                resolveSelection(in: result)
                report = result
                error = nil
            } catch is CancellationError { return }
            catch let problem {
                guard !Task.isCancelled, ticket == revision else { return }
                report = nil
                error = problem.localizedDescription
            }
            do { try await Task.sleep(for: .seconds(error == nil ? 15 : 3)) } catch { return }
        }
    }
}
