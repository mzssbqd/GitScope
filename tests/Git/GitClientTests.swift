import Darwin
import Foundation
import XCTest

/// All setup and mutations run in a unique disposable directory. Fixture Git
/// may reach local paths only. There are no user remotes or global hooks.
final class GitClientTests: XCTestCase {
    private var root: URL!
    private var repo: URL!
    private let client = GitClient()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("GitScopeGit-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        repo = root.appendingPathComponent("仓库 with space", isDirectory: true)
        try git("init", "-q", "-b", "main", repo.path, at: root)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    @discardableResult
    private func git(_ arguments: String..., at path: URL? = nil, exit: Int32 = 0) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.environment = [
            "HOME": root.path, "TMPDIR": FileManager.default.temporaryDirectory.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_ALLOW_PROTOCOL": "file", "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C",
            "GIT_AUTHOR_NAME": "测试", "GIT_AUTHOR_EMAIL": "sample@gitscope.test",
            "GIT_COMMITTER_NAME": "测试", "GIT_COMMITTER_EMAIL": "sample@gitscope.test"
        ]
        process.arguments = ["-C", (path ?? repo).path, "-c", "core.hooksPath=/dev/null",
                             "-c", "core.fsmonitor=false", "--literal-pathspecs"] + arguments
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == exit else {
            throw NSError(domain: "GitFixture", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(arguments): \(output)"])
        }
        return output.trimmingCharacters(in: .newlines)
    }

    private func write(_ name: String, _ content: String, at path: URL? = nil) throws {
        try Data(content.utf8).write(to: (path ?? repo).appendingPathComponent(name))
    }

    private func firstCommit() throws {
        try write("file.txt", "one\ntwo\nthree\n")
        try git("add", "--", "file.txt")
        try git("commit", "-qm", "首个提交")
    }

    private func tree(_ directory: URL? = nil) async throws -> Worktree {
        let worktree = try await client.probe((directory ?? repo).path)
        return try XCTUnwrap(worktree)
    }

    private func text(_ change: GitDiff) throws -> String {
        guard case .text(let value, let truncated) = change else {
            XCTFail("Expected a text diff, got \(change)")
            return ""
        }
        XCTAssertFalse(truncated)
        return value
    }

    func testUnbornBareAndPlainDirectories() async throws {
        let plain = try await client.probe(root.path)
        XCTAssertNil(plain)
        let empty = try await tree()
        let unborn = try await client.snapshot(empty)
        XCTAssertEqual(unborn.branch, "main")
        XCTAssertNil(unborn.head)
        XCTAssertTrue(unborn.commits.isEmpty)
        XCTAssertEqual(unborn.upstream, .unborn)
        XCTAssertTrue(unborn.files.isEmpty)
        let bare = root.appendingPathComponent("本地.git")
        try git("init", "-q", "-b", "main", "--bare", bare.path, at: root)
        let remote = try await tree(bare)
        XCTAssertTrue(remote.isBare)
        let bareSnapshot = try await client.snapshot(remote)
        XCTAssertTrue(bareSnapshot.files.isEmpty)
        XCTAssertTrue(bareSnapshot.commits.isEmpty)
        let listing = try await client.worktrees(remote)
        XCTAssertTrue(try XCTUnwrap(listing.first).bare)
    }

    func testFileNamesPartialStageRenameAndUntrackedReplacement() async throws {
        try firstCommit()
        let special = "  中文\n换行\t 文件.txt"
        let literal = ":(glob)*"
        try write(special, "name\n")
        try write(literal, "literal\n")
        try write("-dash", "dash\n")
        try write("replace", "old\n")
        try git("add", "--all")
        try git("commit", "-qm", "add odd names")
        try write("file.txt", "staged\n")
        try git("add", "--", "file.txt")
        try write("file.txt", "working\n")
        try write(literal, "literal only\n")
        try write("-dash", "other file\n")
        let destination = "重命名\n目标"
        try git("mv", "--", special, destination)
        try git("rm", "--cached", "replace")
        try write("fresh\n未跟踪", "do not read\n")

        let worktree = try await tree()
        let state = try await client.snapshot(worktree)
        XCTAssertEqual(state.files.count, 6)
        XCTAssertEqual(state.staged, 3)
        XCTAssertEqual(state.unstaged, 3)
        XCTAssertEqual(state.untracked, 2)
        XCTAssertEqual(state.conflicts, 0)
        XCTAssertEqual(state.upstream, .none)
        let byPath = Dictionary(uniqueKeysWithValues: state.files.map { ($0.path, $0) })
        let partial = try XCTUnwrap(byPath["file.txt"])
        XCTAssertTrue(partial.staged && partial.unstaged)
        let staged = try text(await client.diff(worktree, file: partial, staged: true))
        let working = try text(await client.diff(worktree, file: partial, staged: false))
        XCTAssertTrue(staged.contains("+staged"))
        XCTAssertFalse(staged.contains("+working"))
        XCTAssertTrue(working.contains("-staged\n+working"))
        let replacement = try XCTUnwrap(byPath["replace"])
        XCTAssertTrue(replacement.untracked && replacement.staged)
        let deleted = try text(await client.diff(worktree, file: replacement, staged: true))
        XCTAssertTrue(deleted.contains("-old"))
        let renamed = try XCTUnwrap(byPath[destination])
        XCTAssertEqual(renamed.index, "R")
        XCTAssertEqual(renamed.originalPath, Data(special.utf8))
        let renameDiff = try text(await client.diff(worktree, file: renamed, staged: true))
        XCTAssertTrue(renameDiff.contains("rename from"))
        let glob = try XCTUnwrap(byPath[literal])
        let literalDiff = try text(await client.diff(worktree, file: glob, staged: false))
        XCTAssertTrue(literalDiff.contains("+literal only"))
        XCTAssertFalse(literalDiff.contains("other file"))
        let dash = try XCTUnwrap(byPath["-dash"])
        let dashDiff = try text(await client.diff(worktree, file: dash, staged: false))
        XCTAssertTrue(dashDiff.contains("+other file"))
        let new = try XCTUnwrap(byPath["fresh\n未跟踪"])
        guard case let .notice(message) = try await client.diff(worktree, file: new, staged: false) else {
            return XCTFail("Untracked content must not be read")
        }
        XCTAssertFalse(message.contains("do not read"))
    }

    func testMergeConflictAndTopologicalHistory() async throws {
        try firstCommit()
        let initial = try git("rev-parse", "HEAD")
        try git("switch", "-qc", "other")
        try write("file.txt", "theirs\n")
        try git("commit", "-qam", "their version")
        let side = try git("rev-parse", "HEAD")
        try git("switch", "-q", "main")
        try write("file.txt", "ours\n")
        try git("commit", "-qam", "our version")
        let main = try git("rev-parse", "HEAD")
        try git("merge", "--no-edit", "other", exit: 1)
        try write("a-untracked", "test\n")
        let worktree = try await tree()
        let conflicted = try await client.snapshot(worktree)
        XCTAssertEqual(conflicted.conflicts, 1)
        XCTAssertEqual(conflicted.files.count, 2)
        let conflict = try XCTUnwrap(conflicted.files.first)
        XCTAssertTrue(conflict.conflict)
        XCTAssertEqual(conflict.path, "file.txt")
        XCTAssertEqual(conflicted.staged, 0)
        XCTAssertEqual(conflicted.unstaged, 0)
        let combined = try text(await client.diff(worktree, file: conflict, staged: false))
        XCTAssertTrue(combined.contains("ours") && combined.contains("theirs"))
        try write("file.txt", "both\n")
        try git("add", "--", "file.txt")
        try git("commit", "-qm", "merge")
        let merged = try await client.snapshot(worktree)
        XCTAssertEqual(merged.conflicts, 0)
        XCTAssertEqual(merged.commits.count, 3)
        let latest = try XCTUnwrap(merged.commits.first)
        XCTAssertEqual(latest.hash, merged.head)
        XCTAssertEqual(latest.parents, [main, side])
        XCTAssertEqual(latest.author, "测试")
        XCTAssertEqual(latest.subject, "merge")
        let page = try await client.history(worktree, skip: 3, limit: 2)
        XCTAssertEqual(page.map(\.hash), [initial])
        let count = try await client.countSince(worktree, old: initial, new: latest.hash)
        XCTAssertEqual(count, 3)
        let nonAncestor = try await client.countSince(worktree, old: side, new: main)
        XCTAssertNil(nonAncestor)
        let rewind = try await client.countSince(worktree, old: latest.hash, new: initial)
        XCTAssertNil(rewind)
    }

    func testPaginationRemainsAtSnapshotHeadAfterNewCommits() async throws {
        let worktree = try await tree()
        let empty = try await client.history(worktree, from: nil, skip: 0, limit: 3)
        XCTAssertTrue(empty.isEmpty)
        try firstCommit()
        for index in 2...5 { try git("commit", "--allow-empty", "-qm", "commit \(index)") }
        let snapshot = try await client.snapshot(worktree)
        XCTAssertEqual(snapshot.commits.map(\.subject), ["commit 5", "commit 4", "commit 3"])
        try git("commit", "--allow-empty", "-qm", "commit 6")
        let secondPage = try await client.history(worktree, from: snapshot.head, skip: 3, limit: 3)
        XCTAssertEqual(secondPage.map(\.subject), ["commit 2", "首个提交"])
        let latest = try await client.history(worktree, skip: 0, limit: 1)
        XCTAssertEqual(latest.first?.subject, "commit 6")
        for invalid in ["--all", "HEAD", "abcd", "main..other"] {
            do {
                _ = try await client.history(worktree, from: invalid, skip: 0, limit: 2)
                XCTFail("Only full object IDs may serve as the pagination cursor")
            } catch GitReadError.malformed("log") {}
        }
        try FileManager.default.moveItem(at: repo.appendingPathComponent(".git"),
                                         to: root.appendingPathComponent("old-metadata"))
        try git("init", "-qb", "main", repo.path, at: root)
        do {
            _ = try await client.history(worktree, from: snapshot.head, skip: 3, limit: 3)
            XCTFail("A replaced repository must invalidate pagination")
        } catch GitReadError.identityChanged {}
    }

    func testLocalBareUpstreamAndDetachedHead() async throws {
        try firstCommit()
        try git("switch", "-qc", "server")
        try git("commit", "--allow-empty", "-qm", "server-only")
        let serverHash = try git("rev-parse", "HEAD")
        let bare = root.appendingPathComponent("remote.git")
        try git("clone", "-q", "--bare", "--no-local", repo.path, bare.path, at: root)
        try git("switch", "-q", "main")
        try git("remote", "add", "origin", bare.path)
        try git("fetch", "-q", "origin")
        try git("branch", "--set-upstream-to=origin/main", "main")
        let worktree = try await tree()
        let remote = try await tree(bare)
        let bareState = try await client.snapshot(remote)
        XCTAssertEqual(bareState.commits.first?.hash, serverHash)
        var state = try await client.snapshot(worktree)
        XCTAssertEqual(state.upstream, .tracking(name: "origin/main", ahead: 0, behind: 0))
        try git("branch", "--set-upstream-to=origin/server", "main")
        state = try await client.snapshot(worktree)
        XCTAssertEqual(state.upstream, .tracking(name: "origin/server", ahead: 0, behind: 1))
        try git("commit", "--allow-empty", "-qm", "local-only")
        state = try await client.snapshot(worktree)
        XCTAssertEqual(state.upstream, .tracking(name: "origin/server", ahead: 1, behind: 1))
        try git("branch", "--set-upstream-to=origin/main", "main")
        state = try await client.snapshot(worktree)
        XCTAssertEqual(state.upstream, .tracking(name: "origin/main", ahead: 1, behind: 0))
        try git("update-ref", "-d", "refs/remotes/origin/main")
        state = try await client.snapshot(worktree)
        XCTAssertEqual(state.upstream, .gone("origin/main"))
        try git("switch", "--detach", "-q")
        state = try await client.snapshot(worktree)
        XCTAssertEqual(state.upstream, .detached)
        XCTAssertNil(state.branch)
        XCTAssertEqual(state.head, try git("rev-parse", "HEAD"))
    }

    func testLinkedLockedPrunableAndMovedWorkingTree() async throws {
        try firstCommit()
        let linked = root.appendingPathComponent("工作树\nwith newline")
        let obsolete = root.appendingPathComponent("removed")
        try git("worktree", "add", "-qb", "focus", linked.path)
        try git("worktree", "lock", "--reason", "测试", linked.path)
        try git("worktree", "add", "-q", "--detach", obsolete.path)
        try FileManager.default.removeItem(at: obsolete)
        try git("commit", "--allow-empty", "-qm", "linked commit", at: linked)
        try write("only linked", "new", at: linked)
        let mainTree = try await tree()
        let linkedTree = try await tree(linked)
        XCTAssertTrue(linkedTree.isLinked)
        XCTAssertNotEqual(mainTree.id, linkedTree.id)
        XCTAssertEqual(mainTree.commonDir, linkedTree.commonDir)
        let listing = try await client.worktrees(mainTree)
        XCTAssertEqual(listing.count, 3)
        XCTAssertTrue(listing.contains { $0.locked && $0.branch == "focus" })
        XCTAssertTrue(listing.contains { $0.prunable && $0.path.hasSuffix("/removed") })
        let main = try await client.snapshot(mainTree)
        let other = try await client.snapshot(linkedTree)
        XCTAssertEqual(main.branch, "main")
        XCTAssertEqual(other.branch, "focus")
        XCTAssertNotEqual(main.head, other.head)
        XCTAssertTrue(main.files.isEmpty)
        XCTAssertEqual(other.untracked, 1)
        let subdir = linked.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: false)
        let nested = try await tree(subdir)
        XCTAssertEqual(nested, linkedTree)
        try FileManager.default.moveItem(at: linked, to: root.appendingPathComponent("moved"))
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: false)
        do {
            _ = try await client.snapshot(linkedTree)
            XCTFail("A moved linked worktree must not fall back to another repository")
        } catch GitReadError.identityChanged {}
    }

    func testDeletedDotGitNeverFallsBackToParent() async throws {
        try firstCommit()
        let child = repo.appendingPathComponent("nested")
        try git("init", "-qb", "child", child.path)
        let existing = try await tree(child)
        try FileManager.default.moveItem(at: child.appendingPathComponent(".git"),
                                         to: root.appendingPathComponent("saved-child-metadata"))
        let owner = try await tree(child)
        XCTAssertNotEqual(owner, existing)
        do {
            _ = try await client.snapshot(existing)
            XCTFail("The parent repository should never be displayed as the deleted child")
        } catch GitReadError.identityChanged {}
    }

    func testGitDirectoryReplacementInvalidatesOldBinding() async throws {
        let previous = try await tree()
        try firstCommit()
        let afterCommit = try await tree()
        XCTAssertEqual(previous, afterCommit)
        XCTAssertNotNil(previous.repositoryIdentity)
        try FileManager.default.moveItem(at: repo.appendingPathComponent(".git"),
                                         to: root.appendingPathComponent("old-metadata"))
        try git("init", "-qb", "main", repo.path, at: root)
        let replacement = try await tree()
        XCTAssertEqual(previous.gitDir, replacement.gitDir)
        XCTAssertNotEqual(previous.id, replacement.id)
        do {
            _ = try await client.snapshot(previous)
            XCTFail("Re-initializing .git at a bound path must force re-selection")
        } catch GitReadError.identityChanged {}
    }
}

