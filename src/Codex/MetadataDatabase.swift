import Darwin
import Foundation
import SQLite3

enum CodexReadError: LocalizedError, Equatable {
    case missing
    case multiple
    case access
    case busy
    case incompatible
    case invalid
    case unavailable
    case transitioning

    var errorDescription: String? {
        switch self {
        case .missing: return "找不到 Codex 本地状态库，请先打开桌面客户端。"
        case .multiple: return "检测到多个版本的会话库，无法确认当前版本。请手动选择工作树。"
        case .access: return "没有读取 Codex 状态库的权限，请检查访问权限或手动选择工作树。"
        case .busy: return "Codex 状态库暂时被占用，稍后重试。"
        case .incompatible: return "Codex 状态库结构已变化，无法安全识别会话。"
        case .invalid: return "会话元数据格式异常，请手动确认工作树。"
        case .unavailable: return "Codex 状态库暂时不可读，请重试或手动选择工作树。"
        case .transitioning: return "会话信号正在变化，等待复核。"
        }
    }

    static func sqlite(_ code: Int32) -> Self {
        switch code & 0xff {
        case SQLITE_BUSY, SQLITE_LOCKED: return .busy
        case SQLITE_PERM, SQLITE_AUTH, SQLITE_READONLY, SQLITE_CANTOPEN: return .access
        case SQLITE_ERROR, SQLITE_SCHEMA: return .incompatible
        case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_MISMATCH: return .invalid
        default: return .unavailable
        }
    }

    static func file(_ code: Int32) -> Self {
        switch code {
        case ENOENT, ENOTDIR: return .missing
        case EACCES, EPERM, ELOOP: return .access
        default: return .unavailable
        }
    }
}

/// Re-open an atomically replaced database even when its data_version equals the old one.
struct DatabaseIdentity: Equatable {
    let device: dev_t
    let inode: ino_t

    init(url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CodexReadError.file(errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG, access(url.path, R_OK) == 0 else {
            throw CodexReadError.access
        }
        device = info.st_dev
        inode = info.st_ino
    }
}

/// Lives entirely within CodexAdapter. Each statement is finalized before returning.
final class MetadataDatabase {
    let identity: DatabaseIdentity
    private let handle: OpaquePointer

    init(url: URL, identity: DatabaseIdentity) throws {
        self.identity = identity
        // SQLite can create sidecars even on a read-only WAL connection. Never bootstrap
        // an inactive WAL database. The live client must have opened its own files first.
        var header = [UInt8](repeating: 0, count: 20)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CodexReadError.file(errno) }
        defer { Darwin.close(fd) }
        guard pread(fd, &header, header.count, 0) == header.count else { throw CodexReadError.invalid }
        if header[18] == 2 || header[19] == 2 {
            for suffix in ["-wal", "-shm"] {
                guard access(url.path + suffix, R_OK) == 0 else {
                    throw errno == ENOENT ? CodexReadError.busy : CodexReadError.file(errno)
                }
            }
        }
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW
        // Foundation abbreviates /private/var to /var on macOS. NOFOLLOW also rejects
        // that parent alias. Resolve only the directory, never the database file itself.
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else {
            throw CodexReadError.file(errno)
        }
        defer { free(parent) }
        let physicalPath = String(cString: parent) + "/" + url.lastPathComponent
        let result = sqlite3_open_v2(physicalPath, &connection, flags, nil)
        guard result == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw CodexReadError.sqlite(result)
        }
        handle = connection
        guard try DatabaseIdentity(url: url) == identity else { throw CodexReadError.transitioning }
        guard sqlite3_db_readonly(handle, "main") == 1 else { throw CodexReadError.access }
        sqlite3_busy_timeout(handle, 75)
        let setup = sqlite3_exec(handle, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;", nil, nil, nil)
        guard setup == SQLITE_OK else { throw CodexReadError.sqlite(setup) }
    }

    deinit { sqlite3_close(handle) }

    /// A short, consistent read of multiple tables while Codex continues writing its WAL.
    func snapshot<T>(_ body: () throws -> T) throws -> T {
        let status = sqlite3_exec(handle, "BEGIN", nil, nil, nil)
        guard status == SQLITE_OK else { throw CodexReadError.sqlite(status) }
        defer { sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) }
        return try body()
    }

    func version() throws -> Int64 {
        let values = try rows("PRAGMA data_version") { sqlite3_column_int64($0, 0) }
        guard let value = values.first else { throw CodexReadError.incompatible }
        return value
    }

    func validate(table: String, columns: Set<String>) throws {
        let names = try rows("""
            SELECT p.name FROM pragma_table_info(?) p
            WHERE EXISTS (SELECT 1 FROM pragma_table_list
                          WHERE schema='main' AND type='table' AND name=?)
            """, [table, table]) { try Self.text($0, 0) }
        guard columns.isSubset(of: names) else { throw CodexReadError.incompatible }
    }

    func rows<T>(_ sql: String, _ parameters: [String] = [],
                 _ map: (OpaquePointer) throws -> T) throws -> [T] {
        var prepared: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &prepared, nil)
        guard result == SQLITE_OK, let prepared else { throw CodexReadError.sqlite(result) }
        defer { sqlite3_finalize(prepared) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in parameters.enumerated() {
            let result = sqlite3_bind_text(prepared, Int32(index + 1), value, -1, transient)
            guard result == SQLITE_OK else { throw CodexReadError.sqlite(result) }
        }
        var values: [T] = []
        while true {
            let step = sqlite3_step(prepared)
            switch step {
            case SQLITE_ROW: values.append(try map(prepared))
            case SQLITE_DONE: return values
            default: throw CodexReadError.sqlite(step)
            }
        }
    }

    static func text(_ statement: OpaquePointer, _ index: Int32) throws -> String {
        guard sqlite3_column_type(statement, index) == SQLITE_TEXT,
              let pointer = sqlite3_column_text(statement, index) else { throw CodexReadError.invalid }
        let count = Int(sqlite3_column_bytes(statement, index))
        guard count <= 16_384,
              let string = String(bytes: UnsafeBufferPointer(start: pointer, count: count), encoding: .utf8),
              !string.utf8.contains(0) else { throw CodexReadError.invalid }
        return string
    }

    static func optionalText(_ statement: OpaquePointer, _ index: Int32) throws -> String? {
        try sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : text(statement, index)
    }
}
