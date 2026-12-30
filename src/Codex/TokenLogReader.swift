import Darwin
import Foundation
import SQLite3

/// Restrict the file allowlist to this account's indexed sessions in verified checkouts.
/// Archived sessions and subagents can have their own usage, even when no longer editing.
struct TokenSources: Equatable, Sendable {
    let home: URL
    let profile: String
    let sessions: [TokenSession]

    init(home: URL, threads: MetadataDatabase, owner: SessionKey, trees: [Worktree],
         exclusions: [String]) throws {
        self.home = home
        profile = owner.profile
        let paths = ActivityPaths(trees: trees, exclusions: exclusions)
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

/// Lives only while a worktree list is mounted. Cache decoded counters, never JSONL text.
actor TokenLogReader {
    private struct Entry {
        let stamp: DirectoryStamp
        let cwd: String
        let log: TokenLog
    }

    private var cache: [String: Entry] = [:]
    private var profile: String?

    func report(for sources: TokenSources, period: TokenPeriod, now: Date = Date()) throws -> TokenReport {
        if sources.profile != profile {
            cache = [:]
            profile = sources.profile
        }
        let candidates = Dictionary(sources.sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var logs: [String: TokenLog] = [:]
        var fresh: [String: Entry] = [:]
        var incomplete = false
        let decoder = CounterDecoder()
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
                guard url.pathExtension == "jsonl" else { continue }
                let name = url.deletingPathExtension().lastPathComponent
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
                // A copied ancestor header must not move subsequent events to another checkout.
                if log.parent == nil, header.payload.id != session.id { log.parent = header.payload.id }
                return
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
            log.samples.append(TokenSample(time: time, counts: counts))
        }

        var remaining = info.st_size
        let newline = Data([10])
        while remaining > 0 {
            try Task.checkCancellation()
            guard let chunk = try file.read(upToCount: min(Int(remaining), 131_072)), !chunk.isEmpty else {
                throw CodexReadError.transitioning
            }
            remaining -= off_t(chunk.count)
            var offset = chunk.startIndex
            while offset < chunk.endIndex {
                let end = chunk.range(of: newline, in: offset..<chunk.endIndex)?.lowerBound ?? chunk.endIndex
                if !oversized {
                    let limit = min(end, offset + lineLimit - line.count)
                    line.append(chunk[offset..<limit])
                    oversized = limit < end
                }
                if end < chunk.endIndex { try consume() }
                offset = end + 1
            }
        }
        try consume()
        guard verified else { throw CodexReadError.invalid }
        return log
    }
}
