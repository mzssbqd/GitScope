import Darwin
import Foundation

enum GitOwnershipError: LocalizedError, Equatable {
    case invalidMarker, invalidRegistration, externalDirectory

    var errorDescription: String? {
        switch self {
        case .invalidMarker: "当前目录的 .git 标记与 Git 实际目录不匹配，已暂停读取。"
        case .invalidRegistration: "独立工作树登记未指回当前目录，已暂停读取。"
        case .externalDirectory: "外置 Git 目录缺少指回当前工作树的关联证据，已暂停读取。"
        }
    }
}

/// Read-only entry points. Every operation uses the caller's explicit working directory.
struct GitClient: Sendable {
    static var commandCount: UInt64 { GitProcess.commandCount }

    func probe(_ directory: String) async throws -> Worktree? {
        try await discover(directory)?.tree
    }

    private func discover(_ directory: String) async throws -> (tree: Worktree, hashLength: Int)? {
        try Task.checkCancellation()
        let path = try canonicalDirectory(directory)
        let info = try await GitProcess.run(in: path, [
            "rev-parse", "--path-format=absolute", "--show-object-format=storage", "--is-bare-repository",
            "--git-dir", "--git-common-dir", "--is-inside-work-tree", "--show-toplevel"
        ], accepting: [0, 128], timeout: 5)

        if info.status != 0 {
            let error = info.failure("rev-parse")
            if error == .denied || error == .untrusted { throw error }
            if info.bytes.isEmpty && !hasRepositoryMarker(at: path) { return nil }
        }
        // A 40-digit prefix is a valid abbreviation in a SHA-256 repository.
        // Read the storage format in this same identity check to reject such roots.
        guard let end = info.bytes.firstIndex(of: 10) else { throw GitReadError.identityChanged }
        let hashLength: Int
        switch String(decoding: info.bytes[..<end], as: UTF8.self) {
        case "sha1": hashLength = 40
        case "sha256": hashLength = 64
        default: throw GitReadError.malformed("rev-parse")
        }
        let metadata = info.bytes[(end + 1)...]

        // --show-toplevel intentionally fails in bare repositories and .git directories.
        // Accept a bare directory only after a separate successful, bare-safe query.
        if info.status != 0 {
            if metadata.starts(with: "true\n".utf8) {
                let root = try await gitPath("--git-dir", at: path)
                let common = try await gitPath("--git-common-dir", at: path)
                guard contains(root, path) else { throw GitReadError.identityChanged }
                return (try identifiedTree(root: root, gitDir: root, common: common, bare: true), hashLength)
            }
            throw GitReadError.identityChanged
        }

        let lines = metadata.split(separator: 10, omittingEmptySubsequences: false)
        guard lines.first == Data("false".utf8), lines.last?.isEmpty == true else {
            throw GitReadError.malformed("rev-parse")
        }
        let gitDir: String, commonDir: String, root: String
        if lines.count == 6 && lines[3] == Data("true".utf8) {
            gitDir = try decodedDirectory(lines[1])
            commonDir = try decodedDirectory(lines[2])
            root = try decodedDirectory(lines[4])
        } else {
            // rev-parse uses newlines, so query one path per invocation for a
            // repository whose own name contains a newline.
            gitDir = try await gitPath("--git-dir", at: path)
            commonDir = try await gitPath("--git-common-dir", at: path)
            root = try await gitPath("--show-toplevel", at: path)
        }
        guard contains(root, path) else { throw GitReadError.identityChanged }
        let tree = try identifiedTree(root: root, gitDir: gitDir, common: commonDir)
        try checkMarker(tree)
        if !tree.isLinked && tree.gitDir != tree.root + "/.git" {
            try await verifySeparateDirectory(tree)
        }
        return (tree, hashLength)
    }

    func worktrees(_ tree: Worktree) async throws -> [TreeListing] {
        try await verify(tree)
        let result = try await GitProcess.run(in: tree.root, tree: tree, ["worktree", "list", "--porcelain", "-z"])
        try checkIdentity(tree)
        return try GitParser.worktrees(result.bytes)
    }

