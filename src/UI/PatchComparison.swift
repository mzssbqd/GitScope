import Foundation

/// Both presentations index the same source lines. An empty side of a split
/// row is a layout spacer. It has no line number and no corresponding code.
struct PatchComparison: Equatable, Sendable {
    struct Line: Equatable, Sendable {
        let kind: PatchLayout.Kind
        let text: String
        let old: Int?
        let new: Int?
        var marks: [NSRange] = []
        var missingNewline = false
    }

    struct Pair: Equatable, Sendable {
        let before: Int?
        let after: Int?
    }

    struct Block: Equatable, Sendable {
        let unified: Range<Int>
        let split: Range<Int>
        let removed: Int
        let added: Int

        func rows(split splitMode: Bool) -> Range<Int> { splitMode ? split : unified }
    }

    private(set) var lines = [Line]()
    private(set) var pairs = [Pair]()
    private(set) var blocks = [Block]()

    init(_ layout: PatchLayout) {
        var pending = 0
        var additions = 0
        var budget = 1_000_000
        for item in layout.lines {
            if item.kind == .note {
                if !lines.isEmpty { lines[lines.count - 1].missingNewline = true }
                continue
            }
            if item.kind == .added || (item.kind == .removed && additions == 0) {
                if item.kind == .added { additions += 1 }
                lines.append(Self.code(item))
                continue
            }
            if pending < lines.count {
                align(pending, additions: additions, budget: &budget)
                additions = 0
                pending = lines.count
            }
            switch item.kind {
            case .removed:
                lines.append(Self.code(item))
                continue
            case .header, .note, .added:
                continue
            case .hunk:
                let section = item.text.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
                guard !lines.isEmpty || section.count == 5 else { continue }
                let label = section.count == 5 ? String(section[4]) : ""
                lines.append(Line(kind: .hunk, text: label, old: nil, new: nil))
            case .context:
                lines.append(Self.code(item))
            }
            pairs.append(Pair(before: lines.count - 1, after: lines.count - 1))
            pending = lines.count
        }
        if pending < lines.count { align(pending, additions: additions, budget: &budget) }
    }

    private static func code(_ item: PatchLayout.Line) -> Line {
        // Git's marker occupies one byte, even if the payload starts with a combining mark.
        let text = String(decoding: item.text.utf8.dropFirst(), as: UTF8.self)
        return Line(kind: item.kind, text: text, old: item.oldNumber, new: item.newNumber)
    }

    private mutating func align(_ start: Int, additions: Int, budget: inout Int) {
        let cut = lines.count - additions
        let rows = Self.match(lines, before: start..<cut, after: cut..<lines.count)
        let rowStart = pairs.count
        for row in rows {
            if let left = row.before, let right = row.after {
                let (old, new) = Self.changed(lines[left].text, lines[right].text, budget: &budget)
                lines[left].marks = old
                lines[right].marks = new
            }
            pairs.append(row)
        }
        blocks.append(Block(unified: start..<lines.count, split: rowStart..<pairs.count,
                            removed: cut - start, added: additions))
    }

    /// Align similar neighbours across inserted and deleted lines. The quadratic
    /// pass is bounded by the size of each replacement, never the whole patch.
    private static func match(_ lines: [Line], before: Range<Int>, after: Range<Int>) -> [Pair] {
        let m = before.count, n = after.count
        guard m > 0, n > 0, m + n > 2, m * n <= 4_096 else {
            return (0..<max(m, n)).map { i in
                Pair(before: i < m ? before.lowerBound + i : nil, after: i < n ? after.lowerBound + i : nil)
            }
        }

        // Dice similarity on adjacent bytes favours shared identifiers and ignores indentation.
        func fingerprint(_ index: Int) -> Set<UInt16> {
            let bytes = lines[index].text.utf8.prefix(256).filter { $0 != 32 && $0 != 9 }
            var result = Set<UInt16>()
            var previous: UInt16 = 0
            for byte in bytes {
                result.insert(previous << 8 | UInt16(byte))
                previous = UInt16(byte)
            }
            return result
        }
        let left = before.map(fingerprint), right = after.map(fingerprint)
        let width = n + 1
        var costs = Array(repeating: 0.0, count: (m + 1) * width)
        var direction = Array(repeating: UInt8(0), count: costs.count)
        for i in 1...m { costs[i * width] = Double(i) }
        for j in 1...n { costs[j] = Double(j) }
        for i in 1...m {
            let a = left[i - 1]
            for j in 1...n {
                let b = right[j - 1]
                let score = a == b ? 1 : 2 * Double(a.intersection(b).count) / Double(a.count + b.count)
                let k = i * width + j
                let replace = costs[k - width - 1] + 1.85 * (1 - score)
                let insert = costs[k - 1] + 1
                let remove = costs[k - width] + 1
                costs[k] = min(replace, insert, remove)
                direction[k] = costs[k] == replace ? 0 : costs[k] == insert ? 1 : 2
            }
        }
        var result = [Pair]()
        var i = m, j = n
        while i > 0 || j > 0 {
            let step = direction[i * width + j]
            let takeOld = i > 0 && (j == 0 || step != 1)
            let takeNew = j > 0 && (i == 0 || step != 2)
            if takeOld { i -= 1 }
            if takeNew { j -= 1 }
            result.append(Pair(before: takeOld ? before.lowerBound + i : nil,
                               after: takeNew ? after.lowerBound + j : nil))
        }
        return result.reversed()
    }

