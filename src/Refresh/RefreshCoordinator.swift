import Foundation

/// Each worktree has at most one active read. Cancelling a consumer never cancels a
/// read still needed by another window. Active targets take precedence over the overview.
actor RefreshCoordinator {
    typealias Reader = @Sendable (Worktree) async throws -> GitSnapshot
    private struct Job {
        let id = UUID()
        var priority: Bool
        var clients: [UUID: CheckedContinuation<GitSnapshot, Error>]
        var worker: Task<Void, Never>?
    }

    private let read: Reader
    private var jobs: [Worktree: Job] = [:]
    private var order: [Worktree] = []
    private var running = Set<UUID>()
    private var cache: [Worktree: GitSnapshot] = [:]

    init(read: @escaping Reader) { self.read = read }

    func snapshot(_ tree: Worktree, priority: Bool, validFor: TimeInterval = 0) async throws -> GitSnapshot {
        try Task.checkCancellation()
        if validFor > 0, let value = cache[tree],
           (0..<validFor).contains(-value.readAt.timeIntervalSinceNow) { return value }
        let client = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if var job = jobs[tree] {
                    job.priority = job.priority || priority
                    job.clients[client] = continuation
                    jobs[tree] = job
                } else {
                    jobs[tree] = Job(priority: priority, clients: [client: continuation])
                    order.append(tree)
                }
                startNext()
            }
        } onCancel: {
            Task { await self.withdraw(tree, client: client) }
        }
    }

    private func withdraw(_ tree: Worktree, client: UUID) {
        guard var job = jobs[tree], let continuation = job.clients.removeValue(forKey: client) else { return }
        continuation.resume(throwing: CancellationError())
        if job.clients.isEmpty {
            job.worker?.cancel()
            jobs.removeValue(forKey: tree)
            order.removeAll { $0 == tree }
        } else {
            jobs[tree] = job
        }
        startNext()
    }

    private func startNext() {
        while running.count < 2, !order.isEmpty {
            let i = order.firstIndex { jobs[$0]?.priority == true } ?? 0
            let tree = order.remove(at: i)
            guard var job = jobs[tree] else { continue }
            let id = job.id
            running.insert(id)
            job.worker = Task(priority: job.priority ? .userInitiated : .utility) { [read] in
                do {
                    let value = try await read(tree)
                    try Task.checkCancellation()
                    guard value.tree == tree else { throw RefreshError.mismatchedTree }
                    finish(tree, id: id, result: .success(value))
                } catch {
                    finish(tree, id: id, result: .failure(error))
                }
            }
            jobs[tree] = job
        }
    }

    private func finish(_ tree: Worktree, id: UUID, result: Result<GitSnapshot, Error>) {
        running.remove(id)
        defer { startNext() }
        guard jobs[tree]?.id == id, let job = jobs.removeValue(forKey: tree) else { return }
        switch result {
        case .success(let value):
            // A secondary cache must never pin tens of thousands of file records after
            // the user leaves a large worktree. ScopeModel retains the active snapshot.
            if value.files.count <= 512 { cache[tree] = value }
            else { cache.removeValue(forKey: tree) }
            if cache.count > 32, let oldest = cache.min(by: { $0.value.readAt < $1.value.readAt })?.key {
                cache.removeValue(forKey: oldest)
            }
        case .failure:
            cache.removeValue(forKey: tree)
        }
        for client in job.clients.values { client.resume(with: result) }
    }

    func invalidate(_ tree: Worktree) { cache.removeValue(forKey: tree) }
}

enum RefreshError: LocalizedError {
    case mismatchedTree
    var errorDescription: String? { "返回的工作树与选择不一致，请重新确认。" }
}

/// A newer request, or leaving and returning to the same tree, makes the old ticket invalid.
struct RequestLedger {
    struct Ticket: Hashable {
        let generation: UInt64
        let target: Worktree
        let sequence: UInt64
    }
    private(set) var generation: UInt64 = 0
    private var serial: UInt64 = 0
    private var pending: [Worktree: UInt64] = [:]

    mutating func nextSelection() {
        generation &+= 1
        pending.removeAll()
    }

    mutating func begin(_ tree: Worktree) -> Ticket {
        serial &+= 1
        pending[tree] = serial
        return Ticket(generation: generation, target: tree, sequence: serial)
    }

    mutating func accept(_ ticket: Ticket, tree: Worktree) -> Bool {
        guard generation == ticket.generation, ticket.target == tree, pending[tree] == ticket.sequence else {
            return false
        }
        pending.removeValue(forKey: tree)
        return true
    }
}
