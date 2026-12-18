import XCTest

final class LibraryTests: XCTestCase {
    private let tree = Worktree(root: "/a/app", gitDir: "/a/app/.git", commonDir: "/a/app/.git")
    private let a = LocalSession(key: SessionKey(profile: "test", id: "one"), cwd: "/a", name: "私有会话名", attachments: [])
    private let b = LocalSession(key: SessionKey(profile: "test", id: "two"), cwd: "/a", name: "私有会话名", attachments: [])

    private func freshStore() -> LocalStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }
        return LocalStore(directory: directory)
    }

    func testPersistentSessionChoicesAreIndependentAndPrivate() throws {
        let store = freshStore()
        var library = try store.load()
        let other = Worktree(root: "/a/lib", gitDir: "/a/lib/.git", commonDir: "/a/lib/.git")
        library.bind(a, to: [tree])
        library.bind(b, to: [other, tree])
        library.pinned = other
        library.setProject(ProjectGroup(directory: "/a", trees: [tree, other], nested: false))
        library.allowedRoots = ["/a"]
        library.excludedNames = ["private"]
        let snapshot = GitSnapshot(tree: tree, branch: "main", head: "abc", upstream: .none,
                                   files: [FileChange(rawPath: Data("private-file".utf8), index: "M", working: ".")],
                                   stash: 0, commits: [])
        library.record(snapshot, session: a, selection: [tree])
        XCTAssertNil(library.visit(for: b.key))
        XCTAssertEqual(library.visit(for: a.key)?.heads, [HeadReference(snapshot)])
        store.save(library) { XCTFail($0) }
        store.flush()
        let loaded = try LocalStore(directory: store.file.deletingLastPathComponent()).load()
        XCTAssertEqual(loaded, library)
        XCTAssertEqual(loaded.binding(for: a.key)?.trees, [tree])
        XCTAssertEqual(loaded.binding(for: b.key)?.trees, [other, tree])
        XCTAssertNil(loaded.binding(for: SessionKey(profile: "other", id: a.key.id)))
        let text = try String(contentsOf: store.file, encoding: .utf8)
        XCTAssertFalse(text.contains("私有会话名"))
        XCTAssertFalse(text.contains("private-file"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? Int, 0o600)
        library.clearBinding(a.key)
        XCTAssertNil(library.visit(for: a.key))
        XCTAssertNotNil(library.binding(for: b.key))
    }

    func testFutureAndDamagedDataAreNotOverwritten() throws {
        for text in ["{", "{\"version\":2}"] {
            let store = freshStore()
            try FileManager.default.createDirectory(at: store.file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: store.file)
            XCTAssertThrowsError(try store.load())
            store.save(Library()) { XCTFail($0) }
            store.flush()
            XCTAssertEqual(try Data(contentsOf: store.file), Data(text.utf8))
        }
    }

    func testSequentialWritesPreserveLastEditAndRespectPathComponents() throws {
        let store = freshStore()
        var library = try store.load()
        library.allowedRoots = ["/a/app2"]
        XCTAssertFalse(library.allows(tree))
        for i in 1...60 {
            library.excludedNames = ["ignored-\(i)"]
            store.save(library) { XCTFail($0) }
        }
        store.flush()
        XCTAssertEqual(try store.load(), library)
    }

    func testCountsSpecificToPathsAndConflict() {
        let sample = GitSnapshot(tree: tree, branch: "main", head: nil, upstream: .unborn, files: [
            FileChange(rawPath: Data([0]), index: "M", working: "M"),
            FileChange(rawPath: Data([1]), index: "D", working: ".", alsoUntracked: true),
            FileChange(rawPath: Data([2]), index: "U", working: "U"),
            FileChange(rawPath: Data([3]), index: "?", working: "?")
        ], stash: 0, commits: [])
        XCTAssertEqual([sample.files.count, sample.staged, sample.unstaged, sample.conflicts, sample.untracked], [4,2,1,1,2])
    }
}
