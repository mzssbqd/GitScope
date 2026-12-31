import Darwin
import Foundation
import SQLite3

/// Restrict the file allowlist to this account's indexed sessions in verified checkouts.
/// Archived sessions and subagents can have their own usage, even when no longer editing.
struct TokenSources: Equatable, Sendable {
    let home: URL
    let profile: String
    let sessions: [TokenSession]
    let trees: [Worktree]
    let exclusions: [String]

    init(home: URL, threads: MetadataDatabase, owner: SessionKey, trees: [Worktree],
         exclusions: [String]) throws {
        self.home = home
        profile = owner.profile
        let paths = ActivityPaths(trees: trees, exclusions: exclusions)
        self.trees = paths.trees
        self.exclusions = exclusions
        let roots = Set(paths.trees.flatMap { [$0.root, WorkspaceScope.physical($0.root) ?? $0.root] })
        let json = String(decoding: try JSONEncoder().encode(Array(roots)), as: UTF8.self)
        try threads.validate(table: "threads", columns: ["creator_account_id", "creator_user_id"])
        let rows = try threads.rows("""
            WITH roots(path) AS (SELECT value FROM json_each(?2))
            SELECT t.id, t.cwd, t.name, t.archived
            FROM threads t JOIN threads owner ON owner.id=?1
            WHERE owner.archived=0 AND t.archived IN (0,1)
              AND t.creator_account_id=owner.creator_account_id AND owner.creator_account_id <> ''
              AND t.creator_user_id=owner.creator_user_id AND owner.creator_user_id <> ''
              AND EXISTS (SELECT 1 FROM roots WHERE t.cwd=path OR instr(t.cwd,path||'/')=1)
            ORDER BY t.id
            """, [owner.id, json]) { row -> TokenSession? in
                try Task.checkCancellation()
                guard let id = try? MetadataDatabase.text(row, 0),
                      UUID(uuidString: id)?.uuidString.lowercased() == id,
                      let cwd = try? MetadataDatabase.text(row, 1),
                      let tree = paths.tree(for: cwd, file: false) else { return nil }
                let name = (try? MetadataDatabase.text(row, 2))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return TokenSession(id: id, cwd: WorkspaceScope.stablePath(cwd), tree: tree,
                                    name: name.isEmpty ? "未命名会话" : name,
                                    archived: sqlite3_column_int(row, 3) == 1)
            }
        sessions = rows.compactMap { $0 }
    }
}

