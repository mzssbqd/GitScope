import CoreServices
import Foundation

/// FSEvents delivers directory batches on the main queue. It does not read file contents.
@MainActor
final class RepositoryEvents {
    private var stream: FSEventStreamRef?
    private var paths: Set<String> = []
    private var delivery: Task<Void, Never>?
    private var overflow = false
    private var callback: ((Bool) -> Void)?

    @discardableResult
    func follow(_ trees: [Worktree], changed: @escaping (Bool) -> Void) -> Bool {
        let targets = Set(trees.flatMap { [$0.root, $0.gitDir, $0.commonDir] })
        if targets == paths, stream != nil { return true }
        stop()
        guard !targets.isEmpty else { return true }
        paths = targets
        callback = changed
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let options = kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagIgnoreSelf
        let input = Array(targets) as CFArray
        guard let created = FSEventStreamCreate(kCFAllocatorDefault, { _, info, count, _, flags, _ in
            guard let info else { return }
            let mask = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
            let dropped = (0..<count).contains { flags[$0] & UInt32(mask) != 0 }
            MainActor.assumeIsolated {
                Unmanaged<RepositoryEvents>.fromOpaque(info).takeUnretainedValue().enqueue(overflow: dropped)
            }
        }, &context, input, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.12,
            FSEventStreamCreateFlags(options)) else { return false }
        FSEventStreamSetDispatchQueue(created, .main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return false
        }
        stream = created
        return true
    }

    private func enqueue(overflow dropped: Bool) {
        overflow = overflow || dropped
        guard delivery == nil else { return }
        delivery = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self else { return }
            let all = overflow
            overflow = false
            delivery = nil
            callback?(all)
        }
    }

    func stop() {
        delivery?.cancel()
        delivery = nil
        callback = nil
        overflow = false
        paths = []
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }
}
