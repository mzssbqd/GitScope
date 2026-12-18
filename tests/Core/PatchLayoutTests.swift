import XCTest

final class PatchLayoutTests: XCTestCase {
    private func rawOnly(_ text: String, limit: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        let layout = PatchLayout(text, truncated: false)
        XCTAssertFalse(layout.hasHunks, file: file, line: line)
        XCTAssertTrue(layout.lines.isEmpty, file: file, line: line)
        XCTAssertNil(layout.additions, file: file, line: line)
        XCTAssertNil(layout.deletions, file: file, line: line)
        XCTAssertEqual(layout.exceededLimit, limit, file: file, line: line)
    }

    func testPreambleNeverCountsAndHeaderLikePayloadDoes() {
        let patch = [
            "diff --git a/example b/example", "index 123..456 100644",
            "-not a deletion", "+not an addition", "--- a/example", "+++ b/example",
            "@@ -10,3 +20,4 @@ func update()", " unchanged", "--- old", "+++ new", "+", " tail"
        ]
        let layout = PatchLayout(patch.joined(separator: "\n") + "\n", truncated: false)
        XCTAssertTrue(layout.hasHunks)
        XCTAssertFalse(layout.exceededLimit)
        XCTAssertEqual(layout.lines.map(\.text), patch)
        XCTAssertEqual(layout.lines.map(\.kind), [.header, .header, .header, .header, .header, .header,
                                                  .hunk, .context, .removed, .added, .added, .context])
        XCTAssertTrue(layout.lines.prefix(7).allSatisfy { $0.oldNumber == nil && $0.newNumber == nil })
        XCTAssertEqual(layout.lines.suffix(5).map(\.oldNumber), [10, 11, nil, nil, 12])
        XCTAssertEqual(layout.lines.suffix(5).map(\.newNumber), [20, nil, 21, 22, 23])
        XCTAssertEqual(layout.additions, 2)
        XCTAssertEqual(layout.deletions, 1)
    }

    func testMultipleHunksAndFilesRestartNumbers() {
        let patch = """
        diff --git a/a b/a
        --- a/a
        +++ b/a
        @@ -2 +2 @@
        -old
        +new
        @@ -18,2 +18,3 @@ a section containing @@
         keep
        +new
         tail
        diff --git a/b b/b
        new file mode 100644
        --- /dev/null
        +++ b/b
        @@ -0,0 +1,2 @@
        +one
        +two
        """
        let layout = PatchLayout(patch, truncated: false)
        XCTAssertEqual(layout.lines.filter { $0.kind == .hunk }.count, 3)
        XCTAssertEqual(layout.lines.compactMap(\.oldNumber), [2, 18, 19])
        XCTAssertEqual(layout.lines.compactMap(\.newNumber), [2, 18, 19, 20, 1, 2])
        XCTAssertEqual(layout.additions, 4)
        XCTAssertEqual(layout.deletions, 1)
    }

    func testUnifiedFileHeadersWithoutGitBanner() {
        let patch = "--- x\n+++ y\n@@ -5 +5 @@\n-before\n+after\n--- a\n+++ b\n@@ -1,2 +0,0 @@\n-file\n-"
        let layout = PatchLayout(patch, truncated: false)
        XCTAssertEqual(layout.lines.compactMap(\.oldNumber), [5, 1, 2])
        XCTAssertEqual(layout.lines.compactMap(\.newNumber), [5])
        XCTAssertEqual(layout.deletions, 3)
        XCTAssertEqual(layout.additions, 1)
    }

    func testNotesAndSuppressedBlankContextDoNotShiftNumbers() {
        let note = "\\ No newline at end of file"
        let patch = "@@ -1,2 +1,2 @@\n\n-old\n\(note)\n+new\n\(note)\n"
        let layout = PatchLayout(patch, truncated: false)
        XCTAssertEqual(layout.lines.map(\.kind), [.hunk, .context, .removed, .note, .added, .note])
        XCTAssertEqual(layout.lines.map(\.oldNumber), [nil, 1, 2, nil, nil, nil])
        XCTAssertEqual(layout.lines.map(\.newNumber), [nil, 1, nil, nil, 2, nil])
        XCTAssertEqual(layout.additions, 1)
        XCTAssertEqual(layout.deletions, 1)
    }

    func testUTF8CombiningMarksCRLFAndEmbeddedLineSeparators() {
        let patch = ["@@ -1,2 +1,3 @@", " 中文\t🦊", "-e\u{301}", "+\u{301}你好", "+a\u{2028}b\u{2029}c\rd"]
        let layout = PatchLayout(patch.joined(separator: "\r\n") + "\r\n", truncated: false)
        XCTAssertEqual(layout.lines.map(\.text), patch)
        XCTAssertEqual(layout.lines.map(\.kind), [.hunk, .context, .removed, .added, .added])
        XCTAssertEqual(layout.additions, 2)
        XCTAssertEqual(layout.deletions, 1)
        XCTAssertEqual(layout.lines.last?.newNumber, 3)
    }

