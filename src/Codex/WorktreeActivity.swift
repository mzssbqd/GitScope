import Foundation
import SQLite3

/// A visit or a saved choice never proves that a session is working.
/// The menu counts running tasks. The worktree list also requires a recent edit in that turn.
enum WorktreeActivity {
    // Crashed workers can leave their last turn marked inProgress indefinitely.
    static let freshness: Int64 = 90

    static func count(home: URL, threads: MetadataDatabase, anchor: LocalSession, tree: Worktree,
                      bindings: [SessionBinding], now: Date) throws -> Int {
        guard !tree.isBare, let physical = WorkspaceScope.physical(tree.root),
              WorkspaceScope.canonical(tree.root) == tree.root,
              try WorkspaceScope.marker(in: tree.root) != nil else { return 0 }

        try threads.validate(table: "threads", columns: [
            "source", "creator_account_id", "creator_user_id", "attached_thread_parent_id", "updated_at"
        ])
        try threads.validate(table: "thread_spawn_edges", columns: ["child_thread_id"])
        // Account identifiers stay inside SQLite. Exclude spawned agents, remote sessions
        // and archived threads. Respect both spellings of /private/tmp and /private/var.
        let alias = WorkspaceScope.canonical(anchor.cwd) == tree.root ||
            bindings.contains { $0.key == anchor.key && $0.trees == [tree] } ? anchor.cwd : tree.root
        let candidates = try threads.rows("""
            SELECT t.id, t.cwd FROM threads AS t JOIN threads AS owner ON owner.id=?1
            WHERE owner.archived=0 AND t.archived=0
              AND t.creator_account_id=owner.creator_account_id AND owner.creator_account_id <> ''
              AND t.creator_user_id=owner.creator_user_id AND owner.creator_user_id <> ''
              AND t.source IN ('vscode','cli','{"custom":"atlas"}','{"custom":"chatgpt"}')
              AND t.attached_thread_parent_id IS NULL
              AND (t.cwd=?2 OR t.cwd=?3 OR t.cwd=?4 OR instr(t.cwd,?2||'/')=1 OR instr(t.cwd,?3||'/')=1)
              AND NOT EXISTS (SELECT 1 FROM thread_spawn_edges WHERE child_thread_id=t.id)
            ORDER BY t.updated_at DESC LIMIT 64
            """, [anchor.key.id, tree.root, physical, alias]) { row in
                (try MetadataDatabase.text(row, 0), try MetadataDatabase.text(row, 1))
            }
        guard candidates.count > 1 else { return 0 }
        let (history, url) = try openHistory(home)
        let initial = try history.version()
        let timestamp = Int64(now.timeIntervalSince1970 * 1_000)
        var active = Set<String>()
        for (id, cwd) in candidates {
            try Task.checkCancellation()
            guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id,
                  try activeTurn(id, history: history, now: timestamp) != nil else { continue }
            let key = SessionKey(profile: anchor.key.profile, id: id)
            let attachments = try CodexAdapter.attachments(in: threads, id: id)
            let session = LocalSession(key: key, cwd: cwd, name: nil, attachments: attachments)
            if try belongs(session, to: tree, binding: bindings.first(where: { $0.key == key })) {
                active.insert(id)
            }
        }
        guard try history.version() == initial, try DatabaseIdentity(url: url) == history.identity else {
            throw CodexReadError.transitioning
        }
        return active.count
    }

    static func openHistory(_ home: URL) throws -> (MetadataDatabase, URL) {
        let names = try FileManager.default.contentsOfDirectory(atPath: home.path)
            .filter { $0.hasPrefix("thread_history_") && $0.hasSuffix(".sqlite") }
        guard names == ["thread_history_1.sqlite"] else { throw CodexReadError.incompatible }
        let url = home.appendingPathComponent(names[0])
        let history = try MetadataDatabase(url: url, identity: DatabaseIdentity(url: url))
        try history.validate(table: "thread_turns", columns: ["thread_id", "turn_id", "status",
            "started_at", "completed_at", "rollout_ordinal", "rollout_end_ordinal"])
        try history.validate(table: "thread_items", columns: ["thread_id", "turn_id",
            "updated_at_ordinal", "created_at_ms", "started_at_ms", "completed_at_ms"])
        return (history, url)
    }

    /// Filter only after taking the latest turn. An older unfinished row can never win.
    static func activeTurn(_ id: String, history: MetadataDatabase, now: Int64) throws
        -> (id: String, start: Int64)? {
        let turns = try history.rows("""
            SELECT turn_id, started_at FROM (
              SELECT turn_id, status, started_at, completed_at, rollout_end_ordinal
              FROM thread_turns WHERE thread_id=? ORDER BY rollout_ordinal DESC LIMIT 1
            ) WHERE status='inProgress' AND completed_at IS NULL AND rollout_end_ordinal IS NULL
                AND typeof(started_at)='integer'
            """, [id]) { (try MetadataDatabase.text($0, 0), sqlite3_column_int64($0, 1)) }
        guard let (turn, start) = turns.first, !turn.isEmpty, start > 0, start <= now / 1_000 else { return nil }
        let threshold = now - freshness * 1_000
        if start * 1_000 >= threshold { return (turn, start * 1_000) }
        // Long-running turns may have started hours ago. Use only their own last event's clocks.
        let events = try history.rows("""
            SELECT created_at_ms, started_at_ms, completed_at_ms FROM thread_items
            WHERE thread_id=? AND turn_id=? ORDER BY updated_at_ordinal DESC LIMIT 1
            """, [id, turn]) { row in
                (Int32(0)..<3).compactMap { index -> Int64? in
                    guard sqlite3_column_type(row, index) == SQLITE_INTEGER else { return nil }
                    return sqlite3_column_int64(row, index)
                }.max() ?? 0
            }
        guard let latest = events.first, (threshold...now).contains(latest) else { return nil }
        return (turn, start * 1_000)
    }

    private static func belongs(_ session: LocalSession, to tree: Worktree,
                                binding: SessionBinding?) throws -> Bool {
        if let binding {
            guard binding.trees == [tree], binding.cwd == session.cwd,
                  binding.attachments == session.attachments,
                  binding.resolvedPaths == SessionBinding.resolvePaths(session) else { return false }
        }
        guard let cwd = WorkspaceScope.canonical(session.cwd),
              session.attachments.count <= 1,
              session.attachments.allSatisfy({ WorkspaceScope.canonical($0.root) == tree.root }) else {
            return false
        }
        if let origin = session.attachments.first?.workspaceRoot {
            guard let base = WorkspaceScope.canonical(origin),
                  base == cwd || WorkspaceScope.contains(tree.root, in: base) ||
                  (tree.isLinked && tree.commonDir == base + "/.git") else { return false }
        }
        // A parent workspace or an independently selected repository is ambiguous.
        // A confirmed worktree attachment can disambiguate the original main checkout.
        if !WorkspaceScope.contains(cwd, in: tree.root) {
            return binding != nil && session.attachments.count == 1
        }
        guard !cwd.split(separator: "/").contains(".git") else { return false }
        var directory = cwd
        while directory != tree.root {
            if try WorkspaceScope.marker(in: directory) != nil { return false }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return true
    }
}