/// Lives only while the Token page is visible. Cache decoded counters, never JSONL text.
actor TokenLogReader {
    private struct Rollout: Sendable {
        let stamp: DirectoryStamp
        let session: TokenSession
    }

    private struct Entry: Sendable {
        let stamp: DirectoryStamp
        let cwd: String
        let log: TokenLog
    }

    private var cache: [String: Entry] = [:]
    private var revision = 0
    private var profile: String?
    private var trees = [Worktree]()
    private var exclusions = [String]()

    func report(for sources: TokenSources, period: TokenPeriod, now: Date = Date()) async throws -> TokenReport {
        revision &+= 1
        let ticket = revision
        if sources.profile != profile || sources.trees != trees || sources.exclusions != exclusions {
            trees = sources.trees
            exclusions = sources.exclusions
            cache = [:]
            profile = sources.profile
        }
        let candidates = Dictionary(sources.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var logs: [String: TokenLog] = [:]
        var fresh: [String: Entry] = [:]
        let scan = try Self.rollouts(in: sources.home, candidates: candidates)
        var incomplete = scan.incomplete
        var pending = [Rollout]()
        for file in scan.files {
            let path = file.stamp.path
            if let saved = cache[path], saved.stamp == file.stamp, saved.cwd == file.session.cwd {
                fresh[path] = saved
            } else {
                pending.append(file)
            }
        }
        if !pending.isEmpty {
            let decoded = try await Self.decode(pending, trees: trees, exclusions: exclusions)
            try Task.checkCancellation()
            guard ticket == revision else { throw CancellationError() }
            if decoded.count != pending.count { incomplete = true }
            for entry in decoded { fresh[entry.stamp.path] = entry }
        }
        // Preserve scan order for ties, independent of which worker finished first.
        for file in scan.files {
            let id = file.session.id
            guard let log = fresh[file.stamp.path]?.log else { continue }
            if let prior = logs[id] {
                let old = prior.samples.last?.time ?? .distantPast
                let new = log.samples.last?.time ?? .distantPast
                if old > new || old == new && prior.samples.count >= log.samples.count { continue }
            }
            logs[id] = log
        }
        cache = fresh
        return try TokenReport(sessions: sources.sessions, logs: logs, period: period, now: now,
                               incompleteScan: incomplete)
    }

    private static func rollouts(in directory: URL, candidates: [String: TokenSession]) throws
        -> (files: [Rollout], incomplete: Bool) {
        guard !candidates.isEmpty else { return ([], false) }
        var matches = [Rollout]()
        var incomplete = false
        guard let home = WorkspaceScope.physical(directory.path) else { throw CodexReadError.access }
        for folder in ["sessions", "archived_sessions"] {
            let root = home + "/" + folder
            var info = stat()
            guard lstat(root, &info) == 0 else {
                if errno != ENOENT { incomplete = true }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFDIR,
                  let files = FileManager.default.enumerator(at: URL(fileURLWithPath: root, isDirectory: true),
                        includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants],
                        errorHandler: { _, _ in incomplete = true; return true }) else {
                incomplete = true
                continue
            }
            for case let url as URL in files {
                try Task.checkCancellation()
                let filename = url.lastPathComponent
                let suffix = filename.hasSuffix(".zst") ? ".jsonl.zst" : ".jsonl"
                guard filename.hasSuffix(suffix) else { continue }
                let name = filename.dropLast(suffix.count)
                let id = String(name.suffix(36))
                guard name == id || name.hasSuffix("-" + id), let session = candidates[id] else { continue }
                let prefix = WorkspaceScope.stablePath(root) + "/"
                let normalized = WorkspaceScope.stablePath(url.path)
                guard normalized.hasPrefix(prefix) else { incomplete = true; continue }
                let path = root + "/" + normalized.dropFirst(prefix.count)
                guard let stamp = DirectoryStamp(path) else { incomplete = true; continue }
                matches.append(Rollout(stamp: stamp, session: session))
            }
        }
        return (matches, incomplete)
    }

    /// Each worker owns its parser and path cache. Limit concurrent decompression windows.
    private static func decode(_ pending: [Rollout], trees: [Worktree], exclusions: [String]) async throws -> [Entry] {
        let workers = min(4, pending.count)
        return try await withThrowingTaskGroup(of: [Entry].self) { group in
            for index in 0..<workers {
                group.addTask {
                    let decoder = CounterDecoder(paths: ActivityPaths(trees: trees, exclusions: exclusions))
                    var entries = [Entry]()
                    for i in stride(from: index, to: pending.count, by: workers) {
                        try Task.checkCancellation()
                        let job = pending[i]
                        do {
                            let log = try decoder.read(path: job.stamp.path, session: job.session)
                            entries.append(Entry(stamp: job.stamp, cwd: job.session.cwd, log: log))
                        } catch is CancellationError { throw CancellationError() }
                        catch { continue }
                    }
                    return entries
                }
            }
            var results = [Entry]()
            for try await entries in group { results.append(contentsOf: entries) }
            return results
        }
    }
}

private final class CounterDecoder {
    private let paths: ActivityPaths

    init(paths: ActivityPaths) { self.paths = paths }

    // Only structured paths from completed tools can switch checkouts. Never search
    // the command, its output, the patch body or a message for a repository name.
    private struct Activity: Decodable {
        let type: String
        let payload: Payload
        struct Payload: Decodable {
            let type: String?
            let thread_id: String?
            let cwd: String?
            let item: Item?
        }
        struct Item: Decodable {
            let type: String
            let status: String?
            let cwd: String?
            let changes: [String: Change]?
        }
        struct Change: Decodable { let move_path: String? }
    }

    private struct Location {
        let session: TokenSession
        let paths: ActivityPaths
        var context: Worktree?
        var last: Worktree?
        var edits = Set<Worktree>()
        var commands = Set<Worktree>()

        mutating func reset() {
            context = nil
            last = nil
            edits.removeAll()
            commands.removeAll()
        }

        private func tree(_ value: String, file: Bool) -> Worktree? {
            let path: String
            if value.hasPrefix("file:") {
                guard let url = URL(string: value), url.isFileURL, (url.host ?? "").isEmpty,
                      url.query == nil, url.fragment == nil else { return nil }
                path = url.path
            } else { path = value }
            guard !path.utf8.contains(0), let tree = paths.tree(for: path, file: file),
                  tree.repositoryID == session.tree.repositoryID else { return nil }
            return tree
        }

        mutating func observe(_ activity: Activity) {
            let payload = activity.payload
            if activity.type == "turn_context" {
                context = payload.cwd.flatMap { tree($0, file: false) }
                return
            }
            guard activity.type == "event_msg" else { return }
            if payload.type == "task_started" { reset(); return }
            guard payload.type == "item_completed", payload.thread_id == session.id,
                  let item = payload.item, item.status == "completed" else { return }
            switch item.type {
            case "FileChange":
                for (path, change) in item.changes ?? [:] {
                    if let target = tree(path, file: true) { edits.insert(target) }
                    if let move = change.move_path, let target = tree(move, file: true) { edits.insert(target) }
                }
            case "CommandExecution":
                if let cwd = item.cwd, let target = tree(cwd, file: false) { commands.insert(target) }
            default: break
            }
        }

        mutating func sampleTree() -> Worktree {
            let evidence = edits.isEmpty ? commands : edits
            if !evidence.isEmpty { last = evidence.count == 1 ? evidence.first : nil }
            edits.removeAll(keepingCapacity: true)
            commands.removeAll(keepingCapacity: true)
            return last ?? context ?? session.tree
        }
    }

    private struct Header: Decodable {
        let type: String
        let timestamp: String?
        let payload: Meta

        struct Meta: Decodable {
            let id: String
            let cwd: String?
            let timestamp: String?
            let forked_from_id: String?
        }
    }

    private struct Event: Decodable {
        let type: String
        let timestamp: String
        let payload: Payload

        struct Payload: Decodable {
            let type: String
            let info: Info?
        }
        struct Info: Decodable { let total_token_usage: TokenCounts? }
    }

    private enum RecordKind { case header, activity, counter, other }

    private let decoder = JSONDecoder()
    private let seconds = Date.ISO8601FormatStyle()
    private let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private let lineLimit = 1_048_576

    private func date(_ text: String) -> Date? {
        (try? fractional.parse(text)) ?? (try? seconds.parse(text))
    }

    /// Skip common message and tool-output envelopes without scanning their bodies.
    /// Match longer or reordered records on the slow path. The decoder checks all types.
    private func classify(_ line: Data) -> RecordKind {
        line.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return .other }
            func has(_ marker: StaticString, _ limit: Int) -> Bool {
                memmem(base, min(bytes.count, limit), marker.utf8Start, marker.utf8CodeUnitCount) != nil
            }
            let prefix = 512
            if has(#""response_item""#, prefix) { return .other }
            if has(#""session_meta""#, prefix) { return .header }
            if has(#""token_count""#, prefix) && has(#""event_msg""#, prefix) { return .counter }
            if paths.trees.count > 1 {
                if has(#""task_started""#, prefix) || has(#""turn_context""#, prefix) { return .activity }
                if has(#""item_completed""#, prefix) {
                    if has(#""CommandExecution""#, prefix) || has(#""FileChange""#, prefix) { return .activity }
                    if has(#""AgentMessage""#, prefix) || has(#""UserMessage""#, prefix) ||
                        has(#""Reasoning""#, prefix) || has(#""FunctionCallOutput""#, prefix) { return .other }
                }
            }
            guard bytes.count > prefix else { return .other }
            if has(#""token_count""#, bytes.count) && has(#""event_msg""#, bytes.count) { return .counter }
            if has(#""session_meta""#, bytes.count) { return .header }
            if paths.trees.count > 1 && (has(#""turn_context""#, bytes.count) || has(#""task_started""#, bytes.count) ||
                (has(#""item_completed""#, bytes.count) &&
                    (has(#""CommandExecution""#, bytes.count) || has(#""FileChange""#, bytes.count)))) {
                return .activity
            }
            return .other
        }
    }

    func read(path: String, session: TokenSession) throws -> TokenLog {
        // O_NOFOLLOW_ANY also rejects links in parent directories. Avoid blocking on special files.
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CodexReadError.file(errno) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw CodexReadError.access
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var location = Location(session: session, paths: paths)
        var verified = false
        var log = TokenLog()
        var line = Data()
        var oversized = false
        func consume() throws {
            defer {
                line.removeAll(keepingCapacity: true)
                oversized = false
            }
            guard !line.isEmpty || oversized else { return }
            if !verified {
                guard !oversized, let header = try? decoder.decode(Header.self, from: line),
                      header.type == "session_meta", header.payload.id == session.id,
                      let cwd = header.payload.cwd, WorkspaceScope.stablePath(cwd) == session.cwd else {
                    throw CodexReadError.invalid
                }
                verified = true
                log.created = (header.payload.timestamp ?? header.timestamp).flatMap(date)
                log.parent = header.payload.forked_from_id
                return
            }
            let kind = classify(line)
            if oversized {
                if kind == .counter { log.partial = true }
                return
            }
            switch kind {
            case .other: return
            case .header:
                if let header = try? decoder.decode(Header.self, from: line), header.type == "session_meta" {
                    location.reset()
                    if log.parent == nil, header.payload.id != session.id { log.parent = header.payload.id }
                }
                return
            case .activity:
                if let activity = try? decoder.decode(Activity.self, from: line) { location.observe(activity) }
                return
            case .counter: break
            }
            guard let record = try? decoder.decode(Event.self, from: line) else {
                log.partial = true
                return
            }
            guard record.type == "event_msg", record.payload.type == "token_count" else { return }
            guard let counts = record.payload.info?.total_token_usage, counts.valid,
                  let time = date(record.timestamp), time >= (log.samples.last?.time ?? .distantPast) else {
                log.partial = true
                return
            }
            log.samples.append(TokenSample(time: time, counts: counts, tree: location.sampleTree()))
        }

        try TokenLogStream.read(file, size: info.st_size, compressed: path.hasSuffix(".zst")) { chunk in
            try chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                guard let base = bytes.baseAddress else { return }
                var offset = 0
                while offset < bytes.count {
                    let newline = memchr(base + offset, 10, bytes.count - offset)
                    let end = newline.map { base.distance(to: UnsafeRawPointer($0)) } ?? bytes.count
                    if !oversized {
                        let limit = min(end, offset + lineLimit - line.count)
                        line.append((base + offset).assumingMemoryBound(to: UInt8.self), count: limit - offset)
                        oversized = limit < end
                    }
                    if end < bytes.count { try consume() }
                    offset = end + 1
                }
            }
        }
        try consume()
        guard verified else { throw CodexReadError.invalid }
        return log
    }
}
