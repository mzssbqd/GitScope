import Darwin
import Foundation
import SQLite3

/// Scoped to the open repository. Only relative paths, activity times and
/// checkout identities survive a scan. Never select commands, diffs or messages.
struct SessionIndex {
    private struct Candidate {
        let session: LocalSession
        let date: Date
        let associated: [ActivityTarget]
    }

    private struct Event {
        let tree: Worktree
        let start: Int64
        let end: Int64
        let path: String
        let file: Bool
    }

    private struct CachedEvents {
        let ordinal: Int64
        let events: [Event]
        let limited: Bool
    }

    private struct Group {
        var files = [Data: SessionFile]()
        var daily = [Date: Int]()
        var edit: Date?
        var command: Date?
        var associated: Date?

        func link(_ target: ActivityTarget, running: Bool, now: Date) -> SessionLink {
            let latest = max(edit ?? .distantPast, command ?? .distantPast)
            let recent = running && (0...Double(WorktreeActivity.freshness)).contains(now.timeIntervalSince(latest))
            return SessionLink(target: target, evidence: edit != nil ? .edited : command != nil ? .command : .associated,
                        date: edit ?? command ?? associated ?? .distantPast, recentlyActive: recent,
                        files: files.values.sorted {
                            $0.date == $1.date ? $0.path < $1.path : $0.date > $1.date
                        }, dailyEdits: daily)
        }
    }

    private var cache: [SessionKey: CachedEvents] = [:]
    private var historyID: DatabaseIdentity?
    private var roots: [Worktree] = []
    private var exclusions: [String] = []
    private static let sessionLimit = 128
    private static let eventLimit = 4_096

    /// Only a previously verified profile and one unambiguous account can
    /// support a history query while the desktop has no local thread selected.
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

    mutating func read(home: URL, threads: MetadataDatabase, owner: SessionKey,
                       checkouts: [ActivityCheckout], bindings: [SessionBinding],
                       exclusions: [String], now: Date) throws -> SessionActivity {
        guard !checkouts.isEmpty else { return SessionActivity() }
        let paths = ActivityPaths(checkouts: checkouts, exclusions: exclusions)
        var result = SessionActivity()
        let candidates = try candidates(threads, owner: owner, paths: paths,
                                        bindings: bindings, limited: &result.limited)
        guard !candidates.isEmpty else {
            cache = [:]
            return result
        }
        let history = try? WorktreeActivity.openHistory(home)
        if let history {
            do {
                try history.0.validate(table: "thread_items", columns: ["item_type", "item_json", "rollout_ordinal"])
                if historyID != history.0.identity || roots != paths.trees || self.exclusions != exclusions {
                    cache = [:]
                    historyID = history.0.identity
                    roots = paths.trees
                    self.exclusions = exclusions
                }
                let keys = Set(candidates.map { $0.session.key })
                cache = cache.filter { keys.contains($0.key) }
                try history.0.snapshot {
                    for candidate in candidates {
                        try Task.checkCancellation()
                        let key = candidate.session.key
                        let events = try events(history.0, key: key, paths: paths)
                        if events.limited { result.limited = true }
                        let running = try WorktreeActivity.running(key.id, history: history.0,
                                                                 now: Int64(now.timeIntervalSince1970 * 1000))
                        if let entry = Self.entry(candidate, events: events.events, paths: paths, running: running, now: now) {
                            result.sessions.append(entry)
                        }
                    }
                }
                guard try DatabaseIdentity(url: history.1) == history.0.identity else {
                    throw CodexReadError.transitioning
                }
            } catch is CancellationError { throw CancellationError() }
            catch { result.historyAvailable = false }
        } else { result.historyAvailable = false }
        if !result.historyAvailable {
            cache = [:]
            result.sessions = candidates.compactMap { Self.entry($0, events: [], paths: paths, running: false, now: now) }
        }
        result.sessions.sort {
            if $0.running != $1.running { return $0.running }
            if ($0.fileCount > 0) != ($1.fileCount > 0) { return $0.fileCount > 0 }
            if $0.latest != $1.latest { return $0.latest > $1.latest }
            return $0.id.id < $1.id.id
        }
        return result
    }

