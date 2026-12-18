import Foundation

enum GitParser {
    static func validHash(_ text: String) -> Bool {
        (text.utf8.count == 40 || text.utf8.count == 64) &&
            text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    struct Status {
        let branch: String?
        let head: String?
        let upstream: Upstream
        let files: [FileChange]
        let stash: Int
    }

    /// Only the metadata portion of a record uses spaces. Paths can contain a
    /// leading space, tabs, newlines and bytes that are not valid UTF-8.
    static func status(_ data: Data) throws -> Status {
        let malformed = GitReadError.malformed("status")
        var records = NULRecords(data, command: "status")
        var oid: String?, headName: String?, upstreamName: String?
        var ahead: Int?, behind: Int?, stash = 0, hasCounts = false
        var files: [FileChange] = []
        var positions: [Data: Int] = [:]
        var hasConflicts = false

        while let record = try records.next() {
            guard record.count >= 2, record[record.startIndex + 1] == 32 else { throw malformed }
            let change: FileChange
            switch record.first {
            case 35: // # header
                let header = record.dropFirst(2).split(separator: 32, maxSplits: 1)
                guard let key = header.first else { throw malformed }
                let value = header.count == 2 ? String(decoding: header[1], as: UTF8.self) : ""
                switch String(decoding: key, as: UTF8.self) {
                case "branch.oid": oid = value
                case "branch.head": headName = value
                case "branch.upstream":
                    guard !value.isEmpty else { throw malformed }
                    upstreamName = value
                case "branch.ab":
                    hasCounts = true
                    let counts = value.split(separator: " ")
                    guard counts.count == 2, counts[0].first == "+", counts[1].first == "-" else {
                        throw malformed
                    }
                    ahead = Int(counts[0].dropFirst())
                    behind = Int(counts[1].dropFirst())
                case "stash":
                    guard let count = Int(value), count >= 0 else { throw malformed }
                    stash = count
                default: break // Porcelain v2 permits additional headers.
                }
                continue
            case 33: continue // ! ignored
            case 63: // ? untracked
                change = FileChange(rawPath: Data(record.dropFirst(2)), index: "?", working: "?")
            case 49, 50, 117: // 1 ordinary, 2 rename or copy, u conflict
                let splitCount = record.first == 49 ? 8 : (record.first == 50 ? 9 : 10)
                let fields = record.split(separator: 32, maxSplits: splitCount, omittingEmptySubsequences: false)
                guard fields.count == splitCount + 1, fields[1].count == 2, fields[2].count == 4,
                      let x = fields[1].first, let y = fields[1].last,
                      ".MTADRCU".utf8.contains(x), ".MTADRCU".utf8.contains(y) else { throw malformed }
                var original: Data?
                if record.first == 50 {
                    guard let source = try records.next(), !source.isEmpty else { throw malformed }
                    original = Data(source)
                }
                let sub = String(decoding: fields[2], as: UTF8.self)
                guard sub == "N..." || sub.hasPrefix("S") else { throw malformed }
                change = FileChange(
                    rawPath: Data(fields[splitCount]), originalPath: original,
                    index: String(UnicodeScalar(x)), working: String(UnicodeScalar(y)),
                    submodule: sub.hasPrefix("S") ? sub : nil
                )
                if record.first == 117 {
                    guard change.conflict else { throw malformed }
                    hasConflicts = true
                }
            default: throw malformed
            }
            guard !change.rawPath.isEmpty else { throw malformed }

            // A removal staged with "git rm --cached" may coexist with an
            // untracked file of exactly the same name. Count that path once.
            if let previous = positions[change.rawPath] {
                guard files[previous].untracked != change.untracked else { throw malformed }
                if !change.untracked { files[previous] = change }
                files[previous].alsoUntracked = true
            } else {
                positions[change.rawPath] = files.count
                files.append(change)
            }
        }
        guard let oid, let headName, !headName.isEmpty,
              oid == "(initial)" || validHash(oid) else { throw malformed }
        let head = oid == "(initial)" ? nil : oid
        let branch = headName == "(detached)" || headName == "(unknown)" ? nil : headName
        let upstream: Upstream
        if head == nil { upstream = .unborn }
        else if headName == "(unknown)" { upstream = .unknown }
        else if branch == nil { upstream = .detached }
        else if let name = upstreamName {
            if let ahead, let behind, ahead >= 0, behind >= 0 {
                upstream = .tracking(name: name, ahead: ahead, behind: behind)
            } else if !hasCounts {
                // With --ahead-behind, a missing tracking ref has a name but no branch.ab.
                upstream = .gone(name)
            } else {
                upstream = .unknown
            }
        } else { upstream = .none }
        if hasConflicts { files = files.filter(\.conflict) + files.filter { !$0.conflict } }
        return Status(branch: branch, head: head, upstream: upstream, files: files, stash: stash)
    }

    static func history(_ data: Data) throws -> [Commit] {
        let malformed = GitReadError.malformed("log")
        var records = NULRecords(data, command: "log")
        var commits: [Commit] = []
        while let rawHash = try records.next() {
            let hash = String(decoding: rawHash, as: UTF8.self)
            guard validHash(hash), let rawParents = try records.next(), let author = try records.next(),
                  let time = try records.next(), let timestamp = Int64(String(decoding: time, as: UTF8.self)),
                  let subject = try records.next(), let decorations = try records.next() else { throw malformed }
            let parents = rawParents.split(separator: 32).map { String(decoding: $0, as: UTF8.self) }
            guard parents.allSatisfy(validHash) else { throw malformed }
            let refs = decorations.split(separator: 31).compactMap { raw -> String? in
                let name = String(decoding: raw, as: UTF8.self)
                guard name.hasPrefix("refs/heads/") || name.hasPrefix("refs/tags/") ||
                      name.hasPrefix("refs/remotes/") else { return nil }
                return name
            }
            commits.append(Commit(hash: hash, parents: parents, author: String(decoding: author, as: UTF8.self),
                                  date: Date(timeIntervalSince1970: TimeInterval(timestamp)),
                                  subject: String(decoding: subject, as: UTF8.self), refs: refs))
        }
        return commits
    }

    static func commitDetails(_ output: GitOutput, expectedHash: String) throws -> CommitDetails {
        let malformed = GitReadError.malformed("log")
        var records = NULRecords(output.bytes, command: "log")
        guard let hash = try records.next(), hash.elementsEqual(expectedHash.utf8) else { throw malformed }
        let message: Data
        if let end = records.remaining.firstIndex(of: 0) {
            message = records.remaining[..<end]
            records.remaining = records.remaining[(end + 1)...]
        } else {
            guard output.truncated else { throw malformed }
            message = records.remaining
            records.remaining = Data()
        }
        let (body, clipped) = commitBody(message)
        var truncated = output.truncated || clipped
        var files: [CommitFile] = []

        // Git inserts one newline between the NUL-terminated message and
        // the first numstat record. Subsequent newlines may belong to filenames.
        if !records.remaining.isEmpty {
            guard records.remaining.first == 10 else { throw malformed }
            records.remaining = records.remaining.dropFirst()
        }
        if output.truncated, records.remaining.last != 0 {
            if let last = records.remaining.lastIndex(of: 0) {
                records.remaining = records.remaining[...last]
            } else { records.remaining = Data() }
        }
        while let row = try records.next() {
            if files.count == 2_000 { truncated = true; break }
            if files.count.isMultiple(of: 128) { try Task.checkCancellation() }
            let fields = row.split(separator: 9, maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { throw malformed }
            let added: Int?, removed: Int?
            if fields[0].elementsEqual("-".utf8) && fields[1].elementsEqual("-".utf8) {
                added = nil
                removed = nil
            } else {
                guard let a = Int(String(decoding: fields[0], as: UTF8.self)), a >= 0,
                      let d = Int(String(decoding: fields[1], as: UTF8.self)), d >= 0 else { throw malformed }
                added = a
                removed = d
            }
            let path: Data
            var original: String?
            if fields[2].isEmpty {
                // A rename carries two more NUL-terminated paths. Never expose half a rename.
                guard let from = try records.next(), let to = try records.next() else {
                    if output.truncated { break }
                    throw malformed
                }
                guard !from.isEmpty, !to.isEmpty else { throw malformed }
                original = String(decoding: from, as: UTF8.self)
                path = to
            } else { path = fields[2] }
            files.append(CommitFile(path: String(decoding: path, as: UTF8.self),
                                    additions: added, deletions: removed, originalPath: original))
        }
        return CommitDetails(body: body, files: files, truncated: truncated)
    }

    private static func commitBody(_ message: Data) -> (String, Bool) {
        guard let firstLine = message.firstIndex(of: 10) else { return ("", false) }
        var body = message[(firstLine + 1)...].drop { $0 == 10 || $0 == 13 }
        // %B normally ends with a newline. A body that fits exactly is complete.
        guard let last = body.lastIndex(where: { $0 != 10 && $0 != 13 }) else { return ("", false) }
        body = body[...last]
        let limit = 32 * 1024
        let truncated = body.count > limit
        if truncated {
            var end = body.startIndex + limit
            while end > body.startIndex && body[end] & 0xc0 == 0x80 { end -= 1 }
            body = body[..<end]
        }
        return (String(decoding: body, as: UTF8.self), truncated)
    }

    static func worktrees(_ data: Data) throws -> [TreeListing] {
        let malformed = GitReadError.malformed("worktree")
        var records = NULRecords(data, command: "worktree")
        var result: [TreeListing] = []
        while let row = try records.next() {
            guard row.starts(with: "worktree /".utf8),
                  let path = String(data: row.dropFirst(9), encoding: .utf8) else { throw malformed }
            var head: String?, branch: String?
            var bare = false, locked = false, prunable = false
            while true {
                guard let field = try records.next() else { throw malformed }
                if field.isEmpty { break }
                let entry = field.split(separator: 32, maxSplits: 1)
                guard let key = entry.first else { throw malformed }
                switch String(decoding: key, as: UTF8.self) {
                case "bare": bare = true
                case "locked": locked = true
                case "prunable": prunable = true
                case "HEAD":
                    guard entry.count == 2, let value = String(data: entry[1], encoding: .utf8),
                          validHash(value) else { throw malformed }
                    if !value.allSatisfy({ $0 == "0" }) { head = value }
                case "branch":
                    guard entry.count == 2, entry[1].starts(with: "refs/heads/".utf8) else { throw malformed }
                    branch = String(decoding: entry[1].dropFirst(11), as: UTF8.self)
                default: break
                }
            }
            result.append(TreeListing(path: path, head: head, branch: branch, locked: locked,
                                      prunable: prunable, bare: bare))
        }
        guard !result.isEmpty else { throw malformed }
        return result
    }

    /// A final NUL is required. A truncated stream cannot represent a clean repository.
    private struct NULRecords {
        var remaining: Data
        let command: String

        init(_ data: Data, command: String) {
            remaining = data
            self.command = command
        }

        mutating func next() throws -> Data? {
            if remaining.isEmpty { return nil }
            guard let end = remaining.firstIndex(of: 0) else { throw GitReadError.malformed(command) }
            let row = remaining[..<end]
            remaining = remaining[(end + 1)...]
            return row
        }
    }
}
