import Darwin
import Foundation

/// Read-only entry points. Every operation uses the caller's explicit working directory.
struct GitClient: Sendable {
    static var commandCount: UInt64 { GitProcess.commandCount }

    func probe(_ directory: String) async throws -> Worktree? {
        try Task.checkCancellation()
        let path = try canonicalDirectory(directory)
        let info = try await GitProcess.run(in: path, [
            "rev-parse", "--path-format=absolute", "--is-bare-repository",
            "--git-dir", "--git-common-dir", "--is-inside-work-tree", "--show-toplevel"
        ], accepting: [0, 128], timeout: 5)

        // --show-toplevel intentionally fails in bare repositories and .git directories.
        // Accept a bare directory only after a separate successful, bare-safe query.
        if info.status != 0 {
            let error = info.failure("rev-parse")
            if error == .denied || error == .untrusted { throw error }
            if info.bytes.starts(with: "true\n".utf8) {
                let root = try await gitPath("--git-dir", at: path)
                let common = try await gitPath("--git-common-dir", at: path)
                guard contains(root, path) else { throw GitReadError.identityChanged }
                return try identifiedTree(root: root, gitDir: root, common: common, bare: true)
            }
            if info.bytes.isEmpty && !hasRepositoryMarker(at: path) { return nil }
            throw GitReadError.identityChanged
        }

        let lines = info.bytes.split(separator: 10, omittingEmptySubsequences: false)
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
        return try identifiedTree(root: root, gitDir: gitDir, common: commonDir)
    }

    func worktrees(_ tree: Worktree) async throws -> [TreeListing] {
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
        if patch.contains(0) { return .notice("差异包含二进制内容。") }
        if patch.isEmpty { return .notice("没有可显示的文本差异。") }
        return .text(String(decoding: patch, as: UTF8.self), truncated: result.truncated)
    }

    private func uncheckedHistory(_ tree: Worktree, from head: String?, skip: Int, limit: Int) async throws -> [Commit] {
        guard let head, limit > 0 else { return [] }
        let result = try await GitProcess.run(in: tree.root, tree: tree, [
            "log", "-z", "--format=%H%x00%P%x00%an%x00%ct%x00%s", "--topo-order", "--encoding=UTF-8",
            "--no-patch", "--no-color", "--no-show-signature", "--no-decorate", "--no-notes",
            "--no-ext-diff", "--no-textconv", "--skip=\(max(skip, 0))", "-n", String(limit), head, "--"
        ])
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

    private func verify(_ tree: Worktree) async throws {
        do {
            guard try await probe(tree.root) == tree else { throw GitReadError.identityChanged }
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