    private func candidates(_ db: MetadataDatabase, owner: SessionKey, paths: ActivityPaths,
                            bindings: [SessionBinding], limited: inout Bool) throws -> [Candidate] {
        try db.validate(table: "threads", columns: ["source", "creator_account_id", "creator_user_id",
            "updated_at", "attached_thread_parent_id", "git_branch"])
        try db.validate(table: "thread_spawn_edges", columns: ["child_thread_id"])
        let validOwner = try db.rows("""
            SELECT 1 FROM threads WHERE id=? AND archived=0 AND creator_account_id <> '' AND creator_user_id <> ''
            """, [owner.id]) { _ in true }
        guard validOwner.count == 1 else { throw CodexReadError.unavailable }
        let relevant = bindings.filter { binding in
            binding.key.profile == owner.profile && binding.trees.contains { paths.trees.contains($0) }
        }
        let roots = Set(paths.trees.flatMap { [$0.root, WorkspaceScope.physical($0.root) ?? $0.root] }
                        + relevant.map(\.cwd))
        // Bind the path set as one JSON parameter. LIKE would treat '%' and '_' in paths as wildcards.
        let json = String(decoding: try JSONEncoder().encode(Array(roots)), as: UTF8.self)
        let rows = try db.rows("""
            WITH roots(path) AS (SELECT value FROM json_each(?2))
            SELECT t.id, t.cwd, t.name, t.git_branch, t.updated_at
            FROM threads t JOIN threads owner ON owner.id=?1
            WHERE t.archived=0 AND owner.archived=0
              AND t.creator_account_id=owner.creator_account_id AND t.creator_user_id=owner.creator_user_id
              AND t.source IN ('vscode','cli','{"custom":"atlas"}','{"custom":"chatgpt"}')
              AND t.attached_thread_parent_id IS NULL
              AND NOT EXISTS (SELECT 1 FROM thread_spawn_edges WHERE child_thread_id=t.id)
              AND (EXISTS (SELECT 1 FROM roots WHERE t.cwd=path OR instr(t.cwd,path||'/')=1)
                   OR EXISTS (SELECT 1 FROM thread_attachments a JOIN roots
                       ON CASE WHEN json_valid(a.payload) THEN json_extract(a.payload,'$.root') END=roots.path
                       WHERE a.thread_id=t.id AND a.attachment_type='worktree'))
            ORDER BY t.updated_at DESC, t.id LIMIT \(Self.sessionLimit + 1)
            """, [owner.id, json]) { row -> (String, String, String?, String?, Date)? in
                guard let id = try? MetadataDatabase.text(row, 0), UUID(uuidString: id)?.uuidString.lowercased() == id,
                      let cwd = try? MetadataDatabase.text(row, 1), cwd.hasPrefix("/"), !cwd.hasPrefix("//"),
                      sqlite3_column_type(row, 4) == SQLITE_INTEGER,
                      (0..<253_402_300_800).contains(sqlite3_column_int64(row, 4)) else { return nil }
                return (id, cwd, try? MetadataDatabase.text(row, 2), try? MetadataDatabase.text(row, 3),
                        Date(timeIntervalSince1970: sqlite3_column_double(row, 4)))
            }
        limited = rows.count > Self.sessionLimit
        return try rows.prefix(Self.sessionLimit).compactMap { row in
            try Task.checkCancellation()
            guard let (id, cwd, name, branch, date) = row,
                  let attachments = try? CodexAdapter.attachments(in: db, id: id) else { return nil }
            let key = SessionKey(profile: owner.profile, id: id)
            let session = LocalSession(key: key, cwd: cwd, name: name, attachments: attachments)
            var associated = [ActivityTarget]()
            let origin = paths.locate(cwd, file: false).flatMap { tree, relative in
                paths.status(tree, relative: relative, file: false) == .verified ? tree : nil
            }
            if let binding = bindings.first(where: { $0.key == key }) {
                guard binding.cwd == cwd, binding.attachments == attachments,
                      binding.resolvedPaths == SessionBinding.resolvePaths(session) else { return nil }
                associated = binding.trees.compactMap { paths.byTree[$0]?.target }
            } else if !attachments.isEmpty {
                associated = attachments.compactMap { paths.byRoot[WorkspaceScope.stablePath($0.root)]?.target }
            } else if let origin {
                let recorded = branch.flatMap { $0.isEmpty || $0 == "HEAD" ? nil : $0 }
                associated = [ActivityTarget(tree: origin, branch: recorded.map(ActivityBranch.named) ?? .unknown)]
            }
            guard origin != nil || !associated.isEmpty else { return nil }
            return Candidate(session: session, date: date, associated: associated)
        }
    }

