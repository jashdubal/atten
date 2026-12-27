import AttenCore
import CoreText
import PDFKit
import XCTest

final class PDFTextCoverageTests: XCTestCase {
    func testSelectableCorrectionIsIncluded() throws {
        let book = try extract(["Claim.", "Correction.", "End."])
        XCTAssertEqual(book.pagesWithoutText, [])
        XCTAssertEqual(book.chapters.map(\.text), ["Claim.\n\nCorrection.\n\nEnd."])
    }

    func testImageOnlyCorrectionIsReportedWithoutChangingChapterText() throws {
        let book = try extract(["Claim.", "", "End."], scans: [2])
        XCTAssertEqual(book.pagesWithoutText, [2])
        XCTAssertEqual(book.chapters.map(\.text), ["Claim.\n\nEnd."])
    }

    func testSelectableFooterCountsAsTextEvenWhenTheCorrectionIsAnImage() throws {
        let book = try extract(["Claim.", "2", "End."], scans: [2])
        XCTAssertEqual(book.pagesWithoutText, [])
        XCTAssertEqual(book.chapters.map(\.text), ["Claim.\n\n2\n\nEnd."])
    }

    func testAllImagePDFStillFails() {
        XCTAssertThrowsError(try extract(["", ""], scans: [1, 2])) { error in
            guard case .noText = error as? DocumentImportError else {
                return XCTFail("Expected no readable text, got \(error)")
            }
        }
    }

    func testPhysicalNumbersAcrossFallbackChapters() throws {
        var pages = (1...22).map { "Page \($0)." }
        for number in [1, 10, 11, 22] { pages[number - 1] = "" }
        let book = try extract(pages)
        XCTAssertEqual(book.pagesWithoutText, [1, 10, 11, 22])
        XCTAssertEqual(book.chapters.map(\.pageIndex), [0, 10, 20])
    }

    func testEmptyOutlineSectionStillContributesItsPageNumbers() throws {
        let book = try extract(["Intro.", "", "   ", "End."], outline: [2, 4])
        XCTAssertEqual(book.pagesWithoutText, [2, 3])
        XCTAssertEqual(book.chapters.map(\.title), ["Front matter", "Section 2"])
        XCTAssertEqual(book.chapters.map(\.pageIndex), [0, 3])
        XCTAssertEqual(book.chapters.map(\.text), ["Intro.", "End."])
    }

    /// Each page has the supplied selectable text. Scans also have a raster correction.
    private func extract(_ pages: [String], scans: Set<Int> = [], outline: [Int] = []) throws -> ExtractedDocument {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var bounds = CGRect(x: 0, y: 0, width: 320, height: 240)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &bounds, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
        func draw(_ text: String, in context: CGContext, y: CGFloat) {
            let line = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font])
            context.textPosition = CGPoint(x: 24, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
        }

        for (index, text) in pages.enumerated() {
            pdf.beginPDFPage(nil)
            if scans.contains(index + 1) {
                let bitmap = try XCTUnwrap(CGContext(
                    data: nil, width: 320, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                draw("Correction.", in: bitmap, y: 120)
                pdf.draw(try XCTUnwrap(bitmap.makeImage()), in: bounds)
            }
            if !text.isEmpty { draw(text, in: pdf, y: 18) }
            pdf.endPDFPage()
        }
        pdf.closePDF()

        if !outline.isEmpty {
            let document = try XCTUnwrap(PDFDocument(url: url))
            let root = PDFOutline()
            for (index, number) in outline.enumerated() {
                let entry = PDFOutline()
                entry.label = "Section \(index + 1)"
                entry.destination = PDFDestination(page: try XCTUnwrap(document.page(at: number - 1)), at: .zero)
                root.insertChild(entry, at: index)
            }
            document.outlineRoot = root
            XCTAssertTrue(document.write(to: url))
        }
        return try DocumentImporter.extract(from: url)
    }
}
