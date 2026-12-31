import Darwin
import Foundation
import SQLite3
import XCTest
import libzstd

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
        for page in ["/", "/settings", "/settings/app", "/chat/1234", "/remote/\(first)", "/dots/example"] {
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
    private func repositoryFixture() throws -> (Worktree, Worktree, FixtureStore) {
        let (main, history) = try activityFixture()
        let linked = main.root + "/tmp/Checkout"
        try FileManager.default.createDirectory(atPath: linked + "/.git", withIntermediateDirectories: true)
        let other = Worktree(root: linked, gitDir: main.commonDir + "/worktrees/child", commonDir: main.commonDir)
        try history.execute("""
            ALTER TABLE thread_items ADD COLUMN item_type TEXT;
            ALTER TABLE thread_items ADD COLUMN item_json TEXT;
            UPDATE thread_turns SET started_at=\(Self.clock - 300);
            """)
        return (main, other, history)
    }

    private func editors(_ trees: [Worktree], bindings: [SessionBinding] = [], exclusions: [String] = [],
                         visits: [SessionKey] = [], offset: Int64 = 0) async throws -> [Worktree: [WorktreeEditor]] {
        try await adapter.activity(in: trees, bindings: bindings, exclusions: exclusions,
                                  visits: visits, now: Date(timeIntervalSince1970: Double(Self.clock + offset))).editors
    }

    private func addItem(_ db: FixtureStore, thread: String, order: Int, age: Int64 = 1, turn: String? = nil,
                         type: String = "fileChange", status: String = "completed", path: String,
                         destination: String? = nil) throws {
        var change: [String: Any] = ["path": path]
        if let destination { change["kind"] = ["move_path": destination] }
        let fields: [String: Any] = ["type": type, "status": status, "cwd": path, "changes": [change],
                                     "command": "not a path", "aggregatedOutput": "ignored"]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        let time = (Self.clock - age) * 1_000
        let id = turn ?? (thread == first ? "a" : "b")
        try db.execute("""
            INSERT INTO thread_items VALUES ('\(thread)','\(id)',\(order),\(time),NULL,NULL,
            '\(type)','\(json.replacingOccurrences(of: "'", with: "''"))');
            """)
    }

    func testOnlyRecentEditorsAppearBesideTheWorktreeTheyChanged() async throws {
        let (main, linked, history) = try repositoryFixture()
        defer { history.close() }
        try addItem(history, thread: first, order: 1, path: linked.root + "/same.swift")
        try addItem(history, thread: first, order: 2, path: linked.root + "/another.swift")
        try addItem(history, thread: second, order: 3, path: main.root + "/same.swift")
        let initial = try Data(contentsOf: history.url)
        let result = try await editors([main, linked])
        XCTAssertEqual(result[linked]?.map(\.name), ["测试项目"])
        XCTAssertEqual(result[main]?.map(\.name), ["独立工作树"])
        XCTAssertEqual(try Data(contentsOf: history.url), initial)
        try addItem(history, thread: second, order: 4, path: linked.root + "/same.swift")
        let shared = try await editors([main, linked])
        XCTAssertEqual(shared[linked]?.map(\.id.id), [first, second])
        XCTAssertEqual(shared[main]?.map(\.id.id), [second])
        try history.execute("UPDATE thread_turns SET status='completed' WHERE thread_id='\(second)'")
        let stopped = try await editors([main, linked])
        XCTAssertNil(stopped[main])
        XCTAssertEqual(stopped[linked]?.map(\.id.id), [first])
        try history.execute("UPDATE thread_turns SET status='interrupted' WHERE thread_id='\(first)'")
        let complete = try await editors([main, linked])
        XCTAssertTrue(complete.isEmpty)
    }

    func testPriorTurnsAndCommandActivityCannotReviveOldEdits() async throws {
        let (main, linked, history) = try repositoryFixture()
        defer { history.close() }
        try addItem(history, thread: first, order: 1, age: 90, path: main.root + "/file")
        try addItem(history, thread: first, order: 2, age: 91, path: linked.root + "/older")
        try addItem(history, thread: first, order: 3, type: "commandExecution", path: linked.root)
        try addItem(history, thread: second, order: 1, turn: "previous", path: linked.root + "/file")
        try addItem(history, thread: second, order: 2, type: "commandExecution", path: main.root)
        let active = try await editors([main, linked])
        XCTAssertEqual(active[main]?.map(\.id.id), [first])
        XCTAssertNil(active[linked])
        let expired = try await editors([main, linked], offset: 1)
        XCTAssertTrue(expired.isEmpty)
        try history.execute("INSERT INTO thread_turns VALUES ('\(first)','next',8,'inProgress',\(Self.clock),NULL,NULL)")
        let restarted = try await editors([main, linked])
        XCTAssertTrue(restarted.isEmpty)
    }

    func testAnOpenSessionOrBindingAloneCannotImplyEditing() async throws {
        let (main, linked, history) = try repositoryFixture()
        defer { history.close() }
        let session = try await local()
        let binding = SessionBinding(session: session, trees: [main, linked])
        try history.execute("UPDATE thread_turns SET started_at=\(Self.clock - 10)")
        let empty = try await editors([main, linked], bindings: [binding])
        XCTAssertTrue(empty.isEmpty)
        try addItem(history, thread: first, order: 1, path: linked.root + "/change")
        let active = try await editors([main, linked], bindings: [binding])
        XCTAssertEqual(active[linked]?.first?.id, session.key)
        XCTAssertNil(active[main])
        try threads.execute("UPDATE threads SET cwd='\(linked.root)' WHERE id='\(first)'")
        let stale = try await editors([main, linked], bindings: [binding])
        XCTAssertTrue(stale.isEmpty)
    }

    func testEditorsRejectUnrelatedPathsAndUnsuccessfulActions() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        let root = main.root
        try FileManager.default.createSymbolicLink(atPath: root + "/shortcut", withDestinationPath: home.path)
        try FileManager.default.createDirectory(atPath: root + "/sub/.git", withIntermediateDirectories: true)
        for (offset, path) in ["-copy/text", "/../file", "/.git/HEAD", "/shortcut/file", "/sub/file", "/missing/file",
                               "/ignored/file", "//bad", "/./other", "/tmp/Checkout/hidden"].enumerated() {
            try addItem(history, thread: first, order: offset, path: root + path)
        }
        try addItem(history, thread: first, order: 10, path: "relative")
        try addItem(history, thread: first, order: 11, status: "failed", path: root + "/failure")
        try addItem(history, thread: first, order: 12, status: "inProgress", path: root + "/pending")
        try addItem(history, thread: first, order: 13, type: "agentMessage", path: root + "/text")
        try addItem(history, thread: first, order: 14, type: "userMessage", path: root + "/text")
        try addItem(history, thread: first, order: 15, age: -10, path: root + "/future")
        try history.execute("""
            INSERT INTO thread_items VALUES ('\(first)','a',16,\(Self.clock * 1000),NULL,NULL,'fileChange','not json')
            """)
        let result = try await editors([main], exclusions: ["IgNoReD"])
        XCTAssertTrue(result.isEmpty)
        try addItem(history, thread: first, order: 17, path: root + "/only.txt")
        let valid = try await editors([main], exclusions: ["IgNoReD"])
        XCTAssertEqual(valid[main]?.map(\.id.id), [first])
    }

    func testEditorsRecheckAccountAndParent() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        try addItem(history, thread: second, order: 1, path: main.root + "/original")
        let firstRead = try await editors([main])
        XCTAssertEqual(firstRead[main]?.map(\.id.id), [second])
        for change in ["archived=1", "source='remote'", "attached_thread_parent_id='parent'",
                       "creator_account_id='foreign'", "creator_user_id='foreign'", "creator_account_id=NULL"] {
            try threads.execute("UPDATE threads SET \(change) WHERE id='\(second)'")
            let hidden = try await editors([main])
            XCTAssertTrue(hidden.isEmpty)
            try threads.execute("""
                UPDATE threads SET archived=0, source='vscode', attached_thread_parent_id=NULL,
                       creator_account_id='account',creator_user_id='user' WHERE id='\(second)'
                """)
        }
        try threads.execute("INSERT INTO thread_spawn_edges VALUES ('\(second)')")
        let hidden = try await editors([main])
        XCTAssertTrue(hidden.isEmpty)
    }

    func testMoveAcrossWorktreesAndSameNamedSessionsStayDistinct() async throws {
        let (main, linked, history) = try repositoryFixture()
        defer { history.close() }
        try threads.execute("UPDATE threads SET name='同名会话'")
        try addItem(history, thread: first, order: 1, path: main.root + "/old", destination: linked.root + "/new")
        try addItem(history, thread: second, order: 1, path: linked.root + "/other")
        let result = try await editors([main, linked])
        XCTAssertEqual(result[main]?.map(\.id.id), [first])
        XCTAssertEqual(result[linked]?.map(\.id.id), [first, second])
    }

    func testNewCheckoutDoesNotInheritAnEditMadeBeforeTheSwitch() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        try addItem(history, thread: first, order: 1, age: 20, path: main.root + "/old")
        let head = main.gitDir + "/HEAD"
        try Data("ref: refs/heads/new".utf8).write(to: URL(fileURLWithPath: head))
        let modified = Date(timeIntervalSince1970: Double(Self.clock - 10))
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: head)
        let switched = try await editors([main])
        XCTAssertTrue(switched.isEmpty)
        try addItem(history, thread: first, order: 2, path: main.root + "/new")
        let changed = try await editors([main])
        XCTAssertEqual(changed[main]?.map(\.id.id), [first])
    }

    func testMissingActivitySourceNeverFallsBackToPreviousOrAssociatedEditors() async throws {
        let (main, _, history) = try repositoryFixture()
        try addItem(history, thread: first, order: 1, path: main.root + "/file")
        let firstRead = try await editors([main])
        XCTAssertEqual(firstRead[main]?.count, 1)
        history.close()
        try FileManager.default.removeItem(at: history.url)
        do {
            _ = try await editors([main])
            XCTFail("An unavailable activity source must not return an editor")
        } catch { XCTAssertEqual(error as? CodexReadError, .incompatible) }
    }

    func testCurrentEditorsSurviveMissingRouteWithoutSelectingAForegroundThread() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        let key = try await local().key
        try addItem(history, thread: second, order: 1, path: main.root + "/file")
        try setRoute(#""/settings""#)
        let settings = try await editors([main], visits: [key])
        try setRoute(#""/dots/example""#)
        let fromDots = try await adapter.tokenSources(in: [main], bindings: [], exclusions: [], visits: [key])
        XCTAssertEqual(Set(fromDots.sessions.map(\.id)), [first, second])
        XCTAssertEqual(settings[main]?.map(\.id.id), [second])
        guard case .inactive = try await adapter.read(force: false) else { return XCTFail("Unexpected focus") }
        try global.execute("UPDATE settings SET key='unrelated' WHERE scope='\(owner)'")
        let missing = try await editors([main], visits: [key])
        XCTAssertEqual(missing[main]?.map(\.id.id), [second])
        guard case .uncertain = try await adapter.read(force: false) else { return XCTFail("Unexpected focus") }
    }

    func testEditorFallbackRejectsMixedOwnersInvalidRoutesAndUnverifiedVisits() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        let key = try await local().key
        func expectUnavailable(_ visit: SessionKey, line: UInt = #line) async throws {
            do {
                _ = try await editors([main], visits: [visit])
                XCTFail("Unverified account must not expose editors", line: line)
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

extension CodexAdapterTests {
    private func logHeader(_ id: String, _ cwd: String, parent: String? = nil) -> String {
        let fork = parent.map { #","forked_from_id":"\#($0)""# } ?? ""
        return #"{"timestamp":"2026-12-25T12:00:00Z","type":"session_meta","payload":{"id":"\#(id)","cwd":"\#(cwd)"\#(fork)}}"# + "\n"
    }

    private func usageEvent(_ second: Int, _ input: Int) -> String {
        #"{"type":"event_msg","timestamp":"2026-12-25T12:00:0\#(second).001Z","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":777},"total_token_usage":{"input_tokens":\#(input),"cached_input_tokens":\#(input / 2),"output_tokens":4,"reasoning_output_tokens":1,"total_tokens":\#(input + 4)}}}}"# + "\n"
    }

    @discardableResult
    private func writeLog(_ id: String, body: String, archived: Bool = false) throws -> URL {
        let folder = home.appendingPathComponent(archived ? "archived_sessions" : "sessions/2026/12/25")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-test-\(id).jsonl")
        try Data(body.utf8).write(to: file)
        return file
    }

    private func usage(_ trees: [Worktree], reader: TokenLogReader = TokenLogReader()) async throws -> TokenReport {
        let sources = try await adapter.tokenSources(in: trees, bindings: [], exclusions: [])
        return try await reader.report(for: sources, period: .all, now: Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testTokenReaderCoversArchiveAndDeduplicatesCopiedLogs() async throws {
        let (main, linked, history) = try repositoryFixture()
        defer { history.close() }
        try threads.execute("UPDATE threads SET archived=1,cwd='\(linked.root)' WHERE id='\(second)'")
        let firstLine = logHeader(first, main.root)
        let log = try writeLog(first, body: firstLine + usageEvent(1, 30) + usageEvent(2, 50))
        let old = try writeLog(first, body: firstLine + usageEvent(1, 30), archived: true)
        let archived = try writeLog(second, body: logHeader(second, linked.root) + usageEvent(3, 22), archived: true)
        let files = [log, old, archived]
        let contents = try files.map { try Data(contentsOf: $0) }
        let report = try await usage([main, linked])
        XCTAssertEqual(report.project.covered, 2)
        XCTAssertEqual(report.project.measurement?.lifetime.total, 80)
        XCTAssertEqual(report.worktrees[main]?.measurement?.lifetime.cached, 25)
        XCTAssertEqual(report.worktrees[linked]?.measurement?.period.uncached, 11)
        XCTAssertEqual(report.worktrees[linked]?.sessions.first?.session.archived, true)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, contents)
    }

    func testTokenReaderIgnoresUnrelatedBodiesAndSurvivesIncompleteTail() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        let reader = TokenLogReader()
        let noise = #"{"type":"response_item","payload":{"type":"token_count","text":"event_msg"}}"#
        let message = String(repeating: "x", count: 1_200_000)
        let line = logHeader(first, main.root) + usageEvent(1, 30) + noise + "\n" + message + "\n"
        let url = try writeLog(first, body: line + String(usageEvent(2, 40).dropLast(10)))
        let partial = try await usage([main], reader: reader)
        XCTAssertEqual(partial.project.covered, 1)
        XCTAssertEqual(partial.project.sessions.count, 2)
        XCTAssertEqual(partial.project.measurement?.lifetime.total, 34)
        XCTAssertEqual(partial.project.measurement?.partial, true)
        try Data((line + usageEvent(2, 40).trimmingCharacters(in: .newlines)).utf8).write(to: url)
        let complete = try await usage([main], reader: reader)
        XCTAssertEqual(complete.project.measurement?.lifetime.total, 44)
        try Data((logHeader(second, main.root) + usageEvent(1, 400)).utf8).write(to: url, options: .atomic)
        let replaced = try await usage([main], reader: reader)
        XCTAssertNil(replaced.project.measurement)
        try FileManager.default.removeItem(at: url)
        let gone = try await usage([main], reader: reader)
        XCTAssertNil(gone.project.measurement)
    }

    func testTokenReaderRequiresExactOwnerPathAndHeaderAndRejectsLinks() async throws {
        let (main, linked, history) = try repositoryFixture()
        defer { history.close() }
        try threads.execute("UPDATE threads SET creator_account_id='other' WHERE id='\(second)'")
        let unrelated = try writeLog(second, body: logHeader(second, main.root) + usageEvent(2, 950))
        let url = try writeLog(first, body: logHeader(first, linked.root) + usageEvent(1, 500))
        let report = try await usage([main, linked])
        XCTAssertEqual(report.project.sessions.map(\.id), [first])
        XCTAssertNil(report.project.measurement)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: unrelated)
        let linkedReport = try await usage([main])
        XCTAssertNil(linkedReport.project.measurement)
        XCTAssertTrue(linkedReport.incompleteScan)
        try threads.execute("UPDATE threads SET creator_account_id='account',cwd='\(linked.root)' WHERE id='\(second)'")
        let selected = try await adapter.tokenSources(in: [main], bindings: [], exclusions: [])
        XCTAssertEqual(selected.sessions.map(\.id), [first])
    }

    func testTokenReaderRejectsMissingInvalidAndMislabelledCounters() async throws {
        let (main, _, history) = try repositoryFixture()
        defer { history.close() }
        let invalid = usageEvent(1, 40).replacingOccurrences(of: "\"cached_input_tokens\":20",
                                                          with: "\"cached_input_tokens\":100")
        let missing = #"{"type":"event_msg","timestamp":"2026-12-25T12:00:01Z","payload":{"type":"token_count","info":null}}"#
        let mislabeled = usageEvent(2, 300).replacingOccurrences(of: "event_msg", with: "response_item")
        try writeLog(first, body: logHeader(first, main.root) + invalid + missing + "\n" + mislabeled)
        let result = try await usage([main])
        XCTAssertNil(result.project.measurement)
        XCTAssertEqual(result.project.covered, 0)
    }

    func testTokenReaderMatchesForkHeaderWithoutChangingWorkspace() async throws {
        let (main, linked, history) = try repositoryFixture()
        defer { history.close() }
        try threads.execute("UPDATE threads SET cwd='\(linked.root)' WHERE id='\(second)'")
        let parent = logHeader(first, main.root)
        try writeLog(first, body: parent + usageEvent(1, 60))
        let child = logHeader(second, linked.root, parent: first)
            .replacingOccurrences(of: "12:00:00Z", with: "12:00:02Z")
        try writeLog(second, body: child + parent + usageEvent(3, 60) + usageEvent(4, 88))
        let result = try await usage([main, linked])
        XCTAssertEqual(result.project.measurement?.lifetime.total, 92)
        XCTAssertEqual(result.worktrees[linked]?.measurement?.period.total, 28)
        XCTAssertEqual(result.worktrees[linked]?.measurement?.estimatedBaseline, false)
    }
}

extension CodexAdapterTests {
    private func completedItem(_ item: String, thread: String? = nil) -> String {
        #"{"type":"event_msg","payload":{"type":"item_completed","thread_id":"\#(thread ?? first)","item":\#(item)}}"# + "\n"
    }

    func testTokenReaderSplitsOneLaunchAcrossVerifiedWorktrees() async throws {
        let (main, linked, history) = try repositoryFixture()
        defer { history.close() }
        let directory = URL(fileURLWithPath: linked.root).appendingPathComponent("网页 测试", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let command = completedItem(#"{"type":"CommandExecution","status":"completed","cwd":"\#(directory.absoluteString)"}"#)
        let edit = completedItem(#"{"type":"FileChange","status":"completed","changes":{"\#(main.root)/a":{"type":"add"}}}"#)
        let turn = #"{"type":"event_msg","payload":{"type":"task_started"}}"# + "\n"
        let start = logHeader(first, main.root) + usageEvent(1, 10)
        let work = command + usageEvent(2, 25) + usageEvent(3, 45)
        let finish = command + edit + usageEvent(4, 60) + command + usageEvent(5, 70) + turn + usageEvent(6, 90)
        try writeLog(first, body: start + work + finish)

        let reader = TokenLogReader()
        let before = try await usage([main], reader: reader)
        XCTAssertEqual(before.worktrees[main]?.measurement?.period.total, 94)
        let report = try await usage([main, linked], reader: reader)
        XCTAssertEqual(report.project.covered, 1)
        XCTAssertEqual(report.project.measurement?.period.total, 94)
        XCTAssertEqual(report.worktrees[main]?.measurement?.period.total, 49)
        XCTAssertEqual(report.worktrees[linked]?.measurement?.period.total, 45)
        XCTAssertEqual(report.worktrees[linked]?.sessions.map(\.id), [first])
        XCTAssertEqual(report.worktrees[linked]?.sessions.first?.session.tree, linked)
        let after = try await usage([main], reader: reader)
        XCTAssertNil(after.worktrees[linked])
        XCTAssertEqual(before.project.measurement, after.project.measurement)
    }

    func testTokenReaderIgnoresMisleadingAndAmbiguousPaths() async throws {
        let (main, linked, history) = try repositoryFixture()
        defer { history.close() }
        let failed = completedItem(#"{"type":"CommandExecution","status":"failed","cwd":"\#(linked.root)"}"#)
        let foreign = completedItem(#"{"type":"CommandExecution","status":"completed","cwd":"\#(linked.root)"}"#, thread: second)
        let noise = completedItem(#"{"type":"AgentMessage","status":"completed","cwd":"\#(linked.root)"}"#)
        let traversal = completedItem(#"{"type":"FileChange","status":"completed","changes":{"\#(linked.root)/../x":{}}}"#)
        let mixed = completedItem(#"{"type":"FileChange","status":"completed","changes":{"\#(main.root)/a":{},"\#(linked.root)/b":{}}}"#)
        let edit = completedItem(#"{"type":"FileChange","status":"completed","changes":{"\#(linked.root)/b":{}}}"#)
        let body = logHeader(first, main.root) + failed + foreign + noise + traversal + usageEvent(1, 40)
        try writeLog(first, body: body + edit + usageEvent(2, 50) + mixed + usageEvent(3, 80))
        let report = try await usage([main, linked])
        XCTAssertEqual(report.worktrees[main]?.measurement?.period.total, 74)
        XCTAssertEqual(report.worktrees[linked]?.measurement?.period.total, 10)
    }

    func testCompressedRolloutSharesValidationDeduplicationAndAttribution() async throws {
        let (main, linked, history) = try repositoryFixture()
        defer { history.close() }
        let start = logHeader(first, main.root) + usageEvent(1, 10)
        let original = try writeLog(first, body: start)
        let file = try writeLog(first, body: "", archived: true)
        let compressed = file.appendingPathExtension("zst")
        try FileManager.default.removeItem(at: file)
        let edit = completedItem(#"{"type":"FileChange","status":"completed","changes":{"\#(linked.root)/b":{}}}"#)
        let data = Data((start + String(repeating: "X", count: 400_000) + "\n" + edit + usageEvent(2, 70)).utf8)
        var encoded = Data(count: ZSTD_compressBound(data.count))
        let size = encoded.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { ZSTD_compress(target.baseAddress, target.count, $0.baseAddress, $0.count, 1) }
        }
        XCTAssertEqual(ZSTD_isError(size), 0)
        try encoded.prefix(size).write(to: compressed)
        let reader = TokenLogReader()
        let report = try await usage([main, linked], reader: reader)
        XCTAssertFalse(report.incompleteScan)
        XCTAssertEqual(report.project.measurement?.period.total, 74)
        XCTAssertEqual(report.worktrees[linked]?.measurement?.period.total, 60)
        try encoded.prefix(size - 1).write(to: compressed)
        let truncated = try await usage([main, linked], reader: reader)
        XCTAssertTrue(truncated.incompleteScan)
        XCTAssertEqual(truncated.project.measurement?.period.total, 14)
        try FileManager.default.removeItem(at: original)
        let missing = try await usage([main, linked], reader: reader)
        XCTAssertNil(missing.project.measurement)
    }
}

extension CodexAdapterTests {
    func testParallelTokenScanKeepsLongEnvelopesAndIndependentSessions() async throws {
        let (main, linked, history) = try repositoryFixture()
        defer { history.close() }
        let padding = String(repeating: "x", count: 2048)
        let command = completedItem(#"{"padding":"\#(padding)","type":"CommandExecution","status":"completed","cwd":"\#(linked.root)"}"#)
        let counter = usageEvent(2, 120).replacingOccurrences(of: #""type":"token_count""#,
                                                              with: #""extra":"\#(padding)","type":"token_count""#)
        try writeLog(first, body: logHeader(first, main.root) + usageEvent(1, 80) + command + counter)
        try writeLog(second, body: logHeader(second, main.root) + usageEvent(1, 30))
        let reader = TokenLogReader()
        let sources = try await adapter.tokenSources(in: [main, linked], bindings: [], exclusions: [])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for period in [TokenPeriod.all, .hour, .all] {
            let report = try await reader.report(for: sources, period: period, now: now)
            XCTAssertEqual(report.project.covered, 2)
            XCTAssertEqual(report.project.measurement?.lifetime.total, 158)
            XCTAssertEqual(report.worktrees[linked]?.measurement?.period.total, period == .all ? 40 : 0)
            XCTAssertEqual(report.worktrees[main]?.measurement?.lifetime.total, 118)
            XCTAssertEqual(report.timeline.values.reduce(0, +), period == .all ? 158 : 0)
        }
    }
}