    func snapshot(_ tree: Worktree) async throws -> GitSnapshot {
        try await verify(tree)
        if tree.isBare {
            let head = try await headHash(tree)
            let commits = try await uncheckedHistory(tree, from: head, skip: 0, limit: 3)
            try checkIdentity(tree)
            return GitSnapshot(tree: tree, branch: nil, head: head, upstream: .unknown,
                               files: [], stash: 0, commits: commits)
        }

        let submodules = try await validateFilters(tree)
        let result = try await GitProcess.run(in: tree.root, tree: tree, [
            "status", "--porcelain=v2", "--branch", "--ahead-behind", "--show-stash",
            "--untracked-files=all", "--renames", "-z", "--ignore-submodules=\(submodules)"
        ])
        try checkWarnings(result)
        let status = try GitParser.status(result.bytes)
        // Pin log to the hash returned by status so a concurrent checkout cannot
        // combine the old branch label with the new branch's commits.
        let commits = try await uncheckedHistory(tree, from: status.head, skip: 0, limit: 3)
        try checkIdentity(tree)
        return GitSnapshot(tree: tree, branch: status.branch, head: status.head, upstream: status.upstream,
                           files: status.files, stash: status.stash, commits: commits)
    }

    func history(_ tree: Worktree, skip: Int, limit: Int) async throws -> [Commit] {
        try await verify(tree)
        let head = try await headHash(tree)
        let commits = try await uncheckedHistory(tree, from: head, skip: skip, limit: limit)
        try checkIdentity(tree)
        return commits
    }

    /// Continue a paginated history from the snapshot's original HEAD, even if
    /// another process checks out a branch or creates a commit between pages.
    func history(_ tree: Worktree, from head: String?, skip: Int, limit: Int) async throws -> [Commit] {
        if let head, !GitParser.validHash(head) { throw GitReadError.malformed("log") }
        try await verify(tree)
        let commits = try await uncheckedHistory(tree, from: head, skip: skip, limit: limit)
        try checkIdentity(tree)
        return commits
    }

    struct HistoryLimit: LocalizedError {
        static let branches = 4_096
        // Bound argv even when every tip is a full SHA-256 object name.
        static let tips = 1_024

        var errorDescription: String? {
            "本地提交图最多读取 \(Self.branches) 个分支和 \(Self.tips) 个不同的提交起点（含 HEAD），请切换到当前 HEAD。"
        }
    }

    /// Capture the roots once per graph. Never use --all or --branches while paging:
    /// the set would move underneath --skip, causing missing or repeated commits.
    func localHistoryTips(_ tree: Worktree, including head: String?) async throws -> [String] {
        if let head, !GitParser.validHash(head) { throw GitReadError.malformed("log") }
        let hashLength = try await verify(tree)
        if let head, head.utf8.count != hashLength { throw GitReadError.malformed("log") }
        let count = HistoryLimit.branches + 1
        // Only direct local heads are roots. An alias may point at a remote-only
        // commit. An alias of a local head is already covered by its target.
        let output = try await GitProcess.run(in: tree.root, tree: tree, [
            "for-each-ref", "--no-color", "--sort=refname", "--count=\(count)",
            "--format=%(if)%(symref)%(then)alias%(else)%(objecttype) %(objectname)%(end)", "refs/heads/"
        ], limit: count * 72) // "commit " + up to 64 hex digits + newline
        try checkWarnings(output)
        // Git can exit successfully after warning that a broken ref was ignored.
        guard output.diagnostics.isEmpty else { throw GitReadError.incomplete }
        let malformed = GitReadError.malformed("for-each-ref")
        let rows = output.bytes.split(separator: 10, omittingEmptySubsequences: false)
        guard rows.last?.isEmpty == true else { throw malformed }
        guard rows.count - 1 <= HistoryLimit.branches else { throw HistoryLimit() }
        var tips = head.map { [$0] } ?? []
        var seen = Set(tips)
        for row in rows.dropLast() {
            if row.elementsEqual("alias".utf8) { continue }
            guard row.starts(with: "commit ".utf8) else { throw malformed }
            let hash = String(decoding: row.dropFirst(7), as: UTF8.self)
            guard GitParser.validHash(hash), hash.utf8.count == hashLength else { throw malformed }
            if seen.insert(hash).inserted {
                guard tips.count < HistoryLimit.tips else { throw HistoryLimit() }
                tips.append(hash)
            }
        }
        try checkIdentity(tree)
        return tips
    }

