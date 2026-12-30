import Darwin
import Foundation
import SQLite3

struct WorktreeEditor: Equatable, Identifiable, Sendable {
    let id: SessionKey
    let name: String
}

struct SessionActivity: Equatable, Sendable {
    var editors: [Worktree: [WorktreeEditor]] = [:]
    var running: Set<String> = []
}

/// Only a completed edit in a still-running turn can place a name beside a worktree.
/// File paths are discarded as soon as their containing worktree is known.
enum SessionIndex {
    private static let sessionLimit = 128

    /// No selected thread. Require a verified visit and one unambiguous local account.
    static func observedOwner(_ db: MetadataDatabase, profile: String, keys: [SessionKey]) throws -> SessionKey {
        let ids = keys.filter { $0.profile == profile && UUID(uuidString: $0.id)?.uuidString.lowercased() == $0.id }
            .map(\.id)
        guard !ids.isEmpty else { throw CodexReadError.unavailable }
        try db.validate(table: "threads", columns: ["creator_account_id", "creator_user_id"])
        let known = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        let matches = try db.rows("""
            SELECT id FROM threads
            WHERE archived=0 AND id IN (SELECT value FROM json_each(?))
              AND creator_account_id <> '' AND creator_user_id <> ''
              AND (SELECT count(*) FROM (
                  SELECT DISTINCT creator_account_id, creator_user_id FROM threads
                  WHERE creator_account_id <> '' AND creator_user_id <> '' LIMIT 2
              ))=1
            LIMIT 1
            """, [known]) { try MetadataDatabase.text($0, 0) }
        guard let id = matches.first else { throw CodexReadError.unavailable }
        return SessionKey(profile: profile, id: id)
    }

    static func activity(home: URL, threads: MetadataDatabase, owner: SessionKey, trees: [Worktree],
                        bindings: [SessionBinding], exclusions: [String], now: Date) throws
        -> SessionActivity {
        let paths = ActivityPaths(trees: trees, exclusions: exclusions)
        guard !paths.trees.isEmpty else { return SessionActivity() }
        let candidates = try candidates(threads, owner: owner, trees: paths.trees, bindings: bindings)
        guard !candidates.isEmpty else { return SessionActivity() }
        let (history, url) = try WorktreeActivity.openHistory(home)
        try history.validate(table: "thread_items", columns: ["item_type", "item_json"])
        let timestamp = Int64(now.timeIntervalSince1970 * 1000)
        var result = SessionActivity()
        try history.snapshot {
            for candidate in candidates {
                try Task.checkCancellation()
                let id = candidate.key.id
                guard let turn = try WorktreeActivity.activeTurn(id, history: history, now: timestamp),
                      let attachments = try? CodexAdapter.attachments(in: threads, id: id) else { continue }
                let session = LocalSession(key: candidate.key, cwd: candidate.cwd,
                                           name: candidate.name, attachments: attachments)
                if let binding = bindings.first(where: { $0.key == session.key }) {
                    guard binding.cwd == session.cwd, binding.attachments == attachments,
                          binding.resolvedPaths == SessionBinding.resolvePaths(session),
                          binding.trees.contains(where: paths.trees.contains) else { continue }
                } else if paths.tree(for: session.cwd, file: false) == nil &&
                            !attachments.contains(where: { paths.roots.contains(WorkspaceScope.stablePath($0.root)) }) {
                    continue
                }

                result.running.insert(id)
                let edited = try editedTrees(history, thread: id, turn: turn, now: timestamp, paths: paths)
                let name = session.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let editor = WorktreeEditor(id: session.key, name: name.isEmpty ? "未命名会话" : name)
                for tree in edited { result.editors[tree, default: []].append(editor) }
            }
        }
        guard try DatabaseIdentity(url: url) == history.identity else { throw CodexReadError.transitioning }
        return result
    }

    private static func candidates(_ db: MetadataDatabase, owner: SessionKey, trees: [Worktree],
                                   bindings: [SessionBinding]) throws -> [LocalSession] {
        try db.validate(table: "threads", columns: ["source", "creator_account_id", "creator_user_id",
            "updated_at", "attached_thread_parent_id"])
        try db.validate(table: "thread_spawn_edges", columns: ["child_thread_id"])
        let relevant = bindings.filter { $0.key.profile == owner.profile && $0.trees.contains(where: trees.contains) }
        let roots = Set(trees.flatMap { [$0.root, WorkspaceScope.physical($0.root) ?? $0.root] }
                        + relevant.map(\.cwd))
        let json = String(decoding: try JSONEncoder().encode(Array(roots)), as: UTF8.self)
        let rows = try db.rows("""
            WITH roots(path) AS (SELECT value FROM json_each(?2))
            SELECT t.id, t.cwd, t.name
            FROM threads t JOIN threads owner ON owner.id=?1
            WHERE t.archived=0 AND owner.archived=0
              AND t.creator_account_id=owner.creator_account_id AND owner.creator_account_id <> ''
              AND t.creator_user_id=owner.creator_user_id AND owner.creator_user_id <> ''
              AND t.source IN ('vscode','cli','{"custom":"atlas"}','{"custom":"chatgpt"}')
              AND t.attached_thread_parent_id IS NULL
              AND NOT EXISTS (SELECT 1 FROM thread_spawn_edges WHERE child_thread_id=t.id)
              AND (EXISTS (SELECT 1 FROM roots WHERE t.cwd=path OR instr(t.cwd,path||'/')=1)
                   OR EXISTS (SELECT 1 FROM thread_attachments a JOIN roots
                       ON CASE WHEN json_valid(a.payload) THEN json_extract(a.payload,'$.root') END=roots.path
                       WHERE a.thread_id=t.id AND a.attachment_type='worktree'))
            ORDER BY t.updated_at DESC, t.id LIMIT \(sessionLimit)
            """, [owner.id, json]) { row -> LocalSession? in
                guard let id = try? MetadataDatabase.text(row, 0), UUID(uuidString: id)?.uuidString.lowercased() == id,
                      let cwd = try? MetadataDatabase.text(row, 1), cwd.hasPrefix("/"), !cwd.hasPrefix("//")
                else { return nil }
                return LocalSession(key: SessionKey(profile: owner.profile, id: id), cwd: cwd,
                                    name: try? MetadataDatabase.text(row, 2), attachments: [])
            }
        return rows.compactMap { $0 }
    }

