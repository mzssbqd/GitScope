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
    private struct Entry {
        let stamp: DirectoryStamp
        let cwd: String
        let log: TokenLog
    }

    private var cache: [String: Entry] = [:]
    private var profile: String?
    private var trees = [Worktree]()
    private var exclusions = [String]()

    func report(for sources: TokenSources, period: TokenPeriod, now: Date = Date()) throws -> TokenReport {
        if sources.profile != profile || sources.trees != trees || sources.exclusions != exclusions {
            trees = sources.trees
            exclusions = sources.exclusions
            cache = [:]
            profile = sources.profile
        }
        let candidates = Dictionary(sources.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var logs: [String: TokenLog] = [:]
        var fresh: [String: Entry] = [:]
        var incomplete = false
        let decoder = CounterDecoder(paths: ActivityPaths(trees: trees, exclusions: exclusions))
        guard !candidates.isEmpty else {
            cache = [:]
            return try TokenReport(sessions: [], logs: [:], period: period, now: now)
        }
        guard let home = WorkspaceScope.physical(sources.home.path) else { throw CodexReadError.access }
        for directory in ["sessions", "archived_sessions"] {
            let root = home + "/" + directory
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
                let logURL = url.pathExtension == "zst" ? url.deletingPathExtension() : url
                guard logURL.pathExtension == "jsonl" else { continue }
                let name = logURL.deletingPathExtension().lastPathComponent
                let id = String(name.suffix(36))
                guard name == id || name.hasSuffix("-" + id), let session = candidates[id] else { continue }
                let prefix = WorkspaceScope.stablePath(root) + "/"
                let normalized = WorkspaceScope.stablePath(url.path)
                guard normalized.hasPrefix(prefix) else { incomplete = true; continue }
                let path = root + "/" + normalized.dropFirst(prefix.count)
                guard let stamp = DirectoryStamp(path) else { incomplete = true; continue }
                let entry: Entry
                if let saved = cache[path], saved.stamp == stamp, saved.cwd == session.cwd {
                    entry = saved
                } else {
                    do {
                        let log = try decoder.read(path: path, session: session)
                        entry = Entry(stamp: stamp, cwd: session.cwd, log: log)
                    } catch is CancellationError { throw CancellationError() }
                    catch { incomplete = true; continue }
                }
                fresh[path] = entry
                // The same rollout sometimes exists in both roots. Keep one coherent series.
                if let prior = logs[id] {
                    let old = prior.samples.last?.time ?? .distantPast
                    let new = entry.log.samples.last?.time ?? .distantPast
                    if old > new || old == new && prior.samples.count >= entry.log.samples.count { continue }
                }
                logs[id] = entry.log
            }
        }
        cache = fresh
        return try TokenReport(sessions: sources.sessions, logs: logs, period: period, now: now,
                               incompleteScan: incomplete)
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

    private let decoder = JSONDecoder()
    private let seconds = ISO8601DateFormatter()
    private let fractional: ISO8601DateFormatter = {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format
    }()
    private let meta = Data(#""session_meta""#.utf8)
    private let counter = Data(#""token_count""#.utf8)
    private let event = Data(#""event_msg""#.utf8)
    private let item = Data(#""item_completed""#.utf8)
    private let command = Data(#""CommandExecution""#.utf8)
    private let edit = Data(#""FileChange""#.utf8)
    private let task = Data(#""task_started""#.utf8)
    private let context = Data(#""turn_context""#.utf8)
    private let lineLimit = 1_048_576

    private func date(_ text: String) -> Date? {
        fractional.date(from: text) ?? seconds.date(from: text)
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
            if oversized {
                if line.prefix(512).range(of: counter) != nil { log.partial = true }
                return
            }
            if line.range(of: meta) != nil, let header = try? decoder.decode(Header.self, from: line),
               header.type == "session_meta" {
                location.reset()
                // A copied ancestor header must not move subsequent events to another checkout.
                if log.parent == nil, header.payload.id != session.id { log.parent = header.payload.id }
                return
            }
            if paths.trees.count > 1 {
                let prefix = line.prefix(1024)
                if prefix.range(of: task) != nil || prefix.range(of: context) != nil ||
                    (prefix.range(of: item) != nil && (prefix.range(of: command) != nil || prefix.range(of: edit) != nil)),
                   let activity = try? decoder.decode(Activity.self, from: line) {
                    location.observe(activity)
                }
            }
            guard line.range(of: counter) != nil, line.range(of: event) != nil else { return }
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
                    let end = memchr(base + offset, 10, bytes.count - offset).map { base.distance(to: UnsafeRawPointer($0)) } ?? bytes.count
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
