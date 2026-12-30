import XCTest

final class PatchComparisonTests: XCTestCase {
    private func comparison(_ patch: String, truncated: Bool = false) -> PatchComparison {
        PatchComparison(PatchLayout(patch, truncated: truncated))
    }

    private func marked(_ line: PatchComparison.Line) -> [String] {
        line.marks.map { (line.text as NSString).substring(with: $0) }
    }

    func testInsertedGuardKeepsRelatedLinesOppositeEachOther() throws {
        let patch = """
        @@ -4,4 +4,5 @@
         func play() {
        -    let limit = 20
        -    let speed = 1.0
        +    guard ready else { return }
        +    let limit = 42
        +    let speed = 1.5
         }
        """
        let model = comparison(patch)
        XCTAssertEqual(model.pairs.map(\.before), [0, nil, 1, 2, 6])
        XCTAssertEqual(model.pairs.map(\.after), [0, 3, 4, 5, 6])
        XCTAssertEqual(model.lines.compactMap(\.old), [4, 5, 6, 7])
        XCTAssertEqual(model.lines.compactMap(\.new), [4, 5, 6, 7, 8])
        let block = try XCTUnwrap(model.blocks.first)
        XCTAssertEqual(block.unified, 1..<6)
        XCTAssertEqual(block.split, 1..<4)
        XCTAssertEqual(block.added, 3)
        XCTAssertEqual(block.removed, 2)
        XCTAssertEqual(marked(model.lines[1]), ["20"])
        XCTAssertEqual(marked(model.lines[4]), ["42"])
        XCTAssertEqual(marked(model.lines[2]), ["0"])
        XCTAssertEqual(marked(model.lines[5]), ["5"])
        XCTAssertTrue(marked(model.lines[3]).isEmpty)
    }

    func testDeletedBlockAndMultipleHunksRetainEveryLineInOrder() throws {
        let patch = """
        @@ -3,4 +3,3 @@ load
        -start()
        -trace()
        -return cached
        +start(seed)
        +return fresh
         end
        @@ -17 +16,2 @@ render
        +draw()
         exit
        """
        let model = comparison(patch)
        XCTAssertEqual(model.blocks.map(\.split), [1..<4, 6..<7])
        XCTAssertEqual(model.blocks.map(\.unified), [1..<6, 8..<9])
        XCTAssertEqual(model.pairs.compactMap(\.before), [0, 1, 2, 3, 6, 7, 9])
        XCTAssertEqual(model.pairs.compactMap(\.after), [0, 4, 5, 6, 7, 8, 9])
        XCTAssertNil(model.pairs[2].after)
        XCTAssertEqual(model.lines.filter { $0.kind == .hunk }.map(\.text), ["load", "render"])
        XCTAssertEqual(marked(model.lines[4]), ["seed"])
    }

    func testOnlyGitMarkerIsRemovedAndNotesDoNotConsumeLines() throws {
        let note = "\\ No newline at end of file"
        let model = comparison("@@ -1,2 +1,2 @@\n\n---old\n\(note)\n++new\n\(note)\n")
        XCTAssertEqual(model.lines.map(\.text), ["", "--old", "+new"])
        XCTAssertEqual(model.lines.map(\.missingNewline), [false, true, true])
        XCTAssertEqual(model.pairs.count, 2)
        XCTAssertEqual(model.blocks.count, 1)
        let combining = comparison("@@ -1 +1 @@\n-\u{301}旧\n+\u{301}新\n")
        XCTAssertEqual(combining.lines.map(\.text), ["\u{301}旧", "\u{301}新"])
    }

    func testGraphemesHaveIndependentUTF16RangesAndKeepSeparatedEdits() {
        let model = comparison("@@ -1 +1 @@\n-🌈 e\u{301} 中文 👨‍👨‍👦 name=old, state=1\n+🌈 e\u{301} 中文 🦊 name=new, state=2\n")
        XCTAssertEqual(marked(model.lines[0]), ["👨‍👨‍👦", "old", "1"])
        XCTAssertEqual(marked(model.lines[1]), ["🦊", "new", "2"])
        let changedEncoding = comparison("@@ -1 +1 @@\n-e\u{301}\n+é\n")
        XCTAssertEqual(changedEncoding.lines.map { $0.marks.first?.length }, [2, 1])
        let mixed = comparison("@@ -1 +1 @@\n-old name=e\u{301}; count=1\n+new name=é; count=2\n")
        XCTAssertEqual(mixed.lines.map { $0.marks.map(\.length) }, [[3, 2, 1], [3, 1, 1]])
    }