    func history(_ tree: Worktree, tips: [String], skip: Int, limit: Int) async throws -> [Commit] {
        guard tips.count <= HistoryLimit.tips else { throw HistoryLimit() }
        let hashLength = try await verify(tree)
        guard tips.allSatisfy({ GitParser.validHash($0) && $0.utf8.count == hashLength }) else {
            throw GitReadError.malformed("log")
        }
        let commits = try await uncheckedHistory(tree, tips: tips, skip: skip, limit: limit)
        try checkIdentity(tree)
        return commits
    }

    /// Ask Git for one immutable object and compare merges to their first parent.
    /// --root compares an initial commit to the empty tree in either object format.
    func commitDetails(_ tree: Worktree, commit: Commit) async throws -> CommitDetails {
        guard GitParser.validHash(commit.hash) else { throw GitReadError.malformed("log") }
        try await verify(tree)
        let submodules = try await validateFilters(tree, inspectChildren: false)
        let output = try await GitProcess.run(in: tree.root, tree: tree, [
            "log", "-1", "-z", "--format=%H%x00%B", "--encoding=UTF-8", "--numstat",
            "--root", "--diff-merges=first-parent", "--find-renames", "--submodule=short",
            "--ignore-submodules=\(submodules)", "--no-ext-diff", "--no-textconv", "--no-color",
            "--no-show-signature", "--no-decorate", "--no-notes", commit.hash, "--"
        ], limit: 512 * 1024, truncate: true)
        try checkWarnings(output)
        let details = try GitParser.commitDetails(output, expectedHash: commit.hash)
        try checkIdentity(tree)
        return details
    }

    func countSince(_ tree: Worktree, old: String, new: String) async throws -> Int? {
        guard GitParser.validHash(old), GitParser.validHash(new) else { throw GitReadError.malformed("rev-list") }
        try await verify(tree)
        let ancestry = try await GitProcess.run(in: tree.root, tree: tree,
            ["merge-base", "--is-ancestor", old, new], accepting: [0, 1])
        guard ancestry.status == 0 else { return nil }
        let result = try await GitProcess.run(in: tree.root, tree: tree,
                                              ["rev-list", "--count", "\(old)..\(new)", "--"])
        try checkIdentity(tree)
        guard let count = Int(String(decoding: result.bytes, as: UTF8.self).trimmingCharacters(in: .newlines)),
              count >= 0 else { throw GitReadError.malformed("rev-list") }
        return count
    }

    /// Use the same immutable object and merge base as commitDetails. Passing
    /// both literal paths keeps a rename intact even when its contents changed.
    func diff(_ tree: Worktree, commit: Commit, file: CommitFile) async throws -> GitDiff {
        guard GitParser.validHash(commit.hash) else { throw GitReadError.malformed("show") }
        guard file.additions != nil else { return .notice("二进制文件，不显示文本差异。") }
        guard let path = relativePath(file.rawPath) else { return .notice("文件路径无法安全转换为 UTF-8。") }
        var paths = [path]
        if let source = file.rawOriginalPath {
            guard let original = relativePath(source) else { return .notice("原路径无法安全转换为 UTF-8。") }
            paths.append(original)
        }
        let length = try await verify(tree)
        guard commit.hash.utf8.count == length else { throw GitReadError.malformed("show") }
        let submodules = try await validateFilters(tree, inspectChildren: false)
        let output = try await GitProcess.run(in: tree.root, tree: tree, [
            "show", "--format=", "--root", "--diff-merges=first-parent", "--find-renames",
            "--submodule=short", "--ignore-submodules=\(submodules)", "--no-ext-diff", "--no-textconv",
            "--no-color", "--no-show-signature", "--no-decorate", "--no-notes", "--patch", commit.hash, "--"
        ] + paths, limit: 512 * 1024, truncate: true)
        try checkIdentity(tree)
        try checkWarnings(output)
        return textPatch(output.bytes, truncated: output.truncated)
    }

