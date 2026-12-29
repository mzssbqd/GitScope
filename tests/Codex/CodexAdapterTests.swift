import Darwin
import Foundation
import SQLite3
import XCTest

/// These stores contain only synthetic routes and metadata. There is deliberately no title column.
private final class FixtureStore {
    let url: URL
    private var connection: OpaquePointer?

    init(_ url: URL) throws {
        self.url = url
        guard sqlite3_open(url.path, &connection) == SQLITE_OK else { throw CodexReadError.unavailable }
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "FixtureStore", code: Int(sqlite3_errcode(connection)),
                          userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(connection))])
        }
    }

    func close() {
        sqlite3_close(connection)
        connection = nil
    }

    deinit { close() }
}

final class CodexAdapterTests: XCTestCase {
    private let owner = "electron-owner-atoms:" + String(repeating: "a", count: 64)
    private let first = "018f1111-2222-7333-a444-555555555555"
    private let second = "018f1111-2222-7333-b444-666666666666"
    private var home: URL!
    private var global: FixtureStore!
    private var threads: FixtureStore!
    private var adapter: CodexAdapter!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        global = try FixtureStore(home.appendingPathComponent(".codex-global-state.sqlite"))
        threads = try FixtureStore(home.appendingPathComponent("state_5.sqlite"))
        try global.execute("""
            CREATE TABLE settings(scope TEXT, key TEXT, value TEXT);
            INSERT INTO settings VALUES('\(owner)', 'desktop-last-route-v1', '"/local/\(first)"');
            INSERT INTO settings VALUES('other', 'desktop-last-route-v1', '"/local/\(second)"');
            """)
        try createThreads(in: threads)
        adapter = CodexAdapter(home: home)
    }

    private func createThreads(in store: FixtureStore) throws {
        try store.execute("""
            CREATE TABLE threads(id TEXT PRIMARY KEY, cwd TEXT, name TEXT, archived INTEGER);
            CREATE TABLE thread_attachments(thread_id TEXT, attachment_type TEXT, payload TEXT);
            INSERT INTO threads VALUES('\(first)', '/project', '测试项目', 0);
            INSERT INTO threads VALUES('\(second)', '/project', '独立工作树', 0);
            INSERT INTO thread_attachments VALUES('\(first)', 'other', 'malformed');
            INSERT INTO thread_attachments VALUES('\(second)', 'worktree', '{"root":"/checked","workspaceRoot":"/project"}');
            """)
    }

    override func tearDown() async throws {
        await adapter?.close()
        global?.close()
        threads?.close()
        if let home { try FileManager.default.removeItem(at: home) }
    }

    private func setRoute(_ route: String) throws {
        try global.execute("UPDATE settings SET value='\(route)' WHERE scope='\(owner)' AND key='desktop-last-route-v1'")
    }

    private func local(force: Bool = false) async throws -> LocalSession {
        let signal = try await adapter.read(force: force)
        guard case .local(let session) = signal else {
            XCTFail("期望获得本地会话，收到 \(signal)")
            throw CodexReadError.invalid
        }
        return session
    }

    private func expectError(_ expected: CodexReadError) async {
        do {
            _ = try await adapter.read(force: false)
            XCTFail("读取应失败")
        } catch {
            XCTAssertEqual(error as? CodexReadError, expected)
        }
    }

    private func expectUncertain() async throws {
        guard case .uncertain = try await adapter.read(force: false) else { return XCTFail("不应自动选定会话") }
    }

    func testReadOnlySessionOwnerAndStableProfile() async throws {
        let initialGlobal = try Data(contentsOf: global.url)
        let initialThreads = try Data(contentsOf: threads.url)
        let session = try await local()
        XCTAssertEqual(session.key.id, first)
        XCTAssertEqual(session.cwd, "/project")
        XCTAssertEqual(session.name, "测试项目")
        XCTAssertEqual(session.attachments, [])
        XCTAssertEqual(session.key.profile.count, 64)
        XCTAssertFalse(session.key.profile.contains(owner))
        await adapter.close()
        let reopened = try await local(force: true)
        XCTAssertEqual(reopened, session)
        XCTAssertEqual(try Data(contentsOf: global.url), initialGlobal)
        XCTAssertEqual(try Data(contentsOf: threads.url), initialThreads)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path).count, 2)
        try global.execute("UPDATE settings SET scope=replace(scope,'aaaa','bbbb') WHERE scope='\(owner)'")
        let newOwner = try await local()
        XCTAssertNotEqual(newOwner.key.profile, session.key.profile)
    }

    func testParentAliasWorksButDatabaseSymlinkIsRefused() async throws {
        let alias = home.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: home)
        defer { try? FileManager.default.removeItem(at: alias) }
        adapter = CodexAdapter(home: alias)
        let fromAlias = try await local()
        XCTAssertEqual(fromAlias.key.id, first)
        await adapter.close()
        global.close()
        let file = global.url
        let moved = home.appendingPathComponent("moved.sqlite")
        try FileManager.default.moveItem(at: file, to: moved)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: moved)
        await expectError(.access)
    }

    func testAlternatingRoutesAndSameSessionHandoff() async throws {
        for n in 0..<12 {
            let id = n.isMultiple(of: 2) ? first : second
            try setRoute("\"/local/\(id)\"")
            let session = try await local()
            XCTAssertEqual(session.key.id, id)
            XCTAssertEqual(session.attachments, id == first ? [] : [TreeAttachment(root: "/checked", workspaceRoot: "/project")])
            try threads.execute("UPDATE threads SET name='后台输出' WHERE id!='\(id)'")
            let afterBackground = try await local()
            XCTAssertEqual(afterBackground.key.id, id)
        }
        try threads.execute("""
            UPDATE threads SET cwd='/移交' WHERE id='\(second)';
            UPDATE thread_attachments SET payload='{"root":"/移交"}' WHERE thread_id='\(second)';
            """)
        let moved = try await local()
        XCTAssertEqual(moved.cwd, "/移交")
        XCTAssertEqual(moved.attachments, [TreeAttachment(root: "/移交", workspaceRoot: nil)])
        try threads.execute("DELETE FROM thread_attachments")
        let detached = try await local()
        XCTAssertTrue(detached.attachments.isEmpty)
    }

    func testRouteGrammarExcludesUnverifiedHostsAndIDs() async throws {
        for value in ["{}", "[]", "42", "/local/\(first)", "\"/local/\(first)?a=1\"",
                      "\"/local/../\(first)\"", "\"/local/\(first)/extra\"", "\"/local/\(first.uppercased())\"",
                      "\"/local/abc\"", "\"other\"", "\"/local/018f1111-2222-7333-a444-777777777777\""] {
            try setRoute(value)
            try await expectUncertain()
        }
        for page in ["/", "/settings", "/settings/app", "/chat/1234", "/remote/\(first)"] {
            try setRoute("\"\(page)\"")
            guard case .inactive = try await adapter.read(force: false) else { return XCTFail("应退出当前会话") }
        }
        try setRoute("\"/local/\(first)\"")
        try threads.execute("UPDATE threads SET archived=1 WHERE id='\(first)'")
        try await expectUncertain()
    }

    func testRecentsFollowsLocalRouteAcrossSidebarSwitches() async throws {
        let row = #"{"sidebarThreadLocationId":"chats"}"#
        let initial = try await local()
        try setRoute(#"{"route":"/local/\#(second)","row":\#(row)}"#)
        let recent = try await local()
        XCTAssertEqual(recent.key.id, second)
        XCTAssertEqual(recent.attachments, [TreeAttachment(root: "/checked", workspaceRoot: "/project")])
        try setRoute(#"{"row":\#(row),"route":"/local/\#(first)"}"#)
        let returned = try await local()
        XCTAssertEqual(returned, initial)

        try setRoute(#"{"route":"/remote/\#(first)","row":\#(row)}"#)
        guard case .inactive = try await adapter.read(force: false) else { return XCTFail("排除远程会话") }
        for invalid in [
            #"{"route":"/local/\#(first)","row":{"sidebarThreadLocationId":"chats:other"}}"#,
            #"{"route":"/local/\#(first)","row":{"sidebarThreadLocationId":"chats","host":"remote"}}"#,
            #"{"route":"/local/\#(first)","route":"/local/\#(second)","row":\#(row)}"#
        ] {
            try setRoute(invalid)
            try await expectUncertain()
        }
    }

    func testProjectSidebarFollowsTheThreadWithinTheSameProject() async throws {
        let project = "79fa8071-8c75-4ab5-9aea-5c96090a11bf"
        let row = #"{"sidebarThreadLocationId":"unified-project:\#(project)"}"#
        try setRoute(#"{"route":"/local/\#(first)","row":\#(row)}"#)
        let main = try await local()
        XCTAssertEqual(main.key.id, first)
        XCTAssertTrue(main.attachments.isEmpty)

        try setRoute(#"{"row":\#(row),"route":"/local/\#(second)"}"#)
        let linked = try await local()
        XCTAssertEqual(linked.key.id, second)
        XCTAssertEqual(linked.attachments, [TreeAttachment(root: "/checked", workspaceRoot: "/project")])

        try setRoute(#"{"route":"/remote/\#(first)","row":\#(row)}"#)
        guard case .inactive = try await adapter.read(force: false) else { return XCTFail("排除远程会话") }
    }

    func testProjectSidebarRejectsMalformedOrAmbiguousLocations() async throws {
        for location in ["unified-project", "unified-project:", "unified-project:other",
                         "unified-project:\(first.uppercased())", "unified-project:\(first):\(second)",
                         "unified-project:\(first):", "other:\(first)"] {
            try setRoute(#"{"route":"/local/\#(first)","row":{"sidebarThreadLocationId":"\#(location)"}}"#)
            try await expectUncertain()
        }
        let field = #""sidebarThreadLocationId":"unified-project:\#(second)""#
        for row in [#"{\#(field),"host":"remote"}"#, #"{\#(field),\#(field)}"#] {
            try setRoute(#"{"route":"/local/\#(first)","row":\#(row)}"#)
            try await expectUncertain()
        }
    }

    func testCustomSidebarRouteUsesOnlyRouteAndRejectsAmbiguousEnvelopes() async throws {
        let location = "custom:\(second):018f1111-2222-7333-b444-888888888888"
        let row = #"{"sidebarThreadLocationId":"\#(location)"}"#
        try setRoute(#"{"route":"/local/\#(first)","row":\#(row)}"#)
        let selected = try await local()
        XCTAssertEqual(selected.key.id, first)
        try setRoute(#"{"row":\#(row),"route":"/local/\#(second)"}"#)
        let changed = try await local()
        XCTAssertEqual(changed.key.id, second)
        for invalid in [
            #"{"route":"/local/\#(first)","row":\#(row),"host":"remote"}"#,
            #"{"route":"/local/\#(first)","route":"/local/\#(second)","row":\#(row)}"#,
            #"{"route":"/local/\#(first)","row":{"sidebarThreadLocationId":"remote:\#(second):\#(first)"}}"#,
            #"{"route":"/local/\#(first)","row":{"sidebarThreadLocationId":"\#(location)","host":"remote"}}"#,
            #"{"route":"/local/\#(first)","row":{"sidebarThreadLocationId":"custom:a:b"}}"#,
            #"{"route":"/local/\#(first)","row":null}"#,
            #"{"route":"/local/\#(first)"}"#
        ] {
            try setRoute(invalid)
            try await expectUncertain()
        }
        try setRoute(#"{"route":"/remote/\#(first)","row":\#(row)}"#)
        guard case .inactive = try await adapter.read(force: false) else { return XCTFail("排除远程会话") }
    }

    func testAmbiguousOwnerAndDuplicateRouteAreRejected() async throws {
        let other = "electron-owner-atoms:" + String(repeating: "b", count: 64)
        try global.execute("INSERT INTO settings VALUES('\(other)','unrelated','null')")
        try await expectUncertain()
        try global.execute("DELETE FROM settings WHERE scope='\(other)'; INSERT INTO settings SELECT * FROM settings")
        try await expectUncertain()
        try global.execute("DELETE FROM settings; INSERT INTO settings VALUES('electron-owner-atoms:abc','desktop-last-route-v1','null')")
        try await expectUncertain()
    }

    func testMalformedWorktreeAttachmentsCannotFallBackToCwd() async throws {
        try setRoute("\"/local/\(second)\"")
        for payload in ["{}", "invalid", #"{"root":false}"#, #"{"root":"relative"}"#,
                        #"{"root":"/ok","workspaceRoot":"host:path"}"#, #"{"root":"//example/remote"}"#] {
            try threads.execute("UPDATE thread_attachments SET payload='\(payload)' WHERE thread_id='\(second)'")
            await expectError(.invalid)
        }
        try threads.execute("UPDATE thread_attachments SET payload='{\"root\":\"/ok\"}' WHERE thread_id='\(second)'")
        try threads.execute("UPDATE threads SET cwd='non-local' WHERE id='\(second)'")
        await expectError(.invalid)
    }

    func testSchemaAndVersionChangesDoNotReturnCachedSelection() async throws {
        _ = try await local()
        let extra = try FixtureStore(home.appendingPathComponent("state_6.sqlite"))
        try createThreads(in: extra)
        await expectError(.multiple)
        try extra.execute("UPDATE threads SET cwd='/replacement'")
        extra.close()
        threads.close()
        XCTAssertEqual(rename(extra.url.path, threads.url.path), 0)
        let replacement = try await local()
        XCTAssertEqual(replacement.cwd, "/replacement")
        threads = try FixtureStore(home.appendingPathComponent("state_5.sqlite"))
        try threads.execute("ALTER TABLE threads DROP COLUMN name")
        await expectError(.incompatible)
        try threads.execute("ALTER TABLE threads ADD COLUMN name TEXT")
        let repaired = try await local()
        XCTAssertNil(repaired.name)
    }

    func testAtomicReplacementWhileOldConnectionIsCached() async throws {
        let original = try await local()
        let newStore = try FixtureStore(home.appendingPathComponent("next.sqlite"))
        try createThreads(in: newStore)
        try newStore.execute("UPDATE threads SET cwd='/replaced'")
        newStore.close()
        threads.close()
        XCTAssertEqual(rename(newStore.url.path, threads.url.path), 0)
        let replacement = try await local()
        XCTAssertEqual(replacement.key, original.key)
        XCTAssertEqual(replacement.cwd, "/replaced")
    }

    func testBusyRetryPermissionDenialAndDatabaseRecovery() async throws {
        _ = try await local()
        try threads.execute("BEGIN EXCLUSIVE")
        let start = ProcessInfo.processInfo.systemUptime
        await expectError(.busy)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1.0)
        try threads.execute("ROLLBACK")
        _ = try await local()
        XCTAssertEqual(chmod(threads.url.path, 0o000), 0)
        await expectError(.access)
        XCTAssertEqual(chmod(threads.url.path, 0o600), 0)
        _ = try await local()
        await adapter.close()
        threads.close()
        try FileManager.default.removeItem(at: threads.url)
        await expectError(.missing)
    }

    func testLiveWALRefreshAndClosedWALNeverCreatesSidecars() async throws {
        try threads.execute("PRAGMA journal_mode=WAL; UPDATE threads SET cwd='/wal'")
        let initial = try await local()
        XCTAssertEqual(initial.cwd, "/wal")
        try threads.execute("UPDATE threads SET cwd='/new'")
        let changed = try await local()
        XCTAssertEqual(changed.cwd, "/new")
        await adapter.close()
        try threads.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        threads.close()
        // Apple SQLite can retain a zero-length WAL after the last writer closes.
        // Explicitly model an inactive fixture with neither companion file present.
        for suffix in ["-wal", "-shm"] {
            let path = threads.url.path + suffix
            if FileManager.default.fileExists(atPath: path) {
                try FileManager.default.removeItem(atPath: path)
            }
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: home.path).sorted()
        XCTAssertFalse(names.contains("state_5.sqlite-shm"))
        await expectError(.busy)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path).sorted(), names)
    }

    func testTitleVerificationConflictsSameNameAndClientExit() async throws {
        let exact = WindowEvidence(running: true, frontmost: true, count: 1, title: "测试项目", trusted: true)
        let matched = try await adapter.read(force: false, window: exact, verifyTitle: true)
        XCTAssertTrue(matched.verified)
        try threads.execute("UPDATE threads SET name='测试项目' WHERE id='\(second)'")
        let duplicate = try await adapter.read(force: false, window: exact, verifyTitle: true)
        guard case .uncertain = duplicate.signal else { return XCTFail("同名会话不可自动确认") }
        try threads.execute("UPDATE threads SET name='新会话' WHERE id='\(second)'")
        for window in [
            WindowEvidence(running: true, frontmost: true, count: 1, title: "另一个项目", trusted: true),
            WindowEvidence(running: true, frontmost: true, count: 2, title: "测试项目", trusted: true),
            WindowEvidence(running: true, frontmost: true, count: 2),
            WindowEvidence(running: true, frontmost: true, count: 1, trusted: true),
            WindowEvidence(running: true, frontmost: true, title: "测试项目", trusted: true)
        ] {
            let status = try await adapter.read(force: false, window: window, verifyTitle: true)
            guard case .uncertain = status.signal else { return XCTFail("不可确认的窗口应提示用户") }
            XCTAssertFalse(status.verified)
        }
        for window in [WindowEvidence(running: true, frontmost: true, count: 1),
                       WindowEvidence(running: true, frontmost: false, count: 2, trusted: true)] {
            let status = try await adapter.read(force: true, window: window, verifyTitle: true)
            guard case .local = status.signal else { return XCTFail("应提供最近会话信号") }
            XCTAssertFalse(status.verified)
        }
        let exited = try await adapter.read(force: true, window: .init(running: false, frontmost: false), verifyTitle: true)
        guard case .inactive = exited.signal else { return XCTFail("客户端退出后不可跟随") }
        let reopened = try await adapter.read(force: false, window: exact, verifyTitle: true)
        XCTAssertTrue(reopened.verified)
    }

    func testWindowGeometryFiltersMenusAndSmallPanels() {
        XCTAssertTrue(CodexWindow.isMainWindow(layer: 0, alpha: 1, width: 980, height: 760))
        XCTAssertFalse(CodexWindow.isMainWindow(layer: 25, alpha: 1, width: 1400, height: 600))
        XCTAssertFalse(CodexWindow.isMainWindow(layer: 0, alpha: 0, width: 900, height: 760))
        XCTAssertFalse(CodexWindow.isMainWindow(layer: 0, alpha: 1, width: 400, height: 600))
        XCTAssertFalse(CodexWindow.isMainWindow(layer: 0, alpha: 1, width: 700, height: 150))
    }
}

extension CodexAdapterTests {
    private static let clock: Int64 = 1_800_000_000

    /// Deliberately no item_json, payload, title, error body, or rollout file.
    private func activityFixture() throws -> (Worktree, FixtureStore) {
        let folder = home.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".git"),
                                                withIntermediateDirectories: true)
        let root = try XCTUnwrap(WorkspaceScope.canonical(folder.path))
        let tree = Worktree(root: root, gitDir: root + "/.git", commonDir: root + "/.git")
        try threads.execute("""
            ALTER TABLE threads ADD COLUMN source TEXT DEFAULT 'vscode';
            ALTER TABLE threads ADD COLUMN creator_account_id TEXT DEFAULT 'account';
            ALTER TABLE threads ADD COLUMN creator_user_id TEXT DEFAULT 'user';
            ALTER TABLE threads ADD COLUMN attached_thread_parent_id TEXT;
            ALTER TABLE threads ADD COLUMN updated_at INTEGER DEFAULT 1;
            CREATE TABLE thread_spawn_edges(child_thread_id TEXT);
            DELETE FROM thread_attachments;
            UPDATE threads SET cwd='\(root)';
            """)
        let history = try FixtureStore(home.appendingPathComponent("thread_history_1.sqlite"))
        try history.execute("""
            CREATE TABLE thread_turns(thread_id TEXT, turn_id TEXT, rollout_ordinal INTEGER, status TEXT,
                started_at INTEGER, completed_at INTEGER, rollout_end_ordinal INTEGER, PRIMARY KEY(thread_id,turn_id));
            CREATE UNIQUE INDEX turns_page ON thread_turns(thread_id,rollout_ordinal);
            CREATE TABLE thread_items(thread_id TEXT, turn_id TEXT, updated_at_ordinal INTEGER,
                created_at_ms INTEGER, started_at_ms INTEGER, completed_at_ms INTEGER);
            INSERT INTO thread_turns VALUES ('\(first)','a',1,'inProgress',\(Self.clock),NULL,NULL);
            INSERT INTO thread_turns VALUES ('\(second)','b',1,'inProgress',\(Self.clock),NULL,NULL);
            """)
        return (tree, history)
    }

    private func checkActivity(_ expected: Bool, in tree: Worktree, offset: Int64 = 0,
                               bindings: [SessionBinding] = [], line: UInt = #line) async throws {
        let session = try await local()
        let now = Date(timeIntervalSince1970: Double(Self.clock + offset))
        let value = try await adapter.workingSessions(in: tree, anchor: session, bindings: bindings, now: now)
        XCTAssertEqual(value >= 2, expected, line: line)
    }

    func testOnlyLatestUnfinishedTurnCountsAndStateIsReadOnly() async throws {
        let (tree, history) = try activityFixture()
        let initial = try Data(contentsOf: history.url)
        try await checkActivity(true, in: tree)
        XCTAssertEqual(try Data(contentsOf: history.url), initial)
        for state in ["completed", "interrupted", "failed", "queued", "other"] {
            try history.execute("UPDATE thread_turns SET status='\(state)' WHERE thread_id='\(second)'")
            try await checkActivity(false, in: tree)
        }
        try history.execute("UPDATE thread_turns SET status='inProgress',completed_at=\(Self.clock) WHERE turn_id='b'")
        try await checkActivity(false, in: tree)
        try history.execute("UPDATE thread_turns SET completed_at=NULL,rollout_end_ordinal=3 WHERE turn_id='b'")
        try await checkActivity(false, in: tree)
        try history.execute("""
            UPDATE thread_turns SET rollout_end_ordinal=NULL;
            INSERT INTO thread_turns VALUES ('\(second)','b2',5,'completed',\(Self.clock),\(Self.clock),6);
            """)
        try await checkActivity(false, in: tree)
        try history.execute("UPDATE thread_turns SET status='inProgress',completed_at=NULL,rollout_end_ordinal=NULL")
        try await checkActivity(true, in: tree)
        try history.execute("UPDATE thread_turns SET status='completed' WHERE turn_id='a'")
        try await checkActivity(false, in: tree) // two rows for the same session are not two sessions
    }

    func testOrphanedTurnsExpireAndOnlyTheirOwnNewEventsReviveThem() async throws {
        let (tree, history) = try activityFixture()
        try await checkActivity(true, in: tree, offset: 89)
        try await checkActivity(false, in: tree, offset: 91)
        let recent = (Self.clock + 3_600) * 1_000
        try history.execute("""
            INSERT INTO thread_items VALUES('\(first)','a',1,\(recent),NULL,NULL);
            INSERT INTO thread_items VALUES('\(second)','old',1,\(recent),NULL,NULL);
            """)
        try await checkActivity(false, in: tree, offset: 3_600)
        try history.execute("INSERT INTO thread_items VALUES('\(second)','b',1,NULL,NULL,\(recent))")
        try await checkActivity(true, in: tree, offset: 3_600)
        try await checkActivity(false, in: tree, offset: 3_691)
        try await checkActivity(false, in: tree, offset: -1)
        try history.execute("UPDATE thread_turns SET started_at=NULL WHERE turn_id='b'")
        try await checkActivity(false, in: tree, offset: 3_600)
    }

    func testExcludeArchivedForeignAndChildThreads() async throws {
        let (tree, history) = try activityFixture()
        defer { history.close() }
        for change in ["archived=1", "source='unknown'", "attached_thread_parent_id='parent'",
                       "creator_account_id='another'", "creator_user_id='another'", "creator_user_id=NULL"] {
            try threads.execute("UPDATE threads SET \(change) WHERE id='\(second)'")
            try await checkActivity(false, in: tree)
            try threads.execute("""
                UPDATE threads SET archived=0, source='vscode', attached_thread_parent_id=NULL,
                    creator_account_id='account', creator_user_id='user';
                """)
        }
        try threads.execute("INSERT INTO thread_spawn_edges VALUES('\(second)')")
        try await checkActivity(false, in: tree)
        try threads.execute("DELETE FROM thread_spawn_edges")
        try await checkActivity(true, in: tree)
    }

    func testActivityUsesExactTreeAndRejectsAmbiguousAttachmentsAndNestedProjects() async throws {
        let (tree, history) = try activityFixture()
        defer { history.close() }
        let subdir = tree.root + "/Sources"
        try FileManager.default.createDirectory(atPath: subdir, withIntermediateDirectories: false)
        try threads.execute("UPDATE threads SET cwd='\(subdir)' WHERE id='\(second)'")
        try await checkActivity(true, in: tree)
        try FileManager.default.createDirectory(atPath: subdir + "/.git", withIntermediateDirectories: false)
        try await checkActivity(false, in: tree)
        try threads.execute("UPDATE threads SET cwd='\(tree.root)-other' WHERE id='\(second)'")
        try await checkActivity(false, in: tree)
        try threads.execute("""
            UPDATE threads SET cwd='\(tree.root)' WHERE id='\(second)';
            INSERT INTO thread_attachments VALUES('\(second)','worktree','{"root":"\(subdir)"}');
            """)
        try await checkActivity(false, in: tree)
        try threads.execute("DELETE FROM thread_attachments")
        let anchor = try await local()
        let other = Worktree(root: subdir, gitDir: subdir + "/.git", commonDir: tree.commonDir)
        try await checkActivity(false, in: tree, bindings: [SessionBinding(session: anchor, trees: [other])])
        try await checkActivity(false, in: tree, bindings: [SessionBinding(session: anchor, trees: [tree, other])])
        try await checkActivity(true, in: tree, bindings: [SessionBinding(session: anchor, trees: [tree])])
    }

    func testUnavailableHistoryAndChangedRouteCannotPublishOldActivity() async throws {
        let (tree, history) = try activityFixture()
        let old = try await local()
        try await checkActivity(true, in: tree)
        try setRoute("\"/local/\(second)\"")
        do {
            _ = try await adapter.workingSessions(in: tree, anchor: old, bindings: [])
            XCTFail("切走后不能再发布旧目标的提醒")
        } catch { XCTAssertEqual(error as? CodexReadError, .transitioning) }
        let current = try await local()
        try history.execute("DROP TABLE thread_items")
        do {
            _ = try await adapter.workingSessions(in: tree, anchor: current, bindings: [])
            XCTFail("字段不兼容时不能推断并行状态")
        } catch { XCTAssertEqual(error as? CodexReadError, .incompatible) }
        let unchanged = try await local()
        XCTAssertEqual(current, unchanged)
    }
}

extension CodexAdapterTests {
    func testHistoryLockAndUnknownVersionHideOnlyTheWarning() async throws {
        let (tree, history) = try activityFixture()
        let anchor = try await local()
        try history.execute("BEGIN EXCLUSIVE")
        do {
            _ = try await adapter.workingSessions(in: tree, anchor: anchor, bindings: [])
            XCTFail("历史库忙时不能沿用旧结果")
        } catch { XCTAssertEqual(error as? CodexReadError, .busy) }
        try history.execute("ROLLBACK")
        try await checkActivity(true, in: tree)
        let future = try FixtureStore(home.appendingPathComponent("thread_history_2.sqlite"))
        defer { future.close() }
        do {
            _ = try await adapter.workingSessions(in: tree, anchor: anchor, bindings: [])
            XCTFail("多版本并存时应停止判断并行状态")
        } catch { XCTAssertEqual(error as? CodexReadError, .incompatible) }
        let stillLocal = try await local()
        XCTAssertEqual(stillLocal, anchor)
    }

    func testConcurrentCountMatchesActiveCheckoutsNotTheDisplayedSession() async throws {
        let (tree, history) = try activityFixture()
        let third = UUID().uuidString.lowercased()
        try threads.execute("INSERT INTO threads(id,cwd,archived) VALUES('\(third)','\(tree.root)',0)")
        try history.execute("INSERT INTO thread_turns VALUES('\(third)','c',1,'inProgress',\(Self.clock),NULL,NULL)")
        let anchor = try await local()
        let now = Date(timeIntervalSince1970: Double(Self.clock))
        let three = try await adapter.workingSessions(in: tree, anchor: anchor, bindings: [], now: now)
        XCTAssertEqual(three, 3)
        try history.execute("UPDATE thread_turns SET status='completed' WHERE thread_id='\(first)'")
        let two = try await adapter.workingSessions(in: tree, anchor: anchor, bindings: [], now: now)
        XCTAssertEqual(two, 2)
        try threads.execute("""
            INSERT INTO thread_attachments VALUES('\(second)','worktree',
                '{"root":"\(tree.root)","workspaceRoot":"\(tree.root)/deleted"}');
            """)
        try await checkActivity(false, in: tree)
    }
}

extension CodexAdapterTests {
    private func repositoryFixture() throws -> (ActivityCheckout, ActivityCheckout, FixtureStore) {
        let (tree, history) = try activityFixture()
        let linked = tree.root + "/tmp/Checkout"
        try FileManager.default.createDirectory(atPath: linked + "/.git", withIntermediateDirectories: true)
        let other = Worktree(root: linked, gitDir: tree.commonDir + "/worktrees/child", commonDir: tree.commonDir)
        try threads.execute("""
            ALTER TABLE threads ADD COLUMN git_branch TEXT DEFAULT 'main';
            UPDATE threads SET updated_at=\(Self.clock), name='同名会话';
            """)
        try history.execute("""
            ALTER TABLE thread_items ADD COLUMN item_type TEXT;
            ALTER TABLE thread_items ADD COLUMN item_json TEXT;
            ALTER TABLE thread_items ADD COLUMN rollout_ordinal INTEGER;
            """)
        func checkout(_ item: Worktree, branch: String?) -> ActivityCheckout {
            let hash = String(repeating: "a", count: 40)
            let row = TreeListing(path: item.root, head: hash, branch: branch, locked: false, prunable: false, bare: false)
            let entries = (branch == nil ? "" :
                "\(hash)\0HEAD@{\(Self.clock - 60)}\0checkout: moving from old to main\0") +
                "\(hash)\0HEAD@{\(Self.clock - 86400)}\0commit: initial\0"
            let trace = BranchTimeline(log: Data(entries.utf8), head: hash, current: ActivityBranch(branch))
            return ActivityCheckout(tree: item, listing: row, timeline: trace)
        }
        return (checkout(tree, branch: "main"), checkout(other, branch: nil), history)
    }

    private func activity(_ checkouts: [ActivityCheckout], bindings: [SessionBinding] = [],
                          exclusions: [String] = [], visits: [SessionKey] = []) async throws -> SessionActivity {
        try await adapter.sessions(in: checkouts, bindings: bindings, exclusions: exclusions,
                                   visits: visits, now: Date(timeIntervalSince1970: Double(Self.clock)))
    }

    private func addItem(_ db: FixtureStore, thread: String, order: Int, age: Int64 = 1,
                         type: String = "fileChange", status: String = "completed", path: String) throws {
        let fields: [String: Any] = ["type": type, "status": status, "cwd": path, "changes": [["path": path]],
                                     "command": "not a path", "aggregatedOutput": "ignored"]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        let time = (Self.clock - age) * 1_000
        try db.execute("""
            INSERT INTO thread_items VALUES ('\(thread)','a',\(order),\(time),NULL,NULL,
            '\(type)','\(json.replacingOccurrences(of: "'", with: "''"))',\(order));
            """)
    }

    func testFileEditsFollowTheirCheckoutAndBranchAtEditTime() async throws {
        let (main, other, history) = try repositoryFixture()
        defer { history.close() }
        let file = "/src/同名.swift"
        for checkout in [main, other] {
            try FileManager.default.createDirectory(atPath: checkout.tree.root + "/src", withIntermediateDirectories: true)
        }
        try addItem(history, thread: first, order: 1, age: 7200, path: main.tree.root + file)
        try addItem(history, thread: first, order: 2, age: 3600, path: other.tree.root + file)
        try addItem(history, thread: first, order: 3, age: 12, path: main.tree.root + file)
        try addItem(history, thread: first, order: 4, path: main.tree.root + file)
        try addItem(history, thread: second, order: 5, type: "commandExecution", path: other.tree.root)
        let initial = try Data(contentsOf: history.url)
        let result = try await activity([main, other])
        XCTAssertEqual(result.sessions.count, 2)
        XCTAssertTrue(result.historyAvailable)
        XCTAssertEqual(result.sessions.first?.name, result.sessions.last?.name)
        XCTAssertEqual(result.matches(main.target).first?.link.files.map(\.path), ["src/同名.swift"])
        XCTAssertEqual(result.matches(main.target).first?.link.dailyEdits.values.reduce(0, +), 2)
        XCTAssertTrue(try XCTUnwrap(result.matches(main.target).first?.link.recentlyActive))
        let past = ActivityTarget(tree: main.tree, branch: .named("old"))
        XCTAssertEqual(result.matches(past).count, 1)
        XCTAssertFalse(try XCTUnwrap(result.matches(past).first?.link.recentlyActive))
        XCTAssertEqual(result.matches(other.target).map(\.link.evidence), [.command, .edited])
        XCTAssertEqual(result.matches(other.target, file: Data("src/同名.swift".utf8)).first?.session.id.id, first)
        XCTAssertTrue(result.matches(other.target, file: Data("src/other.swift".utf8)).isEmpty)
        XCTAssertEqual(result.sessions.first?.fileCount, 3)
        XCTAssertEqual(try Data(contentsOf: history.url), initial)
    }

    func testEditIndexRejectsUnrelatedPathsAndUnsuccessfulActions() async throws {
        let (main, other, history) = try repositoryFixture()
        defer { history.close() }
        let root = main.tree.root
        try FileManager.default.createSymbolicLink(atPath: root + "/shortcut", withDestinationPath: home.path)
        try FileManager.default.createDirectory(atPath: root + "/sub/.git", withIntermediateDirectories: true)
        for (offset, path) in ["-copy/text", "/../file", "/.git/HEAD", "/shortcut/file", "/sub/file",
                               "/ignored/file", "//bad", "/./other", "/tmp/Checkout/hidden"].enumerated() {
            try addItem(history, thread: first, order: offset, path: root + path)
        }
        try addItem(history, thread: first, order: 10, path: "relative")
        try addItem(history, thread: first, order: 11, status: "failed", path: root + "/failure")
        try addItem(history, thread: first, order: 12, status: "inProgress", path: root + "/pending")
        try addItem(history, thread: first, order: 13, type: "agentMessage", path: root + "/text")
        try addItem(history, thread: first, order: 14, type: "userMessage", path: root + "/text")
        try addItem(history, thread: first, order: 15, path: root + "/only.txt")
        try history.execute("""
            INSERT INTO thread_items VALUES ('\(first)','a',16,1,NULL,NULL,'fileChange','not json',16)
            """)
        let result = try await activity([main], exclusions: ["IgNoReD"])
        XCTAssertEqual(result.matches(main.target).first?.link.files.map(\.path), ["only.txt"])
        XCTAssertEqual(result.matches(main.target).last?.link.evidence, .associated)
        XCTAssertTrue(result.matches(other.target).isEmpty)
    }

    func testActivityRefreshesOnNewEventsAndRevalidatesAccountAndParent() async throws {
        let (main, other, history) = try repositoryFixture()
        defer { history.close() }
        try addItem(history, thread: second, order: 1, path: main.tree.root + "/original")
        let firstRead = try await activity([main, other])
        XCTAssertEqual(firstRead.sessions.count, 2)
        try addItem(history, thread: second, order: 2, path: other.tree.root + "/second")
        try history.execute("UPDATE thread_turns SET status='completed' WHERE thread_id='\(second)'")
        let updated = try await activity([main, other])
        XCTAssertEqual(updated.matches(other.target).first?.session.id.id, second)
        XCTAssertEqual(updated.matches(other.target).first?.session.running, false)
        for change in ["archived=1", "source='remote'", "attached_thread_parent_id='parent'",
                       "creator_account_id='foreign'", "creator_user_id='foreign'", "creator_account_id=NULL"] {
            try threads.execute("UPDATE threads SET \(change) WHERE id='\(second)'")
            let hidden = try await activity([main, other])
            XCTAssertEqual(hidden.sessions.map(\.key.id), [first])
            try threads.execute("""
                UPDATE threads SET archived=0, source='vscode', attached_thread_parent_id=NULL,
                       creator_account_id='account',creator_user_id='user' WHERE id='\(second)'
                """)
        }
        try threads.execute("INSERT INTO thread_spawn_edges VALUES ('\(second)')")
        let hidden = try await activity([main, other])
        XCTAssertEqual(hidden.sessions.map(\.key.id), [first])
        try setRoute(#""/settings""#)
        do {
            _ = try await activity([main, other])
            XCTFail("An unverified owner must not expose cached activity")
        } catch { XCTAssertEqual(error as? CodexReadError, .unavailable) }
    }

    func testMetadataOnlyFallbackKeepsBindingsDistinctFromEdits() async throws {
        let (main, other, history) = try repositoryFixture()
        history.close()
        try FileManager.default.removeItem(at: history.url)
        let anchor = try await local()
        let binding = SessionBinding(session: anchor, trees: [main.tree, other.tree])
        try threads.execute("UPDATE threads SET git_branch='old' WHERE id='\(second)'")
        let result = try await activity([main, other], bindings: [binding])
        XCTAssertFalse(result.historyAvailable)
        XCTAssertEqual(result.matches(other.target).map(\.session.key), [anchor.key])
        XCTAssertEqual(result.matches(main.target).count, 1)
        XCTAssertEqual(result.matches(ActivityTarget(tree: main.tree, branch: .named("old"))).count, 1)
        XCTAssertTrue(result.sessions.allSatisfy { !$0.running && $0.fileCount == 0 })
        XCTAssertTrue(result.sessions.flatMap(\.links).allSatisfy { $0.evidence == .associated })
    }

    func testCheckoutTimeBoundaryAndExpiredHistoryRemainUnknown() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        for (order, age) in [Int64(60), 90_000].enumerated() {
            try addItem(history, thread: first, order: order, age: age, path: main.tree.root + "/\(order).txt")
        }
        let result = try await activity([main])
        let unknown = ActivityTarget(tree: main.tree, branch: .unknown)
        XCTAssertEqual(result.matches(unknown).first?.link.files.count, 2)
        XCTAssertEqual(result.matches(main.target).map(\.session.id.id), [second])
    }

    func testFileHistoryUsesTheLastEditOfTheChosenPath() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        try addItem(history, thread: first, order: 1, age: 40, path: main.tree.root + "/same.txt")
        try addItem(history, thread: second, order: 2, age: 30, path: main.tree.root + "/same.txt")
        try addItem(history, thread: first, order: 3, age: 1, path: main.tree.root + "/latest.txt")
        try history.execute("UPDATE thread_turns SET status='completed' WHERE thread_id='\(second)'")
        let result = try await activity([main])
        XCTAssertEqual(result.matches(main.target).map(\.session.id.id), [first, second])
        let matches = result.matches(main.target, file: Data("same.txt".utf8))
        XCTAssertEqual(matches.map(\.session.id.id), [second, first])
        XCTAssertEqual(matches.last?.date, Date(timeIntervalSince1970: Double(Self.clock - 40)))
    }

    func testCachedPathsRecheckMissingAndNestedWorktrees() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        let folder = main.tree.root + "/isolated"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try addItem(history, thread: first, order: 1, path: folder + "/test")
        let initial = try await activity([main])
        XCTAssertEqual(initial.matches(main.target).first?.link.files.map(\.path), ["isolated/test"])
        try FileManager.default.removeItem(atPath: folder)
        let missing = try await activity([main])
        let unknown = ActivityTarget(tree: main.tree, branch: .unknown)
        XCTAssertEqual(missing.matches(unknown).first?.link.files.map(\.path), ["isolated/test"])
        XCTAssertFalse(missing.matches(main.target).contains { $0.link.evidence == .edited })
        try FileManager.default.createDirectory(atPath: folder + "/.git", withIntermediateDirectories: true)
        let nested = try await activity([main])
        XCTAssertFalse(nested.sessions.contains { $0.fileCount > 0 })
    }

    func testCompletedChangesSpanningCheckoutDoNotInheritEitherBranch() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        try addItem(history, thread: first, order: 1, age: 61, path: main.tree.root + "/boundary")
        try history.execute("UPDATE thread_items SET completed_at_ms=\((Self.clock - 59) * 1000) WHERE item_type='fileChange'")
        try addItem(history, thread: first, order: 2, age: -100, path: main.tree.root + "/future")
        let result = try await activity([main])
        let unknown = ActivityTarget(tree: main.tree, branch: .unknown)
        XCTAssertEqual(result.matches(unknown).first?.link.files.map(\.path), ["boundary"])
        XCTAssertEqual(result.sessions.flatMap(\.links).flatMap(\.files).count, 1)
    }

    func testFileMovesContainOnlyVerifiedPathsAndIgnoreToolOutput() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        let root = main.tree.root
        let json: [String: Any] = [
            "type": "fileChange", "status": "completed",
            "changes": [
                ["path": root + "/original", "kind": ["type": "update", "move_path": root + "/new"]],
                ["path": root + "/second", "kind": ["type": "update", "movePath": root + "-other/private"]]
            ],
            "command": root + "/ignore", "aggregatedOutput": root + "/ignore"
        ]
        let payload = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
        try history.execute("""
            INSERT INTO thread_items VALUES ('\(first)','a',11,\(Self.clock * 1000),NULL,NULL,
            'fileChange','\(payload.replacingOccurrences(of: "'", with: "''"))',11)
            """)
        let result = try await activity([main])
        XCTAssertEqual(result.matches(main.target).first?.link.files.map(\.path), ["new", "original", "second"])
    }

    func testHistorySurvivesMissingRouteWithoutSelectingAForegroundThread() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        let key = try await local().key
        try addItem(history, thread: second, order: 1, path: main.tree.root + "/file")
        try setRoute(#""/settings""#)
        let settings = try await activity([main], visits: [key])
        XCTAssertEqual(settings.sessions.count, 2)
        guard case .inactive = try await adapter.read(force: false) else { return XCTFail("Unexpected focus") }
        try global.execute("UPDATE settings SET key='unrelated' WHERE scope='\(owner)'")
        let missing = try await activity([main], visits: [key])
        XCTAssertEqual(missing.matches(main.target).first?.link.files.map(\.path), ["file"])
        guard case .uncertain = try await adapter.read(force: false) else { return XCTFail("Unexpected focus") }
    }

    func testHistoryFallbackRejectsMixedOwnersInvalidRoutesAndUnverifiedVisits() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        let key = try await local().key
        func expectUnavailable(_ visit: SessionKey, line: UInt = #line) async throws {
            do {
                _ = try await activity([main], visits: [visit])
                XCTFail("Unverified account must not expose history", line: line)
            } catch { XCTAssertEqual(error as? CodexReadError, .unavailable, line: line) }
        }
        try setRoute(#""/new""#)
        try await expectUnavailable(SessionKey(profile: "another", id: key.id))
        try await expectUnavailable(SessionKey(profile: key.profile, id: UUID().uuidString.lowercased()))
        try threads.execute("UPDATE threads SET creator_account_id='foreign' WHERE id='\(second)'")
        try await expectUnavailable(key)
        try threads.execute("UPDATE threads SET creator_account_id='account' WHERE id='\(second)'")
        try threads.execute("UPDATE threads SET archived=1 WHERE id='\(first)'")
        try await expectUnavailable(key)
        try threads.execute("UPDATE threads SET archived=0 WHERE id='\(first)'")
        try setRoute(#""/local/not-a-uuid""#)
        try await expectUnavailable(key)
        try setRoute(#""/settings""#)
        let foreign = "electron-owner-atoms:" + String(repeating: "b", count: 64)
        try global.execute("INSERT INTO settings VALUES('\(foreign)','unrelated','null')")
        try await expectUnavailable(key)
    }
}
