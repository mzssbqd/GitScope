import Foundation

struct ActivityCheckout: Equatable, Sendable {
    let tree: Worktree
    let listing: TreeListing
    let timeline: BranchTimeline
    var target: ActivityTarget { ActivityTarget(tree: tree, branch: ActivityBranch(listing.branch)) }
}

struct ActivityTarget: Hashable, Sendable, Identifiable {
    let tree: Worktree
    let branch: ActivityBranch
    var id: Self { self }
}

struct SessionFile: Equatable, Sendable, Identifiable {
    let path: String
    let date: Date
    var id: Data { Data(path.utf8) }
}

/// A command running in a checkout is evidence of use, never of a write.
/// Only completed file-change items contribute to file and daily edit counts.
struct SessionLink: Equatable, Sendable, Identifiable {
    enum Evidence: Int, Sendable {
        case associated, command, edited
    }

    let target: ActivityTarget
    let evidence: Evidence
    let date: Date
    let recentlyActive: Bool
    let files: [SessionFile]
    let dailyEdits: [Date: Int]
    var id: ActivityTarget { target }

    func date(for file: Data?) -> Date? {
        guard let file else { return date }
        return files.first { $0.id == file }?.date
    }
}

struct SessionEntry: Equatable, Sendable, Identifiable {
    let key: SessionKey
    let name: String
    let running: Bool
    let links: [SessionLink]
    var id: SessionKey { key }
    var latest: Date { links.first?.date ?? .distantPast }
    var fileCount: Int { links.reduce(0) { $0 + $1.files.count } }
}

struct SessionActivity: Equatable, Sendable {
    var sessions: [SessionEntry] = []
    var historyAvailable = true
    var limited = false

    struct Match {
        let session: SessionEntry
        let link: SessionLink
        let date: Date
    }

    /// Sort each worktree by its own evidence, not by activity in sibling checkouts.
    func matches(_ target: ActivityTarget, file: Data? = nil) -> [Match] {
        sessions.compactMap { entry -> Match? in
            guard let link = entry.links.first(where: { $0.target == target }),
                  let date = link.date(for: file) else { return nil }
            return Match(session: entry, link: link, date: date)
        }.sorted {
            if file == nil && $0.link.recentlyActive != $1.link.recentlyActive { return $0.link.recentlyActive }
            if $0.link.evidence != $1.link.evidence { return $0.link.evidence.rawValue > $1.link.evidence.rawValue }
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.session.id.id < $1.session.id.id
        }
    }
}