    func diff(_ tree: Worktree, file: FileChange, staged: Bool) async throws -> GitDiff {
        guard !tree.isBare else { return .notice("裸仓库没有工作区差异。") }
        if file.conflict && staged { return .notice("冲突尚未解决，请查看工作区的合并差异。") }
        if file.untracked && !(staged && file.staged) {
            return .notice("未跟踪文件仅显示路径，不读取文件内容。")
        }
        guard let path = relativePath(file.rawPath) else { return .notice("文件路径无法安全转换为 UTF-8。") }
        var paths = [path]
        if let source = file.originalPath, (staged ? file.index : file.working) == "R" {
            guard let path = relativePath(source) else { return .notice("原路径无法安全转换为 UTF-8。") }
            paths.append(path)
        }
        try await verify(tree)
        let submodules = try await validateFilters(tree, inspectChildren: file.submodule != nil)
        var args = [
            "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames",
            "--submodule=short", "--ignore-submodules=\(submodules)", "--patch", "-z"
        ]
        args.append(file.conflict ? "--cc" : "--numstat")
        if staged { args.append("--cached") }
        args += ["--"] + paths
        let result = try await GitProcess.run(in: tree.root, tree: tree, args, limit: 512 * 1024, truncate: true)
        try checkIdentity(tree)
        try checkWarnings(result)
        if result.bytes.isEmpty { return .notice("此区域当前没有可显示的差异。") }
        // --numstat -z emits two '-' fields for binary data. No parsing of
        // localized "Binary files ... differ" prose is needed.
        let patch: Data
        if file.conflict {
            // Combined merge patches have no NUL-separated numstat preamble.
            patch = result.bytes
        } else {
            guard let boundary = result.bytes.range(of: Data([0, 0])) else { throw GitReadError.malformed("diff") }
            if result.bytes.starts(with: "-\t-\t".utf8) { return .notice("二进制文件，不显示文本差异。") }
            patch = result.bytes[boundary.upperBound...]
        }
        return textPatch(patch, truncated: result.truncated)
    }

    private func textPatch(_ patch: Data, truncated: Bool) -> GitDiff {
        if patch.contains(0) { return .notice("差异包含二进制内容。") }
        if patch.isEmpty { return .notice("没有可显示的文本差异。") }
        return .text(String(decoding: patch, as: UTF8.self), truncated: truncated)
    }

    private func uncheckedHistory(_ tree: Worktree, from head: String?, skip: Int, limit: Int) async throws -> [Commit] {
        guard let head else { return [] }
        return try await uncheckedHistory(tree, tips: [head], skip: skip, limit: limit)
    }

    private func uncheckedHistory(_ tree: Worktree, tips: [String], skip: Int, limit: Int) async throws -> [Commit] {
        guard !tips.isEmpty, limit > 0 else { return [] }
        // A ref name can contain a comma. Git forbids ASCII control characters,
        // so unit separators delimit both decorations and HEAD's symbolic pointer.
        let refs = "%(decorate:prefix=,suffix=,separator=%x1f,pointer=%x1f,tag=)"
        let result = try await GitProcess.run(in: tree.root, tree: tree, [
            "log", "-z", "--format=%H%x00%P%x00%an%x00%ct%x00%s%x00" + refs,
            "--decorate=full", "--decorate-refs=HEAD", "--decorate-refs=refs/heads/*",
            "--decorate-refs=refs/tags/*", "--decorate-refs=refs/remotes/*",
            "--topo-order", "--encoding=UTF-8", "--no-patch", "--no-color", "--no-show-signature", "--no-notes",
            "--no-ext-diff", "--no-textconv", "--skip=\(max(skip, 0))", "-n", String(limit)
        ] + tips + ["--"])
        return try GitParser.history(result.bytes)
    }

    private func headHash(_ tree: Worktree) async throws -> String? {
        let result = try await GitProcess.run(in: tree.root, tree: tree,
            ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], accepting: [0, 1])
        if result.status == 1 { return nil }
        let hash = String(decoding: result.bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard GitParser.validHash(hash) else { throw GitReadError.malformed("rev-parse") }
        return hash
    }

    @discardableResult
    private func verify(_ tree: Worktree) async throws -> Int {
        do {
            guard let observed = try await discover(tree.root), observed.tree == tree else {
                throw GitReadError.identityChanged
            }
            return observed.hashLength
        } catch GitReadError.invalidPath {
            throw GitReadError.identityChanged
        }
    }

