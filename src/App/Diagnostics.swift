import Foundation
import Observation
import ServiceManagement

struct CheckItem: Identifiable {
    var name: String
    var outcome: String
    var ok: Bool
    var id: String { name }
}

extension ScopeModel {
    func inspect() async -> [CheckItem] {
        let started = ProcessInfo.processInfo.systemUptime
        let generation = ledger.generation
        let sample = await reader.sample(force: true, verifyTitle: preferences.verifyTitle)
        let window = sample.window
        let ok = FileManager.default.isExecutableFile(atPath: "/usr/bin/git")
        var checks = [
            CheckItem(name: "系统 Git", outcome: ok ? "可执行" : "未找到命令行工具", ok: ok),
            CheckItem(name: "Codex 桌面端", outcome: window.running ? (window.frontmost ? "在前台" : "在后台") : "未运行",
                      ok: window.running)
        ]
        switch sample.observation.signal {
        case .local:
            checks.append(CheckItem(name: "本地路由", outcome: "已匹配会话元数据", ok: true))
        case .inactive(let reason), .uncertain(let reason):
            checks.append(CheckItem(name: "本地路由", outcome: reason, ok: false))
        }
        if preferences.verifyTitle {
            checks.append(CheckItem(name: "窗口标题", outcome: sample.observation.reason, ok: sample.observation.verified))
        }
        checks.append(CheckItem(name: "本机记录", outcome: storeWarning ?? "版本可读", ok: storeWarning == nil))
        let targets = focus.targets
        if let first = targets.first {
            do {
                let current = try await coordinator.snapshot(first, priority: true)
                checks.append(CheckItem(name: targets.count > 1 ? "首个工作树" : "工作树",
                                        outcome: "身份一致 · " + current.headline, ok: true))
            } catch {
                checks.append(CheckItem(name: "工作树", outcome: error.localizedDescription, ok: false))
            }
        } else {
            checks.append(CheckItem(name: "工作树", outcome: "尚未选择可核对的工作树", ok: false))
        }
        // A readable route and a healthy repository do not prove they belong together.
        // The last foreground selection deliberately survives changes in the background.
        let match: (String, Bool)
        if generation != ledger.generation || targets != focus.targets {
            match = ("检查期间目标已变化，请重新自检。", false)
        } else if targets.isEmpty || !targets.allSatisfy({ focusedSnapshot($0) != nil }) {
            match = ("目标尚未全部确认，请查看菜单栏提示。", false)
        } else if let pinned = library.pinned {
            match = ("处于固定模式，未跟随会话。", targets == [pinned])
        } else if case .local(let latest) = sample.observation.signal, let selected = focus.session {
            if latest.key != selected.key {
                match = ("最近路由与上次选择不同。请返回 Codex 核对。", false)
            } else if latest.cwd != selected.cwd || Set(latest.attachments) != Set(selected.attachments) {
                match = ("工作目录或附件已变化，请刷新并重新确认。", false)
            } else {
                match = ("路由与已识别会话的工作目录和附件一致。", true)
            }
        } else {
            match = ("当前无法核对路由与所选会话。", false)
        }
        checks.append(CheckItem(name: "跟随状态", outcome: match.0, ok: match.1))
        log("本机自检", checks.allSatisfy(\.ok) ? "通过" : "有待确认项",
            (ProcessInfo.processInfo.systemUptime - started) * 1000)
        return checks
    }
}

@MainActor
protocol LoginService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() async throws
}

extension SMAppService: LoginService {}

/// Registration only happens in direct response to a change in the Settings switch.
@MainActor @Observable
final class LoginController {
    let service: any LoginService
    private(set) var status: SMAppService.Status
    private(set) var changing = false
    private(set) var error: String?

    init(_ service: any LoginService) {
        self.service = service
        self.status = service.status
    }

    var enabled: Bool { status == .enabled || status == .requiresApproval }

    func refresh() { status = service.status }

    func set(_ newValue: Bool) async {
        guard !changing && newValue != enabled else { return }
        changing = true
        error = nil
        defer { refresh(); changing = false }
        do {
            if newValue { try service.register() }
            else { try await service.unregister() }
        } catch {
            self.error = "无法更改登录项 · " + error.localizedDescription
        }
    }
}
