import Foundation

enum VisitSummary: Equatable {
    case first, treeChanged, branchChanged, rewritten, noBaseline, unchanged, added(Int), unavailable

    var text: String {
        switch self {
        case .first: "首次查看此会话"
        case .treeChanged: "工作树已更换，重新记录起点"
        case .branchChanged: "分支已切换，重新记录起点"
        case .rewritten: "提交历史已回退或改写"
        case .noBaseline: "此前尚无可比较的提交"
        case .unchanged: "离开期间没有新增提交"
        case .added(let count): "离开期间新增 \(count) 条提交"
        case .unavailable: "暂时无法比较上次提交"
        }
    }

    static func compare(_ visit: Visit?, with value: GitSnapshot,
                        count: (Worktree, String, String) async throws -> Int?) async -> VisitSummary {
        guard let visit else { return .first }
        guard let previous = visit.heads.first(where: { $0.tree == value.tree }) else { return .treeChanged }
        guard previous.branch == value.branch else { return .branchChanged }
        guard let old = previous.hash else { return .noBaseline }
        guard let head = value.head else { return .rewritten }
        guard old != head else { return .unchanged }
        guard value.branch != nil else { return .noBaseline }
        do {
            guard let amount = try await count(value.tree, old, head) else { return .rewritten }
            return .added(amount)
        } catch {
            return .unavailable
        }
    }
}