    func testPureEditsPartialTailAndUnsupportedFormat() {
        let insert = comparison("@@ -0,0 +1,3 @@\n+one\n+two\n+\n")
        XCTAssertTrue(insert.pairs.allSatisfy { $0.before == nil })
        XCTAssertEqual(insert.lines.map(\.new), [1, 2, 3])
        let remove = comparison("@@ -1,3 +0,0 @@\n-one\n-two\n", truncated: true)
        XCTAssertTrue(remove.pairs.allSatisfy { $0.after == nil })
        XCTAssertEqual(remove.blocks.map(\.split), [0..<2])
        let raw = comparison("diff --cc foo\n@@@ -1 -1 +1 @@@")
        XCTAssertTrue(raw.pairs.isEmpty && raw.lines.isEmpty && raw.blocks.isEmpty)
    }

    func testHugeReplacementsStayBoundedAndDoNotLoseRows() {
        let removed = (1...2400).map { "-let old\($0) = 1" }
        let inserted = (1...2401).map { "+let new\($0) = 2" }
        let model = comparison((["@@ -1,2400 +1,2401 @@"] + removed + inserted).joined(separator: "\n"))
        XCTAssertEqual(model.pairs.count, 2401)
        XCTAssertEqual(model.pairs.compactMap(\.before), Array(0..<2400))
        XCTAssertEqual(model.pairs.compactMap(\.after), Array(2400..<4801))
        let wide = String(repeating: "行", count: 8_000)
        let single = comparison("@@ -1 +1 @@\n-\(wide)旧\n+\(wide)新")
        XCTAssertEqual(marked(single.lines[0]), ["旧"])
        XCTAssertEqual(marked(single.lines[1]), ["新"])
    }

    func testCopySkipsArtificialRowsAndRestoresLiteralControlCharacters() {
        let source = comparison("@@ -2,2 +2,3 @@ heading\n α\n+\tinserted\n \n@@ -10 +11 @@ next\n-old\n+🌏\u{2028}新\n\\ No newline at end of file\n")
        let left = PatchText(source.pairs.map { $0.before.map { source.lines[$0] } })
        let right = PatchText(source.pairs.map { $0.after.map { source.lines[$0] } })
        XCTAssertEqual(left.code(in: NSRange(location: 0, length: left.display.utf16.count)), "α\n\nold\n")
        XCTAssertEqual(right.code(in: NSRange(location: 0, length: right.display.utf16.count)),
                       "α\n\tinserted\n\n🌏\u{2028}新")
        let selected = (right.display as NSString).range(of: "serted\n\n")
        XCTAssertEqual(right.code(in: selected), "serted\n\n")
        XCTAssertTrue(right.display.contains("🌏↵新"))
    }

    func testChangeStripTracksActualEditsAndVariableRowHeights() throws {
        let model = comparison("@@ -1,4 +1,5 @@\n start\n-old value\n+preface\n+new value\n ok\n last\n")
        let split = PatchOverview(model, split: true)
        XCTAssertEqual(split.marks, [.init(added: false, rows: 2..<3), .init(added: true, rows: 1..<3)])
        let unified = PatchOverview(model, split: false)
        XCTAssertEqual(unified.marks, [.init(added: false, rows: 1..<2), .init(added: true, rows: 2..<4)])
        let heights: [CGFloat] = [0, 60, 80, 120, 140, 160]
        let jump = split.destination(y: 108, offsets: heights, tolerance: 4, viewport: 100,
                                     context: 20, dragging: false)
        XCTAssertEqual(jump.offset, 40)
        XCTAssertEqual(jump.target, 0)
        let drag = split.destination(y: 108, offsets: heights, tolerance: 4, viewport: 100,
                                     context: 20, dragging: true)
        XCTAssertEqual(drag.offset, 58)
        XCTAssertNil(drag.target)
    }

    func testStripDistinguishesNeighbouringChangesEvenAtTheBottomOfTheViewport() {
        let model = comparison("@@ -1,3 +1,3 @@\n-old\n+new\n keep\n-more\n+less")
        let map = PatchOverview(model, split: true)
        let heights: [CGFloat] = [0, 20, 60, 210]
        let jump = map.destination(y: 145, offsets: heights, tolerance: 5, viewport: 110, context: 20, dragging: false)
        XCTAssertEqual(jump.offset, 90)
        XCTAssertEqual(jump.target, 1)
        let between = map.destination(y: 40, offsets: heights, tolerance: 5, viewport: 110, context: 20, dragging: false)
        XCTAssertNil(between.target)
    }
}
