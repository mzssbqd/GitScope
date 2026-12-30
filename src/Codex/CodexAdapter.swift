import CryptoKit
import Darwin
import Foundation
import SQLite3

/// Only a route belonging to the sole known desktop owner can select a thread.
/// Activity queries never change the selected route.
actor CodexAdapter {
    private let home: URL
    private var directory: DirectoryStamp?
    private var connections: Connections?
    private var cache: Reading?

    private struct DirectoryStamp: Equatable {
        let inode: ino_t
        let seconds: Int
        let nanos: Int

        init(_ url: URL) throws {
            var info = stat()
            guard stat(url.path, &info) == 0 else { throw CodexReadError.file(errno) }
            inode = info.st_ino
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
        }
    }

    private struct Versions: Equatable {
        let global: Int64
        let threads: Int64
    }

    private struct Connections {
        let global: MetadataDatabase
        let threads: MetadataDatabase
        let threadURL: URL

        func versions() throws -> Versions {
            try Versions(global: global.version(), threads: threads.version())
        }
    }

    private struct Reading {
        let versions: Versions
        let signal: DesktopSignal
        let uniqueName: Bool?
        let fallbackProfile: String?
    }

    init(home: URL) {
        self.home = home.resolvingSymlinksInPath().standardizedFileURL
    }

    func close() {
        directory = nil
        connections = nil
        cache = nil
    }

    func read(force: Bool) throws -> DesktopSignal {
        try readMetadata(force: force, checkName: false).signal
    }

    func read(force: Bool, window: WindowEvidence, verifyTitle: Bool) throws -> SessionObservation {
        guard window.running else {
            close()
            return SessionObservation(signal: .inactive("Codex 客户端未运行。"), verified: false, reason: "客户端已退出")
        }
        if window.frontmost, let count = window.count, count > 1 {
            return .uncertain("检测到多个 Codex 窗口，请手动确认工作树。")
        }
        let check = verifyTitle && window.frontmost && window.trusted
        let reading = try readMetadata(force: force, checkName: check)
        guard case .local(let session) = reading.signal else {
            return SessionObservation(signal: reading.signal, verified: false, reason: "没有可确认的本地会话")
        }
        guard check else {
            let reason: String
            if !window.frontmost { reason = "Codex 在后台，仅保留上次会话" }
            else if verifyTitle { reason = "未获辅助功能授权，仅依据最近本地路由" }
            else { reason = "依据最近本地路由，未校验窗口标题" }
            return SessionObservation(signal: reading.signal, verified: false, reason: reason)
        }
        guard let title = window.title, !title.isEmpty, let name = session.name, !name.isEmpty else {
            return .uncertain("无法核对窗口标题与会话名称，请手动确认。")
        }
        guard title == name else { return .uncertain("窗口与最近会话不一致，正在重新核对。") }
        guard reading.uniqueName == true else { return .uncertain("存在同名会话，请手动确认工作树。") }
        guard window.count == 1 else { return .uncertain("无法确认 Codex 主窗口数量，请手动选择工作树。") }
        return SessionObservation(signal: reading.signal, verified: true, reason: "本地路由与唯一窗口标题一致")
    }

    /// Manual and pinned worktrees can show current editors even on a non-project route.
    func activity(in trees: [Worktree], bindings: [SessionBinding], exclusions: [String],
                 visits: [SessionKey] = [], now: Date = Date()) throws -> SessionActivity {
        guard !trees.isEmpty else { return SessionActivity() }
        return try withSessionOwner(bindings: bindings, visits: visits) { threads, owner in
            try SessionIndex.activity(home: home, threads: threads, owner: owner, trees: trees,
                                     bindings: bindings, exclusions: exclusions, now: now)
        }
    }

    /// Select IDs first. The log reader never opens a file to discover its owner.
    func tokenSources(in trees: [Worktree], bindings: [SessionBinding], exclusions: [String],
                      visits: [SessionKey] = []) throws -> TokenSources {
        try withSessionOwner(bindings: bindings, visits: visits) { threads, owner in
            try TokenSources(home: home, threads: threads, owner: owner, trees: trees, exclusions: exclusions)
        }
    }

    private func withSessionOwner<T>(bindings: [SessionBinding], visits: [SessionKey],
                                     _ read: (MetadataDatabase, SessionKey) throws -> T) throws -> T {
        for _ in 0..<3 {
            try Task.checkCancellation()
            let reading = try readMetadata(force: true, checkName: false)
            guard let pair = connections else { throw CodexReadError.unavailable }
            let owner: SessionKey
            if case .local(let anchor) = reading.signal {
                owner = anchor.key
            } else if let profile = reading.fallbackProfile {
                owner = try SessionIndex.observedOwner(pair.threads, profile: profile,
                                                       keys: visits + bindings.map(\.key))
            } else { throw CodexReadError.unavailable }
            let result = try read(pair.threads, owner)
            try Task.checkCancellation()
            guard try pair.versions() == reading.versions,
                  try DatabaseIdentity(url: pair.threadURL) == pair.threads.identity,
                  try DatabaseIdentity(url: home.appendingPathComponent(".codex-global-state.sqlite")) == pair.global.identity
            else { continue }
            return result
        }
        throw CodexReadError.transitioning
    }

    /// A missing or stale activity source must not disturb ordinary route tracking.
    func workingSessions(in tree: Worktree, anchor: LocalSession, bindings: [SessionBinding],
                         now: Date = Date()) throws -> Int {
        guard let pair = connections, let cache, case .local(let current) = cache.signal,
              current == anchor, try pair.versions() == cache.versions else {
            throw CodexReadError.transitioning
        }
        let count = try WorktreeActivity.count(home: home, threads: pair.threads, anchor: anchor,
                                               tree: tree, bindings: bindings, now: now)
        guard try pair.versions() == cache.versions,
              try DatabaseIdentity(url: pair.threadURL) == pair.threads.identity,
              try DatabaseIdentity(url: home.appendingPathComponent(".codex-global-state.sqlite")) == pair.global.identity
        else { throw CodexReadError.transitioning }
        return count
    }

    private func readMetadata(force: Bool, checkName: Bool) throws -> Reading {
        do {
            let pair = try openDatabases()
            for _ in 0..<3 {
                let versions = try pair.versions()
                if !force, let cache, cache.versions == versions, !checkName || cache.uniqueName != nil {
                    return cache
                }
                var fallbackProfile: String?
                let signal = try resolve(pair, fallbackProfile: &fallbackProfile)
                var unique: Bool?
                if checkName {
                    if case .local(let session) = signal, let name = session.name, !name.isEmpty {
                        let matches = try pair.threads.rows("""
                            SELECT 1 FROM threads WHERE archived=0 AND name=? COLLATE BINARY LIMIT 2
                            """, [name]) { _ in true }
                        unique = matches.count == 1
                    } else {
                        unique = false
                    }
                }
                // Route and thread live in different databases. Do not publish across a concurrent write.
                guard try pair.versions() == versions else { continue }
                let reading = Reading(versions: versions, signal: signal, uniqueName: unique,
                                      fallbackProfile: fallbackProfile)
                cache = reading
                return reading
            }
            throw CodexReadError.transitioning
        } catch {
            // A failed query must never expose the pre-failure selection on the next poll.
            close()
            throw error
        }
    }

    private func openDatabases() throws -> Connections {
        let stamp = try DirectoryStamp(home)
        let globalURL = home.appendingPathComponent(".codex-global-state.sqlite")
        let threadURL: URL
        if stamp == directory, let connections {
            threadURL = connections.threadURL
        } else {
            let entries: [String]
            do {
                entries = try FileManager.default.contentsOfDirectory(atPath: home.path)
            } catch let error as CocoaError {
                throw error.code == .fileReadNoPermission ? CodexReadError.access : CodexReadError.unavailable
            }
            let files = entries.filter { name in
                name.hasPrefix("state_") && name.hasSuffix(".sqlite") && name.utf8.count > 13
                    && name.utf8.dropFirst(6).dropLast(7).allSatisfy { (48...57).contains($0) }
            }
            guard let file = files.first else { throw CodexReadError.missing }
            guard files.count == 1 else { throw CodexReadError.multiple }
            threadURL = home.appendingPathComponent(file)
        }
        let globalID = try DatabaseIdentity(url: globalURL)
        let threadID = try DatabaseIdentity(url: threadURL)
        directory = stamp
        if let connections, connections.threadURL == threadURL,
           connections.global.identity == globalID, connections.threads.identity == threadID {
            return connections
        }
        cache = nil
        connections = nil
        let global = try MetadataDatabase(url: globalURL, identity: globalID)
        try global.validate(table: "settings", columns: ["scope", "key", "value"])
        let threads = try MetadataDatabase(url: threadURL, identity: threadID)
        try threads.validate(table: "threads", columns: ["id", "cwd", "name", "archived"])
        try threads.validate(table: "thread_attachments", columns: ["thread_id", "attachment_type", "payload"])
        let pair = Connections(global: global, threads: threads, threadURL: threadURL)
        connections = pair
        return pair
    }

    private func resolve(_ pair: Connections, fallbackProfile: inout String?) throws -> DesktopSignal {
        let owners = try pair.global.rows("""
            SELECT DISTINCT scope FROM settings WHERE scope GLOB 'electron-owner-atom*' LIMIT 2
            """) { try MetadataDatabase.text($0, 0) }
        guard let owner = owners.first else { return .uncertain("尚未找到 Codex 桌面账户。") }
        guard owners.count == 1 else { return .uncertain("检测到多个 Codex 账户，无法确认当前所有者。") }
        let prefix = "electron-owner-atoms:"
        let token = owner.utf8.dropFirst(prefix.utf8.count)
        guard owner.hasPrefix(prefix), token.count == 64,
              token.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return .uncertain("无法验证 Codex 桌面账户标识。") }
        let digest = SHA256.hash(data: Data((home.path + "\0" + owner).utf8))
        let profile = digest.map { String(format: "%02x", $0) }.joined()
        let routes = try pair.global.rows("""
            SELECT value FROM settings WHERE scope=? AND key=? LIMIT 2
            """, [owner, "desktop-last-route-v1"]) { try MetadataDatabase.text($0, 0) }
        if routes.isEmpty { fallbackProfile = profile }
        guard routes.count == 1, let raw = routes.first,
              let route = try Self.route(from: raw, in: pair.global) else {
            return .uncertain("未取得唯一有效的 Codex 本地路由。")
        }
        guard route.hasPrefix("/local/") else {
            if ["/", "/new", "/chat", "/settings"].contains(route)
                || ["/settings/", "/remote/", "/chat/", "/dots/"].contains(where: route.hasPrefix) {
                fallbackProfile = profile
                return .inactive("当前页面没有可跟随的本地项目。")
            }
            return .uncertain("不支持当前页面的路由，请手动确认工作树。")
        }
        let id = String(route.dropFirst(7))
        guard Self.isCanonicalUUID(id) else {
            return .uncertain("无法验证本地会话标识。")
        }
        let rows = try pair.threads.rows("""
            SELECT id, cwd, name FROM threads WHERE id=? COLLATE BINARY AND archived=0 LIMIT 2
            """, [id]) { statement -> (String, String?) in
                guard try MetadataDatabase.text(statement, 0) == id else { throw CodexReadError.invalid }
                let cwd = try MetadataDatabase.text(statement, 1)
                guard Self.isLocalPath(cwd) else { throw CodexReadError.invalid }
                return (cwd, try MetadataDatabase.optionalText(statement, 2))
            }
        guard rows.count == 1, let (cwd, name) = rows.first else {
            return .uncertain("找不到唯一的未归档本地会话，等待客户端更新。")
        }
        let attachments = try Self.attachments(in: pair.threads, id: id)
        return .local(LocalSession(key: SessionKey(profile: profile, id: id),
                                   cwd: cwd, name: name, attachments: attachments))
    }

    private static func isCanonicalUUID(_ text: String) -> Bool {
        guard let uuid = UUID(uuidString: text) else { return false }
        return text == uuid.uuidString.lowercased()
    }

    /// json_tree preserves duplicate keys. Accept only the two observed desktop
    /// envelopes, and never infer the selected thread from a sidebar location.
    private static func route(from raw: String, in db: MetadataDatabase) throws -> String? {
        let entries = try db.rows("""
            SELECT fullkey, type, atom
              FROM json_tree(CASE WHEN json_valid(?1) THEN ?1 ELSE 'null' END) LIMIT 5
            """, [raw]) { row -> (key: String, type: String, value: String?) in
                let type = try MetadataDatabase.text(row, 1)
                return (try MetadataDatabase.text(row, 0), type,
                        type == "text" ? try MetadataDatabase.text(row, 2) : nil)
            }
        if entries.count == 1 { return entries.first?.value }
        guard entries.count == 4, entries.first?.type == "object",
              entries.contains(where: { $0.key == "$.row" && $0.type == "object" }),
              let route = entries.first(where: { $0.key == "$.route" })?.value,
              let location = entries.first(where: { $0.key == "$.row.sidebarThreadLocationId" })?.value
        else { return nil }
        // Sidebar IDs identify the list. Only the route selects a thread within it.
        let parts = location.components(separatedBy: ":")
        switch (parts.first, parts.count) {
        case ("chats", 1):
            return route
        case ("unified-project", 2), ("custom", 3):
            return parts.dropFirst().allSatisfy(isCanonicalUUID) ? route : nil
        default:
            return nil
        }
    }

    private static func isLocalPath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.hasPrefix("//")
    }

    static func attachments(in db: MetadataDatabase, id: String) throws -> [TreeAttachment] {
        let values = try db.rows("""
            SELECT CASE WHEN json_valid(payload) THEN json_extract(payload, '$.root') END,
                   CASE WHEN json_valid(payload) THEN json_extract(payload, '$.workspaceRoot') END
              FROM thread_attachments WHERE thread_id=? COLLATE BINARY AND attachment_type=? LIMIT 65
            """, [id, "worktree"]) { row -> TreeAttachment in
                let root = try MetadataDatabase.text(row, 0)
                let workspace = try MetadataDatabase.optionalText(row, 1)
                guard isLocalPath(root), workspace.map(isLocalPath) ?? true else { throw CodexReadError.invalid }
                return TreeAttachment(root: root, workspaceRoot: workspace)
            }
        guard values.count < 65 else { throw CodexReadError.invalid }
        return Set(values).sorted {
            ($0.root, $0.workspaceRoot ?? "") < ($1.root, $1.workspaceRoot ?? "")
        }
    }
}