    private static func editedTrees(_ db: MetadataDatabase, thread: String, turn: (id: String, start: Int64),
                                    now: Int64, paths: ActivityPaths) throws -> Set<Worktree> {
        let since = max(turn.start, now - WorktreeActivity.freshness * 1_000)
        var result = Set<Worktree>()
        _ = try db.rows("""
            SELECT json_extract(c.value,'$.path'),
                   coalesce(json_extract(c.value,'$.kind.move_path'),json_extract(c.value,'$.kind.movePath')),
                   coalesce(i.started_at_ms,i.created_at_ms)
            FROM thread_items i
            JOIN json_each(CASE WHEN i.item_type='fileChange' AND json_valid(i.item_json)
                                THEN i.item_json END, '$.changes') c
            WHERE i.thread_id=?1 AND i.turn_id=?2 AND i.item_type='fileChange'
              AND coalesce(i.started_at_ms,i.created_at_ms) >= CAST(?3 AS INTEGER)
              AND coalesce(i.completed_at_ms,i.started_at_ms,i.created_at_ms)
                    BETWEEN max(CAST(?4 AS INTEGER),coalesce(i.started_at_ms,i.created_at_ms)) AND CAST(?5 AS INTEGER)
              AND c.type='object' AND CASE WHEN json_valid(i.item_json) THEN
                    json_extract(i.item_json,'$.type')='fileChange' AND json_extract(i.item_json,'$.status')='completed' END
            ORDER BY i.updated_at_ordinal DESC LIMIT 4096
            """, [thread, turn.id, String(turn.start), String(since), String(now)]) { row in
                try Task.checkCancellation()
                let start = sqlite3_column_int64(row, 2)
                for column: Int32 in [0, 1] {
                    guard let path = try? MetadataDatabase.text(row, column),
                          let tree = paths.tree(for: path, file: true),
                          start >= paths.checkoutStart[tree, default: 0] else { continue }
                    result.insert(tree)
                }
            }
        return result
    }
}

/// Resolve the deepest verified checkout without following symlinks into another project.
final class ActivityPaths {
    let trees: [Worktree]
    let roots: Set<String>
    let excluded: Set<String>
    private(set) var checkoutStart = [Worktree: Int64]()
    private var directories = [String: Bool]()

    init(trees: [Worktree], exclusions: [String]) {
        self.trees = trees.filter {
            !$0.isBare && WorkspaceScope.canonical($0.root) == $0.root &&
                (try? WorkspaceScope.marker(in: $0.root)) != nil
        }.sorted { $0.root.count > $1.root.count }
        roots = Set(self.trees.map(\.root))
        excluded = Set(exclusions.map { $0.lowercased() } + [".git"])
        // A checkout can switch to another branch without changing the commit hash.
        for tree in self.trees {
            var info = stat()
            if lstat(tree.gitDir + "/HEAD", &info) == 0 {
                checkoutStart[tree] = Int64(info.st_mtimespec.tv_sec) * 1_000 + Int64(info.st_mtimespec.tv_nsec / 1_000_000)
            }
        }
    }

    func tree(for input: String, file: Bool) -> Worktree? {
        let path = WorkspaceScope.stablePath(input)
        guard !path.contains("//"), let tree = trees.first(where: { WorkspaceScope.contains(path, in: $0.root) }),
              !file || path != tree.root && !path.hasSuffix("/") else { return nil }
        let parts = path.dropFirst(tree.root.count + 1).split(separator: "/")
        guard !parts.contains(where: { $0 == "." || $0 == ".." || excluded.contains($0.lowercased()) })
        else { return nil }
        var directory = tree.root
        for part in parts.dropLast(file ? 1 : 0) {
            directory += "/" + part
            if directories[directory] == nil {
                var info = stat()
                directories[directory] = lstat(directory, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
                    && (try? WorkspaceScope.marker(in: directory) == nil) == true
            }
            guard directories[directory] == true else { return nil }
        }
        return tree
    }
}
