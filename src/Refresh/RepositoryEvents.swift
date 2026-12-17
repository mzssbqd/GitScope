import CoreServices
import Foundation

enum RepositoryChange: Equatable, Sendable {
    case refresh(Set<Worktree>)
    case revalidate
}

/// FSEvents returns directory paths. Index each root once, so a burst in a
/// large project never has to compare every event with every known checkout.
struct RepositoryWatchIndex: Sendable {
    private var owners: [String: Set<Worktree>] = [:]
    let count: Int

    init(_ trees: Set<Worktree>) {
        count = trees.count
        let roots = Dictionary(grouping: trees, by: { Self.normalized($0.root) })
        for tree in trees {
            // A selected submodule can also change its parent repository's status.
            var affected: Set<Worktree> = [tree]
            var cursor = Self.normalized(tree.root)[...]
            while let slash = cursor.lastIndex(of: "/") {
                cursor = cursor[..<slash]
                if let parents = roots[String(cursor)] { affected.formUnion(parents) }
            }
            for path in [tree.root, tree.gitDir, tree.commonDir] {
                owners[Self.normalized(path), default: []].formUnion(affected)
            }
        }
    }

    var paths: [String] { Array(owners.keys) }

    func affected(by path: String) -> Set<Worktree> {
        // The nearest registered Git directory identifies private worktree
        // metadata. Shared refs map to every checkout of that repository.
        var cursor = Self.normalized(path)[...]
        while !cursor.isEmpty {
            if let matches = owners[String(cursor)] { return matches }
            guard let slash = cursor.lastIndex(of: "/") else { break }
            cursor = cursor[..<slash]
        }
        return []
    }

    private static func normalized(_ path: String) -> String {
        // A removed directory cannot be canonicalized via realpath. Use the
        // same two macOS aliases as Foundation without touching the filesystem.
        if path.hasPrefix("/private/var/") || path.hasPrefix("/private/tmp/") {
            return String(path.dropFirst(8))
        }
        return path
    }
}

/// The stream retains this immutable context while callbacks are queued.
/// The serial dispatch queue processes and discards raw paths.
private final class RepositoryEventSource {
    let index: RepositoryWatchIndex
    let send: @Sendable (RepositoryChange) -> Void

    init(_ trees: Set<Worktree>, send: @escaping @Sendable (RepositoryChange) -> Void) {
        index = RepositoryWatchIndex(trees)
        self.send = send
    }

    func receive(_ count: Int, paths: UnsafeMutableRawPointer, flags: UnsafePointer<FSEventStreamEventFlags>) {
        let mask = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagEventIdsWrapped
        let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
        var affected = Set<Worktree>()
        for i in 0..<count {
            if flags[i] & UInt32(mask) != 0 { send(.revalidate); return }
            if affected.count == index.count { continue }
            guard let path = String(validatingUTF8: names[i]) else { send(.revalidate); return }
            affected.formUnion(index.affected(by: path))
        }
        if !affected.isEmpty { send(.refresh(affected)) }
    }
}

private final class RepositoryStream {
    private let raw: FSEventStreamRef
    private static let queue = DispatchQueue(label: "local.gitscope.repository-events", qos: .utility)

    init?(_ source: RepositoryEventSource) {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(source).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<RepositoryEventSource>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in
                if let pointer { Unmanaged<RepositoryEventSource>.fromOpaque(pointer).release() }
            },
            copyDescription: nil
        )
        let options = kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagIgnoreSelf
        let input = source.index.paths as CFArray
        let created = withExtendedLifetime(source) {
            FSEventStreamCreate(kCFAllocatorDefault, { _, info, count, paths, flags, _ in
                guard let info else { return }
                let source = Unmanaged<RepositoryEventSource>.fromOpaque(info).takeUnretainedValue()
                source.receive(count, paths: paths, flags: flags)
            }, &context, input, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.12,
                FSEventStreamCreateFlags(options))
        }
        guard let created else { return nil }
        FSEventStreamSetDispatchQueue(created, Self.queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return nil
        }
        raw = created
    }

    deinit {
        FSEventStreamStop(raw)
        FSEventStreamInvalidate(raw)
        FSEventStreamRelease(raw)
    }
}

@MainActor
final class RepositoryEvents {
    private var stream: RepositoryStream?
    private var targets = Set<Worktree>()
    private var generation: UInt64 = 0
    private var delivery: Task<Void, Never>?
    private var pending = Set<Worktree>()
    private var overflow = false
    private var quietAt = ContinuousClock.now
    private var callback: ((RepositoryChange) -> Void)?

    @discardableResult
    func follow(_ trees: [Worktree], changed: @escaping (RepositoryChange) -> Void) -> Bool {
        let next = Set(trees)
        if next == targets, stream != nil { callback = changed; return true }
        stop()
        guard !next.isEmpty else { return true }
        let version = generation
        let source = RepositoryEventSource(next) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, generation == version else { return }
                enqueue(event)
            }
        }
        guard let stream = RepositoryStream(source) else { return false }
        self.stream = stream
        targets = next
        callback = changed
        return true
    }

    private func enqueue(_ event: RepositoryChange) {
        switch event {
        case .refresh(let trees): pending.formUnion(trees)
        case .revalidate: overflow = true
        }
        // Coalesce until 180 ms of quiet after the stream's 120 ms latency.
        // A continuously writing build still gets a refresh at least once per second.
        quietAt = .now + .milliseconds(180)
        guard delivery == nil else { return }
        let deadline = ContinuousClock.now + .milliseconds(850)
        delivery = Task { [weak self] in
            while let next = self?.quietAt {
                let due = min(next, deadline)
                if due <= .now { break }
                do { try await Task.sleep(until: due, clock: .continuous) }
                catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            let change: RepositoryChange = overflow ? .revalidate : .refresh(pending)
            pending.removeAll(keepingCapacity: true)
            overflow = false
            delivery = nil
            callback?(change)
        }
    }

    func stop() {
        generation &+= 1
        delivery?.cancel()
        delivery = nil
        callback = nil
        pending.removeAll()
        overflow = false
        targets.removeAll()
        stream = nil
    }
}
