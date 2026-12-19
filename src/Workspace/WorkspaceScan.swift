import Foundation
import Darwin

struct WorkspaceIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// All checks use canonical path components. The same boundary applies to a saved selection and a fresh scan.
struct WorkspaceScope {
    private static let dependencies: Set<String> = [
        ".git", ".hg", ".svn", ".codex", ".trash", ".cache", ".build", ".swiftpm",
        ".venv", "venv", "__pycache__", ".gradle", ".next", ".nuxt", ".turbo",
        ".pnpm-store", ".yarn", "node_modules", "bower_components", "vendor", "pods",
        "carthage", "deriveddata", "build", "dist", "target", "coverage", "out"
    ]
    private let allowed: [String]?
    private let excluded: Set<String>
    let options: ScanOptions

    init(_ options: ScanOptions) {
        self.options = options
        allowed = options.allowedRoots.isEmpty ? nil : options.allowedRoots.compactMap(Self.canonical)
        excluded = Set(options.excludedNames.map { $0.lowercased() })
    }

    /// Git may retain the physical spelling even after the checkout goes offline.
    static func stablePath(_ path: String) -> String {
        if path.hasPrefix("/private/tmp/") || path.hasPrefix("/private/var/") {
            return String(path.dropFirst(8))
        }
        return path
    }

    static func physical(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0), let buffer = realpath(path, nil) else { return nil }
        defer { free(buffer) }
        return String(validatingUTF8: buffer)
    }

    static func canonical(_ path: String) -> String? {
        guard let resolved = physical(path) else { return nil }
        // Foundation and GitClient collapse macOS /private/var and /private/tmp aliases.
        return URL(fileURLWithPath: resolved, isDirectory: true).resolvingSymlinksInPath().path
    }

    static func contains(_ path: String, in parent: String) -> Bool {
        path == parent || path.hasPrefix(parent == "/" ? "/" : parent + "/")
    }

    /// Git uses directories for ordinary working copies and files for linked trees and submodules.
    static func marker(in path: String) throws -> mode_t? {
        var info = stat()
        guard lstat(path + "/.git", &info) == 0 else {
            if errno == ENOENT { return nil }
            throw WorkspaceIssue("无法检查工作树标记 · \(path)")
        }
        let type = info.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFDIR else {
            throw WorkspaceIssue("已跳过符号链接或特殊文件形式的 .git · \(path)")
        }
        return type
    }

    func directory(_ input: String) throws -> String {
        guard let path = Self.canonical(input) else {
            throw WorkspaceIssue("路径已失效或没有访问权限 · \(input)")
        }
        if let allowed, !allowed.contains(where: { Self.contains(path, in: $0) }) {
            throw WorkspaceIssue("超出允许扫描的位置 · \(path)")
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let parts = url.pathComponents
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard parts.count > 2, !Self.contains(home, in: path),
              !["/private/tmp", "/private/var", "/Users/Shared"].contains(path),
              !(parts.count == 3 && ["Users", "Volumes"].contains(parts[1])) else {
            throw WorkspaceIssue("范围过大，请选择更小的项目目录 · \(path)")
        }
        guard !parts.contains(where: { $0.lowercased() == ".git" || excluded.contains($0.lowercased()) }) else {
            throw WorkspaceIssue("目录已排除 · \(path)")
        }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isVolumeKey, .volumeIsLocalKey])
        guard values.isDirectory == true, FileManager.default.isReadableFile(atPath: path),
              FileManager.default.isExecutableFile(atPath: path) else {
            throw WorkspaceIssue("目录已失效或没有读取权限 · \(path)")
        }
        guard values.isVolume != true, values.volumeIsLocal != false else {
            throw WorkspaceIssue("请从本机卷中选择更小的项目目录 · \(path)")
        }
        return path
    }

    func skipChild(_ name: String) -> Bool {
        let key = name.lowercased()
        return Self.dependencies.contains(key) || excluded.contains(key)
    }
}

/// Directory changes invalidate cached membership, even when a new repository is two levels down.
struct DirectoryStamp: Equatable {
    let path: String
    private let device: dev_t
    private let inode: ino_t
    private let seconds: Int
    private let nanoseconds: Int

    init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { return nil }
        self.path = path
        device = info.st_dev
        inode = info.st_ino
        seconds = info.st_ctimespec.tv_sec
        nanoseconds = info.st_ctimespec.tv_nsec
    }

    var isCurrent: Bool { DirectoryStamp(path) == self }
}

/// Only directories containing a Git marker will spawn Git. A partial scan never proves uniqueness.
struct WorkspaceIndex {
    var paths: [String] = []
    var stamps: [DirectoryStamp] = []
    var warnings: [String] = []

    static func discover(in path: String, scope: WorkspaceScope) throws -> WorkspaceIndex {
        var index = WorkspaceIndex()
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isVolumeKey]
        let requested = Set(keys)
        guard let stamp = DirectoryStamp(path) else {
            throw WorkspaceIssue("目录已更改，请重新扫描 · \(path)")
        }
        index.stamps.append(stamp)
        var enumerationError: String?
        guard let items = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [],
            errorHandler: { url, _ in
                enumerationError = "部分子目录不可读 · \(url.path)"
                return true
            }
        ) else { throw WorkspaceIssue("无法列出目录 · \(path)") }

        var count = 0
        for case let child as URL in items {
            count += 1
            if count.isMultiple(of: 64) { try Task.checkCancellation() }
            if count > 60_000 || index.stamps.count >= 4_096 || index.paths.count >= 128 {
                index.warnings.append("已达扫描上限，结果不完整，请选择更小的项目目录")
                break
            }
            do {
                let values = try child.resourceValues(forKeys: requested)
                guard values.isDirectory == true else { continue }
                if values.isSymbolicLink == true || values.isVolume == true || scope.skipChild(child.lastPathComponent) {
                    items.skipDescendants()
                    continue
                }
                // Asking Finder for package classification on every plain directory is costly.
                if !child.pathExtension.isEmpty, try child.resourceValues(forKeys: [.isPackageKey]).isPackage == true {
                    items.skipDescendants()
                    continue
                }
                guard let stamp = DirectoryStamp(child.path) else {
                    throw WorkspaceIssue("目录在扫描时已更改")
                }
                index.stamps.append(stamp)
                let type = try WorkspaceScope.marker(in: child.path)
                let hasMarker = type != nil
                let bare = !hasMarker && isBareCandidate(child)
                if hasMarker || bare {
                    index.paths.append(child.path)
                    if type == S_IFREG, let stamp = DirectoryStamp(child.path + "/.git") {
                        index.stamps.append(stamp)
                    }
                }
                if items.level >= 3 || bare || (hasMarker && !scope.options.nested) {
                    items.skipDescendants()
                }
            } catch {
                items.skipDescendants()
                if index.warnings.count < 3 {
                    index.warnings.append(error.localizedDescription)
                }
            }
        }
        if let enumerationError { index.warnings.append(enumerationError) }
        return index
    }

    private static func isBareCandidate(_ directory: URL) -> Bool {
        ["HEAD", "objects", "refs"].allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }
}
