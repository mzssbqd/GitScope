import Foundation

extension Bundle {
    /// A separately signed review build can run alongside the installed app.
    var isGitScopeReview: Bool { bundleIdentifier == "local.gitscope.review" }
    var gitScopeName: String { isGitScopeReview ? "GitScope Review" : "GitScope" }
}

struct ProjectGroup: Codable, Equatable, Identifiable, Sendable {
    let directory: String
    var trees: [Worktree]
    var nested: Bool
    var id: String { directory }
    var name: String { URL(fileURLWithPath: directory).lastPathComponent }
}

struct HeadReference: Codable, Equatable, Sendable {
    let tree: Worktree
    let branch: String?
    let hash: String?
    init(_ snapshot: GitSnapshot) {
        tree = snapshot.tree
        branch = snapshot.branch
        hash = snapshot.head
    }
}

struct Visit: Codable, Equatable, Sendable {
    var selection: SessionBinding
    var heads: [HeadReference]
}

/// Only explicit choices are bindings. Previous observations are evidence of a possible handoff.
struct Library: Codable, Equatable, Sendable {
    let version: Int
    var projects: [ProjectGroup] = []
    var bindings: [SessionBinding] = []
    var visits: [Visit] = []
    var pinned: Worktree?
    var allowedRoots: [String] = []
    var excludedNames: [String] = []

    init(version: Int = 1) { self.version = version }

    var options: ScanOptions {
        ScanOptions(allowedRoots: allowedRoots, excludedNames: excludedNames)
    }

    func allows(_ tree: Worktree) -> Bool { allowsPath(tree.root) }

    func allowsPath(_ path: String) -> Bool {
        if !excludedNames.isEmpty {
            let parts = Set(path.split(separator: "/").map { $0.lowercased() })
            if excludedNames.contains(where: { parts.contains($0.lowercased()) }) { return false }
        }
        return allowedRoots.isEmpty || allowedRoots.contains {
            path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/")
        }
    }

    func binding(for key: SessionKey) -> SessionBinding? { bindings.first { $0.key == key } }
    func visit(for key: SessionKey) -> Visit? { visits.first { $0.selection.key == key } }

    mutating func bind(_ session: LocalSession, to trees: [Worktree]) {
        clearBinding(session.key)
        bindings.append(SessionBinding(session: session, trees: trees))
    }

    mutating func clearBinding(_ key: SessionKey) {
        bindings.removeAll { $0.key == key }
        visits.removeAll { $0.selection.key == key }
    }

    mutating func record(_ snapshot: GitSnapshot, session: LocalSession, selection: [Worktree]) {
        let previous = visit(for: session.key)
        var visit: Visit
        if let previous, previous.selection.cwd == session.cwd,
           previous.selection.attachments == session.attachments, previous.selection.trees == selection {
            visit = previous
        } else {
            visit = Visit(selection: SessionBinding(session: session, trees: selection), heads: [])
        }
        let new = HeadReference(snapshot)
        if visit.heads.contains(new), visits.first == visit { return }
        visit.heads.removeAll { $0.tree == snapshot.tree }
        visit.heads.append(new)
        visits.removeAll { $0.selection.key == session.key }
        visits.insert(visit, at: 0)
        if visits.count > 100 { visits.removeLast(visits.count - 100) }
    }

    /// The user can remove a group without filesystem operations, even when it is unavailable.
    mutating func setProject(_ group: ProjectGroup) {
        if let index = projects.firstIndex(where: { $0.id == group.id }) {
            projects[index] = group
        } else {
            projects.append(group)
        }
    }
}

enum StoreError: LocalizedError {
    case incompatible
    case damaged
    var errorDescription: String? {
        switch self {
        case .incompatible: "本机记录版本较新。已保留原文件，本次更改仅在内存中生效。"
        case .damaged: "本机记录无法读取。已保留原文件，本次更改仅在内存中生效。"
        }
    }
}

/// A single serial writer preserves edit order. Invalid data never gets overwritten on launch.
final class LocalStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.gitscope.storage", qos: .utility)
    let file: URL
    private var readOnly = true

    init(directory: URL) { file = directory.appendingPathComponent("library.json") }

    static var applicationDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.gitScopeName, isDirectory: true)
    }

    func load() throws -> Library {
        try queue.sync {
            readOnly = true
            do {
                let data = try Data(contentsOf: file)
                let decoder = JSONDecoder()
                struct Header: Decodable { let version: Int }
                guard try decoder.decode(Header.self, from: data).version == 1 else {
                    throw StoreError.incompatible
                }
                let value = try decoder.decode(Library.self, from: data)
                readOnly = false
                return value
            } catch let error as StoreError {
                throw error
            } catch CocoaError.fileReadNoSuchFile {
                readOnly = false
                return Library()
            } catch {
                throw StoreError.damaged
            }
        }
    }

    func save(_ value: Library, failure: @escaping @Sendable (String) -> Void) {
        queue.async { [self] in
            guard !readOnly else { return }
            do {
                let directory = file.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let data = try JSONEncoder().encode(value)
                try data.write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch {
                failure("无法保存本机记录 · " + error.localizedDescription)
            }
        }
    }

    func flush() { queue.sync {} }
}