    /// Replacing .git at the same path must invalidate an existing binding.
    /// Directory timestamps that change on ordinary commits (mtime, ctime)
    /// cannot serve as stable repository identifiers.
    private func identifiedTree(root: String, gitDir: String, common: String, bare: Bool = false) throws -> Worktree {
        func identity(_ directory: String) throws -> String {
            var info = stat()
            guard lstat(directory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                throw GitReadError.identityChanged
            }
            let birth = info.st_birthtimespec
            return "\(info.st_dev):\(info.st_ino):\(birth.tv_sec):\(birth.tv_nsec)"
        }
        let value = try identity(gitDir) + "/" + identity(common)
        return Worktree(root: root, gitDir: gitDir, commonDir: common, isBare: bare, repositoryIdentity: value)
    }

    private func checkIdentity(_ tree: Worktree) throws {
        try Task.checkCancellation()
        let observed = try identifiedTree(root: tree.root, gitDir: tree.gitDir,
                                          common: tree.commonDir, bare: tree.isBare)
        guard observed == tree else { throw GitReadError.identityChanged }
        try checkMarker(tree)
    }

    /// A copied .git file can make rev-parse report a new root for another repository.
    /// Validate the marker and, for a linked tree, the reverse pointer in its own registration.
    private func checkMarker(_ tree: Worktree) throws {
        if tree.isBare { return }
        let marker = tree.root + "/.git"
        var info = stat()
        guard lstat(marker, &info) == 0 else { throw GitReadError.identityChanged }
        if info.st_mode & S_IFMT == S_IFDIR {
            guard !tree.isLinked, tree.gitDir == marker else { throw GitOwnershipError.invalidMarker }
            return
        }
        guard info.st_mode & S_IFMT == S_IFREG,
              try pointer(marker, prefix: "gitdir: ") == tree.gitDir else {
            throw GitOwnershipError.invalidMarker
        }
        if tree.isLinked {
            let directory = URL(fileURLWithPath: tree.gitDir, isDirectory: true)
            guard directory.deletingLastPathComponent().path == tree.commonDir + "/worktrees",
                  try pointer(tree.gitDir + "/gitdir", prefix: "") == marker else {
                throw GitOwnershipError.invalidRegistration
            }
        }
    }

    /// Read only bounded, regular metadata files. The reverse path can be relative
    /// when a worktree was created with --relative-paths.
    private func pointer(_ file: String, prefix: String) throws -> String {
        let fd = Darwin.open(file, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw GitOwnershipError.invalidMarker }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= Int(PATH_MAX) + 16 else { throw GitOwnershipError.invalidMarker }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        let size = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard size == bytes.count, bytes.starts(with: prefix.utf8) else { throw GitOwnershipError.invalidMarker }
        while bytes.last == 10 || bytes.last == 13 { bytes.removeLast() }
        let value = bytes.dropFirst(prefix.utf8.count)
        guard !value.isEmpty, !value.contains(0), let path = String(bytes: value, encoding: .utf8) else {
            throw GitOwnershipError.invalidMarker
        }
        let base = URL(fileURLWithPath: file).deletingLastPathComponent().path
        return URL(fileURLWithPath: path.hasPrefix("/") ? path : base + "/" + path).resolvingSymlinksInPath().path
    }

    /// Submodules and explicitly mapped separate Git directories point back through
    /// core.worktree. Without that evidence only private metadata inside this root is safe.
    private func verifySeparateDirectory(_ tree: Worktree) async throws {
        let components = tree.gitDir.split(separator: "/")
        guard components.last?.lowercased() != ".git" else { throw GitOwnershipError.externalDirectory }
        let setting = try await GitProcess.run(in: tree.root, tree: tree,
            ["config", "--local", "--no-includes", "--null", "--get", "core.worktree"],
            accepting: [0, 1], limit: Int(PATH_MAX) + 1)
        if setting.status == 1 {
            guard tree.gitDir.hasPrefix(tree.root + "/"),
                  !components.contains(where: { $0.lowercased() == ".git" }) else {
                throw GitOwnershipError.externalDirectory
            }
            return
        }
        guard setting.bytes.last == 0, let path = String(data: setting.bytes.dropLast(), encoding: .utf8),
              !path.isEmpty, !path.utf8.contains(0) else { throw GitOwnershipError.externalDirectory }
        let root = path.hasPrefix("/") ? path : tree.gitDir + "/" + path
        guard try canonicalDirectory(root) == tree.root else { throw GitOwnershipError.externalDirectory }
    }

