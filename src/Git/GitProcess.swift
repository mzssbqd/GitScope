import Darwin
import Foundation

enum GitReadError: LocalizedError, Equatable {
    case identityChanged
    case invalidPath
    case denied
    case untrusted
    case externalFilter
    case unsafeSubmodule
    case unavailable
    case malformed(String)
    case failed(String, Int32)
    case timeout(String)
    case outputLimit(String)
    case incomplete

    var errorDescription: String? {
        switch self {
        case .identityChanged: return "工作树路径已失效或对应的 Git 目录已变化，请重新确认。"
        case .invalidPath: return "目录不存在、无法读取或路径格式不受支持。"
        case .denied: return "没有读取此目录的权限，请检查文件与文件夹访问权限。"
        case .untrusted: return "Git 未信任此仓库的所有者，请先确认目录归属。"
        case .externalFilter: return "此仓库配置了外部文件过滤器。为避免执行外部程序，已暂停状态与差异读取。"
        case .unsafeSubmodule: return "无法安全验证子模块目录，请检查子模块路径和配置。"
        case .unavailable: return "系统 Git 无法启动，请检查本机命令行工具。"
        case .malformed(let command): return "无法识别 git \(command) 的输出。"
        case .failed(let command, let status): return "git \(command) 读取失败（退出码 \(status)），请检查仓库并重试。"
        case .timeout(let command): return "git \(command) 读取超时，请稍后刷新。"
        case .outputLimit(let command): return "git \(command) 返回的数据过大，已停止本次读取。"
        case .incomplete: return "Git 报告部分目录或文件无法读取，无法确认完整状态。"
        }
    }
}

struct GitOutput {
    let bytes: Data
    let status: Int32
    let truncated: Bool
    let diagnostics: Data

    /// Never display raw stderr. It may contain repository content or a credential-bearing URL.
    func failure(_ command: String) -> GitReadError {
        let text = String(decoding: diagnostics, as: UTF8.self).lowercased()
        if text.contains("permission denied") || text.contains("operation not permitted") { return .denied }
        if text.contains("dubious ownership") { return .untrusted }
        return .failed(command, status)
    }
}

/// All scans, refreshes and detail reads share the same two process slots.
/// Blocking pipe I/O runs on these workers, outside Swift's cooperative executor.
enum GitProcess {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "GitScope.Git"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private static let count = InvocationCount()

    static var commandCount: UInt64 { count.value }

    static func run(
        in directory: String, tree: Worktree? = nil, _ arguments: [String],
        accepting statuses: Set<Int32> = [0], limit: Int = 24 * 1024 * 1024,
        truncate: Bool = false, timeout: TimeInterval = 15
    ) async throws -> GitOutput {
        try Task.checkCancellation()
        let token = Cancellation()
        let priority = Task.currentPriority
        return try await withTaskCancellationHandler {
            let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<GitOutput, Error>) in
                let operation = BlockOperation {
                    continuation.resume(with: Result {
                        try execute(directory, tree, arguments, statuses, limit, truncate, timeout, token)
                    })
                }
                if priority >= .userInitiated { operation.queuePriority = .high }
                if priority <= .utility { operation.queuePriority = .low }
                queue.addOperation(operation)
            }
            try Task.checkCancellation()
            return result
        } onCancel: {
            token.cancel()
        }
    }

    private static func execute(
        _ directory: String, _ tree: Worktree?, _ arguments: [String], _ statuses: Set<Int32>,
        _ limit: Int, _ truncate: Bool, _ timeout: TimeInterval, _ token: Cancellation
    ) throws -> GitOutput {
        try token.check()
        let command = arguments[0]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        // Start from an allowlist. In particular, inherited GIT_DIR, GIT_INDEX_FILE,
        // GIT_CONFIG_* overrides, trace paths and prompts cannot redirect a read.
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": FileManager.default.temporaryDirectory.path,
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0",
            "GIT_ALLOW_PROTOCOL": "", "GIT_NO_LAZY_FETCH": "1", "GIT_ATTR_NOSYSTEM": "1"
        ]
        var prefix = [
            "--no-optional-locks", "--no-lazy-fetch", "--no-replace-objects",
            "--literal-pathspecs", "--no-pager", "-C", directory,
            "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
            "-c", "maintenance.auto=false", "-c", "gc.auto=0",
            "-c", "protocol.allow=never", "-c", "core.quotePath=false",
            "-c", "log.showSignature=false", "-c", "diff.autoRefreshIndex=false"
        ]
        if let tree {
            // Do not let Git rediscover a parent repository if this worktree disappears.
            prefix.append("--git-dir=\(tree.gitDir)")
            if !tree.isBare { prefix.append("--work-tree=\(tree.root)") }
        }
        process.arguments = prefix + arguments
        process.standardInput = FileHandle.nullDevice
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { throw GitReadError.unavailable }
        count.increment()

        let deadline = DispatchTime.now() + timeout
        var channels = [output, errors].map {
            pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        }
        var buffers = [Data(), Data()]
        var wasTruncated = false
        func check() throws {
            try token.check()
            if DispatchTime.now() >= deadline { throw GitReadError.timeout(command) }
        }
        do {
            // Read stdout and stderr concurrently. Even past the display limit,
            // drain both descriptors so a large diff cannot block the child.
            var scratch = [UInt8](repeating: 0, count: 64 * 1024)
            while channels[0].fd >= 0 || channels[1].fd >= 0 {
                try check()
                let ready = Darwin.poll(&channels, 2, 50)
                if ready < 0 && errno == EINTR { continue }
                if ready < 0 { throw GitReadError.incomplete }
                for i in 0..<2 where channels[i].fd >= 0 && channels[i].revents != 0 {
                    let size = scratch.withUnsafeMutableBytes {
                        Darwin.read(channels[i].fd, $0.baseAddress, $0.count)
                    }
                    if size < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                    if size < 0 { throw GitReadError.incomplete }
                    if size == 0 {
                        channels[i].fd = -1
                        continue
                    }
                    let available = (i == 0 ? limit : 16 * 1024) - buffers[i].count
                    if i == 0 && size > available {
                        guard truncate else { throw GitReadError.outputLimit(command) }
                        wasTruncated = true
                    }
                    if available > 0 { buffers[i].append(scratch, count: min(available, size)) }
                }
            }
            while exited.wait(timeout: .now() + .milliseconds(50)) == .timedOut { try check() }
        } catch {
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            _ = exited.wait(timeout: .now() + .seconds(1))
            throw error
        }
        let result = GitOutput(bytes: buffers[0], status: process.terminationStatus,
                               truncated: wasTruncated, diagnostics: buffers[1])
        guard process.terminationReason == .exit, statuses.contains(result.status) else {
            throw result.failure(command)
        }
        return result
    }

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        func check() throws {
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }
    }

    private final class InvocationCount: @unchecked Sendable {
        private let lock = NSLock()
        private var number: UInt64 = 0
        var value: UInt64 { lock.withLock { number } }
        func increment() { lock.withLock { number &+= 1 } }
    }
}