    private mutating func events(_ db: MetadataDatabase, key: SessionKey,
                                 paths: ActivityPaths) throws -> CachedEvents {
        // The covering index changes even if an in-progress item finishes in place.
        let ordinal = try db.rows("""
            SELECT updated_at_ordinal FROM thread_items WHERE thread_id=?
            ORDER BY updated_at_ordinal DESC LIMIT 1
            """, [key.id]) { sqlite3_column_int64($0, 0) }.first ?? -1
        if let old = cache[key], old.ordinal == ordinal { return old }

        let rows = try db.rows("""
            SELECT coalesce(i.started_at_ms, i.created_at_ms), i.item_type,
                   CASE WHEN i.item_type='commandExecution' THEN json_extract(i.item_json,'$.cwd')
                        WHEN c.type='object' THEN json_extract(c.value,'$.path') END,
                   CASE WHEN c.type='object' THEN coalesce(json_extract(c.value,'$.kind.move_path'),
                                                            json_extract(c.value,'$.kind.movePath')) END,
                   i.completed_at_ms
            FROM thread_items i
            LEFT JOIN json_each(CASE WHEN i.item_type='fileChange' AND json_valid(i.item_json)
                                     THEN i.item_json END, '$.changes') c
            WHERE i.thread_id=? AND i.item_type IN ('fileChange','commandExecution')
              AND CASE WHEN json_valid(i.item_json)
                       THEN json_extract(i.item_json,'$.status')='completed'
                            AND json_extract(i.item_json,'$.type')=i.item_type END
            ORDER BY i.rollout_ordinal DESC LIMIT \(Self.eventLimit + 1)
            """, [key.id]) { row -> [Event] in
                try Task.checkCancellation()
                guard sqlite3_column_type(row, 0) == SQLITE_INTEGER else { return [] }
                let start = sqlite3_column_int64(row, 0)
                let end = sqlite3_column_type(row, 4) == SQLITE_NULL ? start : sqlite3_column_int64(row, 4)
                guard start > 0 && end >= start && end < 253_402_300_800_000 else { return [] }
                let file = try MetadataDatabase.text(row, 1) == "fileChange"
                return [Int32(2), 3].compactMap { column in
                    guard let path = try? MetadataDatabase.text(row, column),
                          let match = paths.locate(path, file: file) else { return nil }
                    return Event(tree: match.tree, start: start, end: end, path: match.relative, file: file)
                }
            }
        let value = CachedEvents(ordinal: ordinal, events: rows.prefix(Self.eventLimit).flatMap { $0 },
                                 limited: rows.count > Self.eventLimit)
        cache[key] = value
        return value
    }