extension GitClientTests {
    private func contents(_ directory: URL) throws -> [String: Data] {
        let urls = try XCTUnwrap(FileManager.default.enumerator(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey]))
        var result: [String: Data] = [:]
        for case let url as URL in urls {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                result[url.path] = try Data(contentsOf: url)
            }
        }
        return result
    }

    func testReadOnlyStatusAndDiffDisableExternalPrograms() async throws {
        try firstCommit()
        try write("file.txt", "index\n")
        try git("add", "--", "file.txt")
        try write("file.txt", "working tree\n")
        try write(".gitattributes", "file.txt diff=fixture\n")
        let marker = root.appendingPathComponent("external-command-ran")
        let executable = root.appendingPathComponent("fixture-hook")
        try write("fixture-hook", "#!/bin/sh\n/usr/bin/touch \"\(marker.path)\"\nexit 1\n", at: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        for key in ["diff.external", "diff.fixture.command", "diff.fixture.textconv", "core.fsmonitor", "gpg.program"] {
            try git("config", key, executable.path)
        }
        try git("config", "log.showSignature", "true")
        let before = try contents(repo)
        XCTAssertTrue(before.keys.contains { $0.hasSuffix("/.git/config") })
        XCTAssertTrue(before.keys.contains { $0.hasSuffix("/.git/index") })
        XCTAssertTrue(before.keys.contains { $0.hasSuffix("/.git/refs/heads/main") })
        let worktree = try await tree()
        let state = try await client.snapshot(worktree)
        let file = try XCTUnwrap(state.files.first { $0.path == "file.txt" })
        let staged = try text(await client.diff(worktree, file: file, staged: true))
        XCTAssertTrue(staged.contains("+index"))
        let working = try text(await client.diff(worktree, file: file, staged: false))
        XCTAssertTrue(working.contains("+working tree"))
        _ = try await client.history(worktree, skip: 0, limit: 8)
        _ = try await client.worktrees(worktree)
        XCTAssertEqual(try contents(repo), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        let include = root.appendingPathComponent("conditional-filter")
        try git("config", "--file", include.path, "filter.guarded.clean", executable.path)
        try git("config", "include.path", include.path)
        try write(".gitattributes", "file.txt filter=guarded\n")
        let protected = try contents(repo)
        do {
            _ = try await client.snapshot(worktree)
            XCTFail("An included filter must prevent status")
        } catch GitReadError.externalFilter {}
        do {
            _ = try await client.diff(worktree, file: file, staged: false)
            XCTFail("An included filter must prevent diff")
        } catch GitReadError.externalFilter {}
        XCTAssertEqual(try contents(repo), protected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testInitializedSubmoduleDirtyStatusAndFilterProtection() async throws {
        try firstCommit()
        let module = root.appendingPathComponent("source")
        try git("init", "-qb", "main", module.path, at: root)
        try write("subfile", "base", at: module)
        try git("add", "subfile", at: module)
        try git("commit", "-qm", "initial module", at: module)
        try git("submodule", "add", "-q", module.path, "child")
        try git("commit", "-qm", "add module")
        let worktree = try await tree()
        let subdirectory = repo.appendingPathComponent("child")
        try write("subfile", "modified", at: subdirectory)
        try write("extra", "untracked", at: subdirectory)
        let state = try await client.snapshot(worktree)
        XCTAssertEqual(state.files.count, 1)
        let child = try XCTUnwrap(state.files.first)
        XCTAssertEqual(child.path, "child")
        XCTAssertEqual(child.submodule, "S.MU")
        XCTAssertTrue(child.unstaged)
        let patch = try text(await client.diff(worktree, file: child, staged: false))
        XCTAssertTrue(patch.contains("dirty"))
        try git("config", "filter.denied.process", "/usr/bin/false", at: subdirectory)
        do {
            _ = try await client.snapshot(worktree)
            XCTFail("Do not recurse into an unverified Git submodule")
        } catch GitReadError.externalFilter {}
    }

    func testBinaryLargeDiffAndStash() async throws {
        try firstCommit()
        try write("file.txt", "pending\n")
        try git("stash", "push", "-q")
        try Data([0, 7, 1, 2, 3]).write(to: repo.appendingPathComponent("binary.bin"))
        try write("large.txt", String(repeating: "0123456789abcdef\n", count: 90_000))
        try git("add", "--", "large.txt", "binary.bin")
        let worktree = try await tree()
        let state = try await client.snapshot(worktree)
        XCTAssertEqual(state.stash, 1)
        let binary = try XCTUnwrap(state.files.first { $0.path == "binary.bin" })
        guard case .notice(let explanation) = try await client.diff(worktree, file: binary, staged: true) else {
            return XCTFail("Binary blobs should not be rendered as text")
        }
        XCTAssertTrue(explanation.contains("二进制"))
        let large = try XCTUnwrap(state.files.first { $0.path == "large.txt" })
        guard case .text(let patch, let truncated) = try await client.diff(worktree, file: large, staged: true) else {
            return XCTFail("Large text diff should show its first page")
        }
        XCTAssertTrue(truncated)
        XCTAssertLessThanOrEqual(patch.utf8.count, 512 * 1024)
        XCTAssertTrue(patch.contains("+0123456789abcdef"))
    }

    func testBoundedDiagnosticsAndOutputLimit() async throws {
        let missing = (0..<1500).map { "absent-\($0)-" + String(repeating: "a", count: 48) }
        let output = try await GitProcess.run(in: repo.path,
            ["ls-files", "--error-unmatch", "--"] + missing, accepting: [1])
        XCTAssertEqual(output.diagnostics.count, 16 * 1024)
        do {
            _ = try await GitProcess.run(in: repo.path, ["status", "--porcelain=v2", "--branch", "-z"], limit: 8)
            XCTFail("Status must never silently truncate")
        } catch GitReadError.outputLimit("status") {}
    }

    func testBlockedProcessTimeoutAndCancellation() async throws {
        // Git waits for a FIFO writer without executing any test helper or shell.
        let fifo = root.appendingPathComponent("blocked-read").path
        guard mkfifo(fifo, 0o600) == 0 else { throw POSIXError(.EIO) }
        let path = repo.path
        let args = ["config", "--file", fifo, "--get", "core.test"]
        do {
            _ = try await GitProcess.run(in: path, args, timeout: 0.15)
            XCTFail("Expected a timeout")
        } catch GitReadError.timeout("config") {}
        let previous = GitClient.commandCount
        let blocked = Task { try await GitProcess.run(in: path, args, timeout: 5) }
        let start = DispatchTime.now().uptimeNanoseconds
        while GitClient.commandCount == previous && DispatchTime.now().uptimeNanoseconds - start < 1_000_000_000 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        blocked.cancel()
        do {
            _ = try await blocked.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - start, 2_000_000_000)
        let state = try await client.snapshot(tree())
        XCTAssertEqual(state.upstream, .unborn)
    }
}

extension GitClientTests {
    func testSHA256RepositoryAndSubdirectoryAliases() async throws {
        let sha = root.appendingPathComponent("sha256\n仓库")
        try git("init", "-qb", "main", "--object-format=sha256", sha.path, at: root)
        try git("commit", "-q", "--allow-empty", "--allow-empty-message", "-m", "", at: sha)
        let link = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sha)
        let treeAtLink = try await tree(link)
        let direct = try await tree(sha)
        XCTAssertEqual(treeAtLink, direct)
        let snapshot = try await client.snapshot(direct)
        XCTAssertEqual(snapshot.head?.count, 64)
        XCTAssertEqual(snapshot.commits.first?.subject, "")
        XCTAssertEqual(snapshot.commits.first?.hash, snapshot.head)
        let listing = try await client.worktrees(direct)
        XCTAssertEqual(listing.first?.head, snapshot.head)
    }
}

final class GitParserTests: XCTestCase {
    private let objectID = String(repeating: "1", count: 40)
    private var header: Data { Data("# branch.oid \(objectID)\0# branch.head default\0".utf8) }

    func testByteExactIdentityAndUncertainCounts() throws {
        var data = header
        data.append(contentsOf: "# branch.upstream local/main\0# branch.ab +? -?\0# future.field value\0".utf8)
        for byte: UInt8 in [0xFE, 0xFF] {
            data.append(contentsOf: "? prefix".utf8)
            data.append(contentsOf: [byte, 0])
        }
        let result = try GitParser.status(data)
        XCTAssertEqual(result.upstream, .unknown)
        XCTAssertEqual(result.files.count, 2)
        XCTAssertNotEqual(result.files[0].id, result.files[1].id)
        XCTAssertEqual(result.files[0].rawPath.last, 0xFE)
    }

    func testRejectsTruncatedAndMalformedResponses() {
        XCTAssertThrowsError(try GitParser.status(Data()))
        XCTAssertThrowsError(try GitParser.status(header + Data("? incomplete".utf8)))
        XCTAssertThrowsError(try GitParser.status(header + Data("2 R. N... 100644 100644 100644 \(objectID) \(objectID) R100 new\0".utf8)))
        XCTAssertThrowsError(try GitParser.status(header + Data("1 Z. N... 100644 100644 100644 \(objectID) \(objectID) bad\0".utf8)))
        XCTAssertThrowsError(try GitParser.history(Data("\(objectID)\0\0Alice\0".utf8)))
        XCTAssertThrowsError(try GitParser.worktrees(Data("worktree /placeholder\0HEAD \(objectID)\0".utf8)))
    }
}
