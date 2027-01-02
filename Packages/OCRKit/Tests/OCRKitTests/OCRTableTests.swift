import XCTest
@testable import OCRKit

final class OCRTableTests: XCTestCase {
    func testRejectsSparseRaggedAndMenuResults() {
        for rows in [
            [["Name", "Value"]],
            [["Open"], ["Save"]],
            [["A", "B"], ["C"]],
            [["A", " "], ["", "B"]],
            [["Open", "⌘O"], ["Save As…", "⇧⌘S"], ["Quit", "⌘Q"]],
            [["文件", "▶"], ["显示", "▶"]],
            // A captured shortcut column can lose all its modifier symbols.
            [["Open", "260"], ["Save", ""], ["Save As...", ""], ["Close", "JEW"], ["Quit", ""]],
        ] {
            XCTAssertNil(OCRTable(rows: rows), "\(rows)")
        }
    }

    func testMixedCellsAndEmptyCellExportWithCorrectShape() throws {
        let table = try XCTUnwrap(OCRTable(rows: [
            [" Name & ID ", "数量"], ["<one>", "42"], ["two\tlines\nhere", ""]
        ]))
        XCTAssertEqual(table.tsv, "Name & ID\t数量\n<one>\t42\ntwo lines here\t")
        XCTAssertTrue(table.html.contains("<tr><td>Name &amp; ID</td><td>数量</td></tr>"))
        XCTAssertTrue(table.html.contains("<tr><td>&lt;one&gt;</td><td>42</td></tr>"))
        XCTAssertTrue(table.html.contains("<td></td>"))
        XCTAssertNotNil(OCRTable(rows: [["A", "B"], ["C", ""]]))
    }
}
