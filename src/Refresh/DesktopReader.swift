import Foundation

struct DesktopReading: Sendable {
    let window: WindowEvidence
    let observation: SessionObservation
    let duration: Double
    var transient = false
}

protocol DesktopReadingSource: Sendable {
    func makeActivityReader() -> CodexAdapter?
    func sample(force: Bool, verifyTitle: Bool) async -> DesktopReading
    func workingSessions(in tree: Worktree, anchor: LocalSession, bindings: [SessionBinding]) async throws -> Int
}

extension DesktopReadingSource {
    func makeActivityReader() -> CodexAdapter? { nil }
}

actor DesktopReader: DesktopReadingSource {
    private let home: URL
    // Historical scans have their own actor and connection so focus sampling stays responsive.
    nonisolated func makeActivityReader() -> CodexAdapter? { CodexAdapter(home: home) }

    private let metadata: CodexAdapter
    private let windows = CodexWindow()
    private var foreground = false
    private let windowOverride: WindowEvidence?

    init(home: URL, windowOverride: WindowEvidence? = nil) {
        self.home = home
        metadata = CodexAdapter(home: home)
        self.windowOverride = windowOverride
    }

    func workingSessions(in tree: Worktree, anchor: LocalSession, bindings: [SessionBinding]) async throws -> Int {
        try await metadata.workingSessions(in: tree, anchor: anchor, bindings: bindings)
    }

    func sample(force: Bool, verifyTitle: Bool) async -> DesktopReading {
        let window: WindowEvidence
        if let windowOverride { window = windowOverride }
        else { window = await windows.capture(verifyTitle: verifyTitle) }
        let begin = ProcessInfo.processInfo.systemUptime
        let observation: SessionObservation
        var transient = false
        do {
            observation = try await metadata.read(force: force || (!foreground && window.frontmost),
                                                  window: window, verifyTitle: verifyTitle)
        } catch {
            transient = (error as? CodexReadError) == .busy || (error as? CodexReadError) == .transitioning
            observation = .uncertain(error.localizedDescription)
        }
        foreground = window.frontmost
        return DesktopReading(window: window, observation: observation,
                              duration: (ProcessInfo.processInfo.systemUptime - begin) * 1000,
                              transient: transient)
    }
}

enum FocusMode: String {
    case current = "当前会话"
    case recent = "最近会话"
    case last = "上次会话"
    case fixed = "已固定"
    case idle = "跟随会话"
}

enum FocusPhase: Equatable {
    case identifying
    case ready
    case choice
    case unavailable
    case inactive
}

struct Focus: Equatable {
    var phase: FocusPhase = .identifying
    var mode: FocusMode = .idle
    var session: LocalSession?
    var targets: [Worktree] = []
    var candidates: [Worktree] = []
    var reason = "正在识别本地会话…"
    var evidence = ""
}

struct DiagnosticEvent: Identifiable {
    let id = UUID()
    let elapsed: Double
    let foreground: Bool
    let windows: Int?
    let session: Int?
    let tree: Int?
    let category: String
    let outcome: String
    let milliseconds: Double
}

/// Entries contain only process-local ordinals and controlled labels. No title, path or UUID is exported.
struct DiagnosticLog {
    private let start = ProcessInfo.processInfo.systemUptime
    private(set) var events: [DiagnosticEvent] = []
    private var sessions: [SessionKey: Int] = [:]
    private var trees: [Worktree: Int] = [:]
    private var sessionNumber = 0
    private var treeNumber = 0

    mutating func append(window: WindowEvidence?, focus: Focus, category: String, outcome: String,
                         milliseconds: Double, target: Worktree? = nil) {
        let key = focus.session?.key
        if let key, sessions[key] == nil {
            sessionNumber += 1
            if sessions.count >= 200 { sessions.removeAll() }
            sessions[key] = sessionNumber
        }
        let tree = target ?? focus.targets.first
        if let tree, trees[tree] == nil {
            treeNumber += 1
            if trees.count >= 200 { trees.removeAll() }
            trees[tree] = treeNumber
        }
        events.insert(DiagnosticEvent(elapsed: ProcessInfo.processInfo.systemUptime - start,
                                      foreground: window?.frontmost == true, windows: window?.count,
                                      session: key.flatMap { sessions[$0] }, tree: tree.flatMap { trees[$0] },
                                      category: category, outcome: outcome, milliseconds: milliseconds), at: 0)
        if events.count > 100 { events.removeLast() }
    }
}
