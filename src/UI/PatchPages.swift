import Foundation

/// Page very large patches before handing them to TextKit. Never split a UTF-8 scalar.
struct PatchPages: Equatable, Sendable {
    let pages: [String]
    let truncated: Bool
    let layout: PatchLayout
    let comparison: PatchComparison

    init(_ text: String, truncated: Bool, size: Int = 32 * 1024) {
        layout = PatchLayout(text, truncated: truncated)
        comparison = PatchComparison(layout)
        let data = Array(text.utf8)
        var result: [String] = []
        var offset = 0
        while offset < data.count {
            var end = min(offset + max(8, size), data.count)
            if end < data.count {
                let tail = data[(offset + (end - offset) / 2)..<end]
                if let lf = tail.lastIndex(of: 10) { end = lf + 1 }
                while data[end] & 0xc0 == 0x80 { end -= 1 }
            }
            result.append(String(decoding: data[offset..<end], as: UTF8.self))
            offset = end
        }
        pages = result
        self.truncated = truncated
    }

    static func load(git: GitClient, request: DiffRequest) async throws -> Result {
        let diff: GitDiff
        switch request.target {
        case .file(let change):
            diff = try await git.diff(request.tree, file: change, staged: request.staged)
        case .commit(let commit, let file):
            diff = try await git.diff(request.tree, commit: commit, file: file)
        }
        try Task.checkCancellation()
        switch diff {
        case .notice(let message): return .notice(message)
        case .text(let text, let truncated):
            return .patch(PatchPages(text, truncated: truncated))
        }
    }

    enum Result: Sendable {
        case notice(String), patch(PatchPages)
    }
}

enum PatchTarget: Equatable, Sendable {
    case file(FileChange)
    case commit(Commit, CommitFile)

    var title: String {
        switch self {
        case .file(let change): change.displayPath
        case .commit(_, let file): file.displayPath
        }
    }

    var path: String {
        switch self {
        case .file(let change): change.path
        case .commit(_, let file): file.path
        }
    }
}

struct DiffRequest: Equatable, Sendable {
    let tree: Worktree
    let readAt: Date
    let target: PatchTarget
    let staged: Bool

    func samePreview(as other: DiffRequest) -> Bool {
        tree == other.tree && target == other.target && staged == other.staged
    }

    var sourceCode: Bool {
        let ext = (target.path as NSString).pathExtension.lowercased()
        return ["swift", "m", "mm", "h", "c", "cpp", "cc", "hpp", "ts", "tsx", "js", "jsx", "rs",
                "kt", "java", "go", "scala", "dart", "py", "rb", "cs", "php", "sh", "vue"].contains(ext)
    }
}
