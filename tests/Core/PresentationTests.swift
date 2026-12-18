import XCTest
import ServiceManagement

@MainActor private final class LoginStub: LoginService {
    var status: SMAppService.Status = .notRegistered
    var denied = false
    var changes = 0
    func register() throws {
        changes += 1
        if denied { throw CocoaError(.fileWriteNoPermission) }
        status = .requiresApproval
    }
    func unregister() async throws { changes += 1; status = .notRegistered }
}

final class PresentationTests: XCTestCase {
    @MainActor
    func testPresenceUsesIndependentSwitchesAndSupportsRecoveryFromBothHidden() {
        let settings = Preferences(nil)
        var applied = [AppPresence]()
        settings.onPresenceChange = { applied.append($0) }
        XCTAssertTrue(settings.presence.menuBar)
        XCTAssertTrue(settings.presence.dock)
        settings.presence.menuBar = false
        XCTAssertEqual(settings.presence, AppPresence(menuBar: false, dock: true))
        settings.presence.dock = false
        XCTAssertTrue(settings.presence.bothHidden)
        settings.presence.menuBar = true
        XCTAssertEqual(settings.presence, AppPresence(menuBar: true, dock: false))
        settings.presence = AppPresence()
        settings.presence = AppPresence()
        XCTAssertEqual(applied.count, 4)
        XCTAssertEqual(applied.last, AppPresence())
    }
    @MainActor
    func testLoginRequiresAnExplicitActionAndReportsApprovalOrDenial() async {
        let stub = LoginStub()
        let control = LoginController(stub)
        XCTAssertFalse(control.enabled)
        control.refresh()
        await control.set(false)
        XCTAssertEqual(stub.changes, 0)
        await control.set(true)
        XCTAssertTrue(control.enabled)
        XCTAssertEqual(control.status, .requiresApproval)
        stub.status = .enabled
        control.refresh()
        XCTAssertTrue(control.enabled)
        await control.set(false)
        XCTAssertFalse(control.enabled)
        stub.denied = true
        await control.set(true)
        XCTAssertFalse(control.enabled)
        XCTAssertNotNil(control.error)
        XCTAssertEqual(stub.changes, 3)
    }

    func testPatchPagingNeverCorruptsUnicode() {
        let text = String(repeating: "+状态ツリー🧭\n-🙂 abcdefghij\n", count: 2_000) + String(repeating: "💡", count: 9_999)
        let result = PatchPages(text, truncated: true, size: 241)
        XCTAssertEqual(result.pages.joined(), text)
        XCTAssertTrue(result.pages.allSatisfy { !$0.isEmpty && $0.utf8.count <= 241 })
        XCTAssertTrue(result.truncated)
    }

    func testFilePresentationDistinguishesStatusesAndUnusualPaths() {
        let file = FileChange(rawPath: Data("新\n名称.txt".utf8), originalPath: Data("原\t名称".utf8),
                              index: "R", working: "M")
        XCTAssertEqual(file.displayPath, "原⇥名称 → 新↵名称.txt")
        XCTAssertEqual(file.description, "部分暂存")
        XCTAssertEqual(Upstream.tracking(name: "origin/main", ahead: 2, behind: 3).indicators, " ↑2 ↓3")
        XCTAssertFalse(Upstream.gone("origin/main").text.contains("最新"))
        XCTAssertEqual(Set([Upstream.none.text, Upstream.detached.text, Upstream.unborn.text,
                            Upstream.unknown.text, Upstream.gone("main").text]).count, 5)
    }

    func testShorteningPreservesDistinctSuffix() {
        let title = "应用服务模块-开发环境-分支甲"
        XCTAssertEqual(title.shortened(to: 7), "应用服…分支甲")
        XCTAssertEqual("短".shortened(to: 6), "短")
    }

    func testSameNamedWorktreesExposeContainingFoldersEvenOnTheSameCommit() {
        let main = Worktree(root: "/work/Atlas", gitDir: "/work/Atlas/.git", commonDir: "/work/Atlas/.git")
        let left = Worktree(root: "/trees/1a4e/Atlas", gitDir: main.gitDir + "/worktrees/Atlas", commonDir: main.gitDir)
        let right = Worktree(root: "/trees/29b0/Atlas", gitDir: main.gitDir + "/worktrees/Atlas1", commonDir: main.gitDir)
        XCTAssertEqual(main.displayName, "Atlas")
        XCTAssertEqual(left.displayName, "Atlas · 1a4e")
        XCTAssertEqual(right.displayName, "Atlas · 29b0")
        XCTAssertEqual(left.relativeName(to: main.root), "…/1a4e/Atlas")
        XCTAssertEqual(right.relativeName(to: "/trees"), "29b0/Atlas")
        XCTAssertEqual(main.relativeName(to: "/work/Atlas/src"), "Atlas")
    }

    @MainActor
    func testDiagnosticRecordCapAndAnonymity() {
        var log = DiagnosticLog()
        let key = SessionKey(profile: "private owner", id: "private thread")
        let session = LocalSession(key: key, cwd: "/private/sensitiveWorkspace", name: "private name", attachments: [])
        let tree = Worktree(root: "/private/sensitiveWorkspace", gitDir: "sensitiveMeta", commonDir: "sensitiveMeta")
        let focus = Focus(phase: .ready, mode: .current, session: session, targets: [tree])
        for i in 0...120 {
            log.append(window: WindowEvidence(running: true, frontmost: true, count: 1, title: "private window"),
                       focus: focus, category: "本地路由", outcome: "已确认", milliseconds: Double(i))
        }
        XCTAssertEqual(log.events.count, 100)
        XCTAssertEqual(log.events.last?.milliseconds, 21)
        XCTAssertEqual(log.events.first?.session, 1)
        XCTAssertEqual(log.events.first?.tree, 1)
        XCTAssertFalse(String(describing: log.events).contains("private"))
        XCTAssertFalse(String(describing: log.events).contains("sensitive"))
    }
}