    /// Compare whole grapheme clusters and translate their offsets for TextKit.
    /// Wide replacements still get a linear common prefix/suffix comparison.
    static func changed(_ old: String, _ new: String, budget: inout Int) -> ([NSRange], [NSRange]) {
        let a = Array(old), b = Array(new)
        let limit = min(a.count, b.count)
        var start = 0, suffix = 0
        while start < limit, a[start].utf8.elementsEqual(b[start].utf8) { start += 1 }
        while suffix < limit - start, a[a.count - suffix - 1].utf8.elementsEqual(b[b.count - suffix - 1].utf8) { suffix += 1 }
        let left = a[start..<(a.count - suffix)], right = b[start..<(b.count - suffix)]
        let work = left.count * right.count
        let prefix = String(a.prefix(start)).utf16.count
        func full(_ side: ArraySlice<Character>) -> [NSRange] {
            guard !side.isEmpty else { return [] }
            return [NSRange(location: prefix, length: String(side).utf16.count)]
        }
        guard left != right, work > 0, work <= min(24_000, budget), left.count + right.count <= 320,
              !left.allSatisfy(\.isNumber) || !right.allSatisfy(\.isNumber) else {
            return (full(left), full(right))
        }
        budget -= work
        let diff = right.difference(from: left) { $0.utf8.elementsEqual($1.utf8) }
        func marks(_ side: ArraySlice<Character>, _ offsets: Set<Int>) -> [NSRange] {
            if offsets.isEmpty { return [] }
            var result = [NSRange]()
            var cursor = prefix
            for (i, character) in side.enumerated() {
                let length = character.utf16.count
                if offsets.contains(i) {
                    if let previous = result.last, NSMaxRange(previous) + 1 >= cursor {
                        result[result.count - 1].length = cursor + length - previous.location
                    } else {
                        result.append(NSRange(location: cursor, length: length))
                    }
                }
                cursor += length
            }
            return result.count > 5 ? full(side) : result
        }
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let index, _, _): removed.insert(index)
            case .insert(let index, _, _): inserted.insert(index)
            }
        }
        return (marks(left, removed), marks(right, inserted))
    }
}

/// TextKit offsets include placeholders and hunk headings. Clipboard ranges
/// refer to the original code, including genuine blank lines and tabs.
struct PatchText {
    let rows: [PatchComparison.Line?]
    let starts: [Int]
    let display: String

    init(_ rows: [PatchComparison.Line?] = []) {
        self.rows = rows
        var starts = [Int]()
        var result = ""
        var cursor = 0
        for row in rows {
            starts.append(cursor)
            cursor += (row?.text.utf16.count ?? 0) + 1
            result.append(row?.text ?? "")
            result.append("\n")
        }
        self.starts = starts
        // Keep offsets stable for control characters that TextKit would otherwise
        // treat as paragraph delimiters. Only Git's LF separates patch lines.
        self.display = result.replacingOccurrences(of: "\r", with: "␍")
            .replacingOccurrences(of: "\u{2028}", with: "↵")
            .replacingOccurrences(of: "\u{2029}", with: "¶")
    }

    func code(in selected: NSRange) -> String {
        guard selected.location != NSNotFound, selected.length > 0 else { return "" }
        var result = ""
        for (index, start) in starts.enumerated() {
            if start >= NSMaxRange(selected) { break }
            guard let line = rows[index], line.kind != .hunk else { continue }
            let source = (line.missingNewline ? line.text : line.text + "\n") as NSString
            let portion = NSIntersectionRange(selected, NSRange(location: start, length: source.length))
            if portion.length > 0 {
                result += source.substring(with: NSRange(location: portion.location - start, length: portion.length))
            }
        }
        return result
    }
}

/// Render insertion and deletion runs separately. Gaps in one side of a
/// replacement are not edits, and soft-wrapped rows have their actual height.
struct PatchOverview {
    struct Mark: Equatable {
        let added: Bool
        let rows: Range<Int>
    }

    let marks: [Mark]
    let targets: [Range<Int>]

    init(_ model: PatchComparison, split: Bool) {
        var marks = [Mark]()
        targets = model.blocks.map { $0.rows(split: split) }
        for rows in targets {
            for added in [false, true] {
                var start: Int?
                for index in rows {
                    let matches: Bool
                    if split {
                        let pair = model.pairs[index]
                        matches = added ? pair.after != nil : pair.before != nil
                    } else {
                        matches = model.lines[index].kind == (added ? .added : .removed)
                    }
                    if matches {
                        if start == nil { start = index }
                    } else if let lower = start {
                        marks.append(Mark(added: added, rows: lower..<index))
                        start = nil
                    }
                }
                if let start { marks.append(Mark(added: added, rows: start..<rows.upperBound)) }
            }
        }
        self.marks = marks
    }

    /// Coordinates are in the text document. A click near a short change puts
    /// it just below the top edge. Dragging, or clicking a long run, centres it.
    func destination(y: CGFloat, offsets: [CGFloat], tolerance: CGFloat, viewport: CGFloat,
                     context: CGFloat, dragging: Bool) -> (offset: CGFloat, target: Int?) {
        func gap(_ range: Range<Int>) -> CGFloat {
            max(0, offsets[range.lowerBound] - y, y - offsets[range.upperBound])
        }
        let centered = max(0, y - viewport / 2)
        if !dragging, let index = targets.indices.min(by: { gap(targets[$0]) < gap(targets[$1]) }),
           gap(targets[index]) <= tolerance {
            let nearest = targets[index]
            let start = offsets[nearest.lowerBound], end = offsets[nearest.upperBound]
            return (end - start <= viewport - context ? max(0, start - context) : centered, index)
        }
        return (centered, nil)
    }
}
