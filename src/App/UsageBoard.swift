import Foundation
import Observation

/// The JSONL scan runs independently of the three-second editor checks and Git refreshes.
@MainActor @Observable
final class UsageBoard {
    enum Detail: Hashable {
        case project
        case worktrees
        case worktree(Worktree)
    }

    struct Request: Equatable {
        let trees: [Worktree]
        let period: TokenPeriod
        let context: ActivityBoard.Request
    }

    var period = TokenPeriod.today
    var expanded = true
    var detail: Detail? {
        didSet { if oldValue != detail { selectedSessionID = nil } }
    }
    var selectedSessionID: String?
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
            detail = nil
        }
    }

    func open(_ tree: Worktree, sessionID: String? = nil) {
        detail = .worktree(tree)
        selectedSessionID = sessionID
    }

    func observe(_ request: Request, model: ScopeModel) async {
        guard !Task.isCancelled else { return }
        revision &+= 1
        let ticket = revision
        report = nil
        error = nil
        guard !request.trees.isEmpty else { return }
        if case let .worktree(tree) = detail, !request.trees.contains(tree) { detail = nil }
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
                if let selectedSessionID {
                    let group: TokenGroup?
                    switch detail {
                    case .project: group = result.project
                    case .worktree(let tree): group = result.worktrees[tree]
                    case .worktrees, nil: group = nil
                    }
                    if group?.sessions.contains(where: { $0.id == selectedSessionID }) != true {
                        self.selectedSessionID = nil
                    }
                }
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
