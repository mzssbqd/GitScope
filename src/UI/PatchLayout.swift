/// A complete unified diff, or its valid prefix when GitScope has truncated the input.
/// Empty layouts ask the caller to display the original patch with its existing paging controls.
struct PatchLayout: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case header, hunk, added, removed, context, note }

    struct Line: Equatable, Sendable {
        let text: String
        let oldNumber: Int?
        let newNumber: Int?
        let kind: Kind
    }

    static let lineLimit = 5_000
    static let lineByteLimit = 32 * 1_024

    let lines: [Line]
    let additions: Int?
    let deletions: Int?
    let exceededLimit: Bool
    var hasHunks: Bool { !lines.isEmpty }

    init(_ text: String, truncated: Bool) {
        var source = text
        do {
            let parsed = try source.withUTF8 { try Self.parse($0, truncated: truncated) }
            lines = parsed.lines
            additions = truncated ? nil : parsed.additions
            deletions = truncated ? nil : parsed.deletions
            exceededLimit = false
        } catch {
            lines = []
            additions = nil
            deletions = nil
            exceededLimit = (error as? Issue) == .limit
        }
    }

    private enum Issue: Error { case unsupported, limit }

    /// Each side advances independently. A zero-length range names the preceding line.
    private struct Cursor {
        var number: Int
        let end: Int

        init(_ token: Substring, sign: Character) throws {
            let parts = token.dropFirst().split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
            guard token.first == sign, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let start = Int(parts[0]), let count = parts.count == 1 ? 1 : Int(parts[1]),
                  start > 0 || count == 0, start <= Int.max - max(1, count) else {
                throw Issue.unsupported
            }
            number = count == 0 ? start + 1 : start
            end = number + count
        }

        mutating func take() throws -> Int {
            guard number < end else { throw Issue.unsupported }
            defer { number += 1 }
            return number
        }
    }

    private struct Hunk {
        var old: Cursor
        var new: Cursor
        var complete: Bool { old.number == old.end && new.number == new.end }

        init(_ text: String) throws {
            let fields = text.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count >= 4, fields[0] == "@@", fields[3] == "@@" else { throw Issue.unsupported }
            old = try Cursor(fields[1], sign: "-")
            new = try Cursor(fields[2], sign: "+")
            guard !complete else { throw Issue.unsupported }
        }
    }

    /// Check sizes before allocating text rows, so a large patch never builds a partial table.
    private static func lineRanges(_ bytes: UnsafeBufferPointer<UInt8>) throws -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        while start < bytes.count {
            guard ranges.count < lineLimit else { throw Issue.limit }
            // Split on LF bytes so CRLF and non-ASCII graphemes cannot change patch syntax.
            let limit = min(bytes.count, start + lineByteLimit + 2)
            let lf = bytes[start..<limit].firstIndex(of: 10) ?? limit
            let end = lf > start && lf < bytes.count && bytes[lf - 1] == 13 ? lf - 1 : lf
            guard end - start <= lineByteLimit else { throw Issue.limit }
            ranges.append(start..<end)
            start = lf + 1
        }
        return ranges
    }

    private static func parse(_ bytes: UnsafeBufferPointer<UInt8>, truncated: Bool) throws
        -> (lines: [Line], additions: Int, deletions: Int) {
        let ranges = try lineRanges(bytes)
        var result: [Line] = []
        result.reserveCapacity(ranges.count)
        var additions = 0, deletions = 0
        var hunk: Hunk?
        var sawHunk = false
        var needsNewFileHeader = false
        var needsHunk = false
        for range in ranges {
            let raw = bytes[range]
            guard !raw.contains(0) else { throw Issue.unsupported }
            let text = String(decoding: raw, as: UTF8.self)
            let kind: Kind
            var oldNumber: Int?, newNumber: Int?
            if raw.first == 92 { // \ No newline at end of file
                guard text == "\\ No newline at end of file", let previous = result.last,
                      previous.oldNumber != nil || previous.newNumber != nil else { throw Issue.unsupported }
                kind = .note
            } else if var current = hunk, !current.complete {
                // Even +++ and --- are payload when they occur inside the declared ranges.
                switch raw.first {
                case 43:
                    newNumber = try current.new.take()
                    additions += 1
                    kind = .added
                case 45:
                    oldNumber = try current.old.take()
                    deletions += 1
                    kind = .removed
                case 32, nil: // Git can suppress the space on a blank context line.
                    oldNumber = try current.old.take()
                    newNumber = try current.new.take()
                    kind = .context
                default: throw Issue.unsupported
                }
                hunk = current
            } else if needsNewFileHeader {
                guard text.hasPrefix("+++ ") else { throw Issue.unsupported }
                needsNewFileHeader = false
                needsHunk = true
                kind = .header
            } else if text.hasPrefix("@@") {
                let next = try Hunk(text)
                if let previous = hunk, next.old.number < previous.old.end || next.new.number < previous.new.end {
                    throw Issue.unsupported
                }
                hunk = next
                sawHunk = true
                needsHunk = false
                kind = .hunk
            } else {
                if needsHunk || text.hasPrefix("diff --cc ") || text.hasPrefix("diff --combined ") ||
                    text.hasPrefix("Binary files ") || text == "GIT binary patch" {
                    throw Issue.unsupported
                }
                if text.hasPrefix("--- ") && sawHunk {
                    needsNewFileHeader = true
                    hunk = nil
                } else if hunk != nil {
                    guard text.hasPrefix("diff --git ") else { throw Issue.unsupported }
                    hunk = nil
                }
                kind = .header
            }
            result.append(Line(text: text, oldNumber: oldNumber, newNumber: newNumber, kind: kind))
        }
        guard sawHunk, truncated || (!needsNewFileHeader && !needsHunk && hunk?.complete != false) else {
            throw Issue.unsupported
        }
        return (result, additions, deletions)
    }
}
