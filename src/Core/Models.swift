import Foundation

/// Paths are absolute and canonical. A linked worktree has its own gitDir and shares commonDir.
struct Worktree: Hashable, Codable, Sendable, Identifiable {
    let root: String
    let gitDir: String
    let commonDir: String
    var isBare: Bool = false
    var repositoryIdentity: String? = nil
    var id: String { [root, gitDir, commonDir, repositoryIdentity ?? ""].joined(separator: "\u{0}") }
    var isLinked: Bool { !isBare && gitDir != commonDir }
    /// The last identity component belongs to the common Git directory.
    /// A new repository created at an old path must not inherit its worktrees.
    var repositoryID: String {
        commonDir + "\u{0}" + (repositoryIdentity?.split(separator: "/").last.map(String.init) ?? "")
    }
    var name: String { URL(fileURLWithPath: root).lastPathComponent }
    var kind: String { isBare ? "裸仓库" : (isLinked ? "独立工作树" : "主工作树") }
}

struct TreeListing: Equatable, Sendable {
    let path: String
    let head: String?
    let branch: String?
    let locked: Bool
    let prunable: Bool
    let bare: Bool
}

struct Commit: Equatable, Sendable, Identifiable {
    let hash: String
    let parents: [String]
    let author: String
    let date: Date
    let subject: String
    /// Full names distinguish a local branch, remote-tracking ref and tag with the same short name.
    var refs: [String] = []
    var id: String { hash }
    var shortHash: String { String(hash.prefix(8)) }
}

/// Loaded for the selected commit only. The history and status caches retain lightweight Commit values.
struct CommitDetails: Equatable, Sendable {
    let body: String
    let files: [CommitFile]
    let truncated: Bool
}

struct CommitFile: Equatable, Sendable {
    let rawPath: Data
    let additions: Int?
    let deletions: Int?
    let rawOriginalPath: Data?
    var path: String { String(decoding: rawPath, as: UTF8.self) }
    var originalPath: String? { rawOriginalPath.map { String(decoding: $0, as: UTF8.self) } }
    var displayPath: String { (originalPath.map { $0.singleLine + " → " } ?? "") + path.singleLine }

    init(rawPath: Data, additions: Int?, deletions: Int?, rawOriginalPath: Data? = nil) {
        self.rawPath = rawPath
        self.additions = additions
        self.deletions = deletions
        self.rawOriginalPath = rawOriginalPath
    }

    init(path: String, additions: Int?, deletions: Int?, originalPath: String? = nil) {
        self.init(rawPath: Data(path.utf8), additions: additions, deletions: deletions,
                  rawOriginalPath: originalPath.map { Data($0.utf8) })
    }
}

struct FileChange: Equatable, Sendable, Identifiable {
    /// Git's uninterpreted path bytes are kept for identity and safe diff selection.
    let rawPath: Data
    var originalPath: Data? = nil
    let index: String
    let working: String
    var submodule: String? = nil
    var alsoUntracked: Bool = false
    var id: Data { rawPath }
    var path: String { String(decoding: rawPath, as: UTF8.self) }
    var untracked: Bool { alsoUntracked || index == "?" || working == "?" }
    var conflict: Bool { index == "U" || working == "U" || (index == "A" && working == "A") || (index == "D" && working == "D") }
    var staged: Bool { !conflict && ![".", " ", "?"].contains(index) }
    var unstaged: Bool { !conflict && ![".", " ", "?"].contains(working) }
}

enum Upstream: Equatable, Sendable {
    case none, detached, unborn, unknown
    case gone(String)
    case tracking(name: String, ahead: Int, behind: Int)
}

struct GitSnapshot: Equatable, Sendable {
    let tree: Worktree
    let branch: String?
    let head: String?
    let upstream: Upstream
    let files: [FileChange]
    let stash: Int
    let commits: [Commit]
    let readAt: Date
    let conflicts: Int
    let staged: Int
    let unstaged: Int
    let untracked: Int

    init(tree: Worktree, branch: String?, head: String?, upstream: Upstream,
         files: [FileChange], stash: Int, commits: [Commit], readAt: Date = Date()) {
        self.tree = tree
        self.branch = branch
        self.head = head
        self.upstream = upstream
        self.files = files
        self.stash = stash
        self.commits = commits
        self.readAt = readAt
        conflicts = files.lazy.filter(\.conflict).count
        staged = files.lazy.filter(\.staged).count
        unstaged = files.lazy.filter(\.unstaged).count
        untracked = files.lazy.filter(\.untracked).count
    }
    var branchLabel: String {
        if tree.isBare { return "裸仓库" }
        if let branch { return branch }
        if let head { return "分离 HEAD · " + head.prefix(8) }
        return "尚无提交"
    }
}

/// Sidebar filtering must not keep thousands of FileChange records alive for each project.
struct WorktreeSummary: Equatable, Sendable {
    let isBare: Bool
    let branchLabel: String
    let fileCount: Int
    let conflicts: Int

    init(_ snapshot: GitSnapshot) {
        isBare = snapshot.tree.isBare
        branchLabel = snapshot.branchLabel
        fileCount = snapshot.files.count
        conflicts = snapshot.conflicts
    }
}

enum GitDiff: Equatable, Sendable {
    case text(String, truncated: Bool)
    case notice(String)
}

struct SessionKey: Codable, Hashable, Sendable {
    let profile: String
    let id: String
}

struct TreeAttachment: Hashable, Codable, Sendable {
    let root: String
    let workspaceRoot: String?
}

struct LocalSession: Equatable, Sendable {
    let key: SessionKey
    let cwd: String
    let name: String?
    let attachments: [TreeAttachment]
}

enum DesktopSignal: Equatable, Sendable {
    case local(LocalSession)
    case inactive(String)
    case uncertain(String)
}

struct SessionBinding: Equatable, Sendable, Codable {
    let key: SessionKey
    let cwd: String
    let attachments: [TreeAttachment]
    let trees: [Worktree]
    /// Preserves the targets as they were when the choice was made. Missing paths are
    /// omitted from the map. An absent map denotes a record from before this check.
    let resolvedPaths: [String: String]?

    init(session: LocalSession, trees: [Worktree], resolvedPaths: [String: String]? = nil) {
        key = session.key
        cwd = session.cwd
        attachments = session.attachments
        self.trees = trees
        self.resolvedPaths = resolvedPaths ?? Self.resolvePaths(session)
    }

    static func resolvePaths(_ session: LocalSession) -> [String: String] {
        var inputs: Set<String> = [session.cwd]
        for attachment in session.attachments {
            inputs.insert(attachment.root)
            if let base = attachment.workspaceRoot { inputs.insert(base) }
        }
        var result: [String: String] = [:]
        for input in inputs {
            guard input.hasPrefix("/"), !input.utf8.contains(0), let target = realpath(input, nil) else { continue }
            defer { free(target) }
            result[input] = String(validatingUTF8: target)
        }
        return result
    }
}

struct ScanOptions: Sendable, Equatable {
    var allowedRoots: [String] = []
    var excludedNames: [String] = []
    var nested: Bool = false
}

struct ScanResult: Sendable, Equatable {
    let trees: [Worktree]
    var warnings: [String] = []
}

enum Resolution: Sendable, Equatable {
    case selected([Worktree], reason: String)
    case choose([Worktree], reason: String)
    case unavailable(String)
}