    private static func entry(_ candidate: Candidate, events: [Event], paths: ActivityPaths,
                              running: Bool, now: Date) -> SessionEntry? {
        var groups = [ActivityTarget: Group]()
        let calendar = Calendar.current
        let timestamp = Int64(now.timeIntervalSince1970 * 1_000)
        for event in events {
            guard event.end <= timestamp, let checkout = paths.byTree[event.tree] else { continue }
            let status = paths.status(event.tree, relative: event.path, file: event.file)
            guard status != .excluded else { continue }
            // A missing directory may have been a separate worktree that was removed.
            let branch = status == .missing ? .unknown : checkout.timeline.branch(at: event.start, through: event.end)
            let target = ActivityTarget(tree: event.tree, branch: branch)
            let date = Date(timeIntervalSince1970: Double(event.end) / 1000)
            if event.file {
                let file = SessionFile(path: event.path, date: date)
                let day = calendar.startOfDay(for: date)
                groups[target, default: Group()].daily[day, default: 0] += 1
                if date > (groups[target]?.files[file.id]?.date ?? .distantPast) {
                    groups[target]?.files[file.id] = file
                }
                if date > (groups[target]?.edit ?? .distantPast) { groups[target]?.edit = date }
            } else if date > (groups[target]?.command ?? .distantPast) {
                groups[target, default: Group()].command = date
            }
        }
        for target in candidate.associated where !groups.keys.contains(where: { $0.tree == target.tree }) {
            groups[target, default: Group()].associated = candidate.date
        }
        let links = groups.map { $1.link($0, running: running, now: now) }.sorted {
            if $0.recentlyActive != $1.recentlyActive { return $0.recentlyActive }
            if $0.evidence != $1.evidence { return $0.evidence.rawValue > $1.evidence.rawValue }
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.target.tree.root < $1.target.tree.root
        }
        guard !links.isEmpty else { return nil }
        let name = candidate.session.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SessionEntry(key: candidate.session.key, name: name.isEmpty ? "未命名会话" : name,
                            running: running, links: links)
    }
}

/// Only inspect directories beneath a verified worktree. Never follow a path
/// in the history into another repository, a symlink or an excluded directory.
private final class ActivityPaths {
    let trees: [Worktree]
    let byTree: [Worktree: ActivityCheckout]
    let byRoot: [String: ActivityCheckout]
    let excluded: Set<String>
    enum Status { case verified, missing, excluded }
    private var directories = [String: Status]()

    init(checkouts: [ActivityCheckout], exclusions: [String]) {
        trees = checkouts.map(\.tree).sorted { $0.root.count > $1.root.count }
        byTree = Dictionary(checkouts.map { ($0.tree, $0) }, uniquingKeysWith: { lhs, _ in lhs })
        byRoot = Dictionary(checkouts.map { ($0.tree.root, $0) }, uniquingKeysWith: { lhs, _ in lhs })
        excluded = Set(exclusions.map { $0.lowercased() } + [".git"])
    }

    func locate(_ input: String, file: Bool) -> (tree: Worktree, relative: String)? {
        let path = WorkspaceScope.stablePath(input)
        guard !path.contains("//"), let tree = trees.first(where: { WorkspaceScope.contains(path, in: $0.root) }),
              !file || path != tree.root && !path.hasSuffix("/") else { return nil }
        let relative = String(path.dropFirst(tree.root.count + 1))
        let parts = relative.split(separator: "/")
        guard !parts.contains(where: { $0 == "." || $0 == ".." || excluded.contains($0.lowercased()) }) else {
            return nil
        }
        return (tree, relative)
    }

    /// Recheck the directory chain on every scan, including for cached activity.
    func status(_ tree: Worktree, relative: String, file: Bool) -> Status {
        if relative.isEmpty { return .verified }
        var directory = tree.root
        for part in relative.split(separator: "/").dropLast(file ? 1 : 0) {
            directory += "/" + part
            if let status = directories[directory] {
                if status == .verified { continue }
                return status
            }
            var stat = stat()
            let status: Status
            if lstat(directory, &stat) == 0 {
                let valid = stat.st_mode & S_IFMT == S_IFDIR && (try? WorkspaceScope.marker(in: directory) == nil) == true
                status = valid ? .verified : .excluded
            } else { status = errno == ENOENT ? .missing : .excluded }
            directories[directory] = status
            if status != .verified { return status }
        }
        return .verified
    }
}