    /// A status or diff may run a configured clean/process filter. Ask Git for
    /// names only, including conditional includes and per-worktree config.
    /// Recursing into initialized submodules requires the same check on each child.
    private func validateFilters(_ tree: Worktree, inspectChildren: Bool = true, depth: Int = 0) async throws -> String {
        guard depth <= 8 else { throw GitReadError.unsafeSubmodule }
        let filters = try await GitProcess.run(in: tree.root, tree: tree, [
            "config", "--includes", "--null", "--name-only", "--get-regexp", #"^filter\..*\.(clean|process|smudge)$"#
        ], accepting: [0, 1])
        guard filters.status == 1 else { throw GitReadError.externalFilter }
        let manager = FileManager.default
        guard inspectChildren && (depth > 0 || manager.fileExists(atPath: tree.root + "/.gitmodules") ||
                                  manager.fileExists(atPath: tree.commonDir + "/modules")) else {
            return "dirty"
        }
        let entries = try await GitProcess.run(in: tree.root, tree: tree, ["ls-files", "--stage", "-z"])
        for entry in entries.bytes.split(separator: 0) where entry.starts(with: "160000 ".utf8) {
            guard let tab = entry.firstIndex(of: 9), let component = relativePath(entry[(tab + 1)...]) else {
                throw GitReadError.unsafeSubmodule
            }
            let child = tree.root + "/" + component
            guard manager.fileExists(atPath: child + "/.git") else { continue }
            let canonical = try canonicalDirectory(child)
            guard canonical == child, let nested = try await probe(child), !nested.isBare, nested.root == canonical else {
                throw GitReadError.unsafeSubmodule
            }
            _ = try await validateFilters(nested, depth: depth + 1)
        }
        return "none"
    }

    private func checkWarnings(_ result: GitOutput) throws {
        guard !result.diagnostics.isEmpty else { return }
        let error = result.failure("status")
        if error == .denied || error == .untrusted { throw error }
        let text = String(decoding: result.diagnostics, as: UTF8.self)
        if text.contains("could not open directory") || text.contains("unable to access") {
            throw GitReadError.incomplete
        }
    }

    private func relativePath(_ data: Data) -> String? {
        guard !data.isEmpty, !data.contains(0), let path = String(data: data, encoding: .utf8),
              !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        return path
    }

    private func gitPath(_ option: String, at directory: String) async throws -> String {
        let output = try await GitProcess.run(in: directory, ["rev-parse", "--path-format=absolute", option])
        guard output.bytes.last == 10 else { throw GitReadError.malformed("rev-parse") }
        return try decodedDirectory(output.bytes.dropLast())
    }

    private func decodedDirectory(_ bytes: Data) throws -> String {
        guard let path = String(data: bytes, encoding: .utf8) else { throw GitReadError.invalidPath }
        return try canonicalDirectory(path)
    }

    private func canonicalDirectory(_ input: String) throws -> String {
        guard input.hasPrefix("/"), !input.utf8.contains(0) else { throw GitReadError.invalidPath }
        let path = URL(fileURLWithPath: input, isDirectory: true).resolvingSymlinksInPath().path
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else {
            throw GitReadError.invalidPath
        }
        guard FileManager.default.isReadableFile(atPath: path) else { throw GitReadError.denied }
        return path
    }

    private func contains(_ root: String, _ path: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    private func hasRepositoryMarker(at directory: String) -> Bool {
        var cursor = URL(fileURLWithPath: directory, isDirectory: true)
        let manager = FileManager.default
        while cursor.path != "/" {
            if manager.fileExists(atPath: cursor.path + "/.git") ||
                (manager.fileExists(atPath: cursor.path + "/HEAD") &&
                 manager.fileExists(atPath: cursor.path + "/objects")) { return true }
            cursor.deleteLastPathComponent()
        }
        return false
    }
}