    func testTruncatedPatchKeepsKnownLinesButNeverReportsTotals() {
        let prefix = "@@ -1,2 +1,2 @@\n-before\n+af"
        let partial = PatchLayout(prefix, truncated: true)
        XCTAssertEqual(partial.lines.map(\.oldNumber), [nil, 1, nil])
        XCTAssertEqual(partial.lines.map(\.newNumber), [nil, nil, 1])
        XCTAssertNil(partial.additions)
        XCTAssertNil(partial.deletions)
        let complete = PatchLayout(prefix + "ter\n last\n", truncated: true)
        XCTAssertTrue(complete.hasHunks)
        XCTAssertNil(complete.additions)
        XCTAssertNil(complete.deletions)
        rawOnly(prefix)
    }

    func testNonUnifiedOrCombinedPatchesUseRawText() {
        for text in ["", "-only\n+text\n", "diff --git a/a b/b\nsimilarity index 100%\nrename from a\nrename to b",
                     "diff --cc file\n@@@ -1 -1 +1 @@@\n++conflict", "@@@ -1 -1 +1 @@@\n++conflict",
                     "diff --combined f\n@@ -1 +1 @@\n-a\n+b", "GIT binary patch\nliteral 2\nx",
                     "@@ -1 +1 @@\n-b\n+c\nBinary files a/x and b/x differ",
                     "@@ -1 +1 @@\n-a\n+b\0c", "@@ -1 +1 @@\n* Unmerged path foo"] {
            rawOnly(text)
        }
    }

    func testMalformedHeaderAndOverflowCannotForgeLineNumbers() {
        for header in ["@@", "@@  +1 @@", "@@ - + @@", "@@ - +1 @@", "@@ -1 + @@",
                       "@@ -1, +1 @@", "@@ -,1 +1 @@", "@@ --1 +1 @@", "@@ -1 ++1 @@",
                       "@@ -1,-1 +1 @@", "@@ -1 +1,1,0 @@", "@@ -0 +1 @@", "@@ -1 +0 @@",
                       "@@ -0,0 +0,0 @@", "@@ -1 +1 @", "@@ -1 +1 @@bad",
                       "@@ -\(Int.max) +1 @@", "@@ -1 +\(Int.max - 2),4 @@",
                       "@@ -\(String(repeating: "9", count: 512)) +1 @@"] {
            rawOnly(header + "\n-old\n+new\n")
        }
    }

    func testInvalidLengthsAndLateUnsupportedHunksDiscardPartialResults() {
        let valid = "@@ -1 +1 @@\n-old\n+new\n"
        for text in ["@@ -1 +1 @@\n-old\n", "@@ -1 +1 @@\n+new\n+overflow\n-old",
                     "@@ -1,2 +1 @@\n-old\n+new\n@@ -3 +3 @@\n-a\n+b",
                     valid + "+overflow\n", valid + "@@ -1 +1 @@\n-a\n+b",
                     valid + "@@@ -3 -3 +3 @@@\n++conflict", valid + "--- unmatched",
                     valid + "--- trailing\n+++ content\n", valid + "diff --git a/z b/z\n--- a/z\n+++ b/z\n",
                     "@@ -1 +1 @@\n\\ No newline at end of file\n-a\n+b"] {
            rawOnly(text)
        }
    }

    func testBoundedRowCountAndLongUTF8Lines() {
        func manyLines(_ count: Int) -> String {
            "@@ -0,0 +1,\(count) @@\n" + String(repeating: "+x\n", count: count)
        }
        let rows = PatchLayout(manyLines(PatchLayout.lineLimit - 1), truncated: false)
        XCTAssertEqual(rows.lines.count, PatchLayout.lineLimit)
        XCTAssertEqual(rows.additions, PatchLayout.lineLimit - 1)
        XCTAssertEqual(rows.deletions, 0)
        rawOnly(manyLines(PatchLayout.lineLimit), limit: true)
        let wide = "+" + String(repeating: "中", count: (PatchLayout.lineByteLimit - 1) / 3)
        let exact = wide + String(repeating: "x", count: PatchLayout.lineByteLimit - wide.utf8.count)
        let prefix = "@@ -0,0 +1 @@\r\n"
        let single = PatchLayout(prefix + exact + "\r\n", truncated: false)
        XCTAssertEqual(single.lines.last?.text, exact)
        rawOnly(prefix + exact + "x\n", limit: true)
        rawOnly(prefix + "+" + String(repeating: "x", count: 512 * 1024), limit: true)
    }
}
