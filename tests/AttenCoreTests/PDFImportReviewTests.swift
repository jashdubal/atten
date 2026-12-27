import AppKit
import XCTest
@testable import Atten

@MainActor
final class PDFImportReviewTests: XCTestCase {
    func testGapsAndSinglePagesKeepTheirPhysicalNumbers() async {
        let review = PDFImportReview(filename: "Report.pdf", pagesWithoutText: [1, 2, 3, 6, 9, 10], existingTitle: nil)
        XCTAssertEqual(review.pageRanges, "1–3, 6, 9–10")
        let alert = review.makeAlert()
        XCTAssertTrue(alert.informativeText.contains(review.pageRanges))
        XCTAssertEqual(alert.buttons.map(\.title), ["Continue Import", "Cancel"])
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\u{1b}")
    }

    func testLongPageListIsAccessibleWithoutTruncatingTheDecision() async throws {
        let review = PDFImportReview(filename: "Revision.pdf", pagesWithoutText: Array(stride(from: 2, to: 1000, by: 2)),
                                     existingTitle: String(repeating: "Title\n", count: 500))
        let alert = review.makeAlert()
        XCTAssertLessThan(alert.informativeText.count, 450)
        XCTAssertTrue(alert.informativeText.contains("Images may differ"))
        XCTAssertEqual(alert.buttons.map(\.title), ["Open Existing", "Cancel"])
        let scroll = try XCTUnwrap(alert.accessoryView as? NSScrollView)
        let pages = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertFalse(pages.isEditable)
        XCTAssertTrue(pages.isSelectable)
        XCTAssertEqual(pages.accessibilityLabel(), "PDF pages without readable text")
        XCTAssertEqual(pages.string, review.pageRanges)
    }
}
