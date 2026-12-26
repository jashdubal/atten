import Foundation
import Network
import XCTest
@testable import AttenCore

final class OfflineHTMLTests: XCTestCase {
    private func extract(_ bytes: Data, extension suffix: String = "html") throws -> ExtractedDocument {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(suffix)
        try bytes.write(to: file)
        defer {
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            try? FileManager.default.removeItem(at: file)
        }
        return try DocumentImporter.extract(from: file)
    }

    func testLinkedResourcesNeverConnectToLoopback() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let ready = expectation(description: "Loopback listener ready")
        let connection = expectation(description: "Unexpected connection during import")
        connection.isInverted = true
        connection.assertForOverFulfill = false
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.newConnectionHandler = { client in
            connection.fulfill()
            client.start(queue: DispatchQueue.global())
            client.cancel()
        }
        listener.start(queue: DispatchQueue(label: "OfflineHTMLTests"))
        defer { listener.cancel() }
        wait(for: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        let host = "http://127.0.0.1:\(port.rawValue)"
        let html = """
        <!doctype html><html><head>
        <link rel="stylesheet" href="\(host)/sheet.css">
        <style>@import url('\(host)/other.css');</style>
        </head><body><p>Read <a href="\(host)/article">this</a>.</p>
        <img src="\(host)/pixel.png"><iframe src="\(host)/frame"></iframe>
        <script src="\(host)/script.js"></script></body></html>
        """
        for suffix in ["html", "HTM"] {
            let result = try extract(Data(html.utf8), extension: suffix)
            XCTAssertEqual(result.chapters.map(\.text), ["Read this."])
        }
        wait(for: [connection], timeout: 0.25)
    }

    func testHeadingsEntitiesAndInlineTextSurviveMalformedHTML() throws {
        let page = """
        <head><title>Browser title</title></head><body>
        <h1>Résumé &amp; 海</h1>
        <h2>Part <em>one</em></h2><p>A <b>small</b> boat&nbsp;arrived.<p>It&rsquo;s here! &#x1F6A2;
        <h2>Part two</h2><p>There<br>and back.
        <script>secret()</script><style>hidden</style><template>Ignore me</template>
        <div hidden>Another secret</div><!-- comment -->
        """
        let result = try extract(Data(page.utf8))
        XCTAssertEqual(result.title, "Résumé & 海")
        XCTAssertEqual(result.chapters.map(\.title), ["Part one", "Part two"])
        XCTAssertEqual(result.chapters.map(\.text), ["A small boat arrived.\n\nIt’s here! 🚢", "There\n\nand back."])
    }

    func testSingleNamedSectionAndListItems() throws {
        let html = "<h1>Harbor</h1><h2>Supplies</h2><ul><li>Paper</li><li>Ink</li></ul>"
        let document = try extract(Data(html.utf8))
        XCTAssertEqual(document.title, "Harbor")
        XCTAssertEqual(document.chapters.map(\.title), ["Supplies"])
        XCTAssertEqual(document.chapters.first?.text, "Paper\n\nInk")
    }

    func testHeadingWithoutBodyAndLiteralHashesSurvive() throws {
        let html = "<h1>Title</h1><h2>Part One</h2><h3>Arrival</h3><p># is a symbol.</p><h2>End</h2>"
        let document = try extract(Data(html.utf8))
        XCTAssertEqual(document.title, "Title")
        XCTAssertEqual(document.chapters.map(\.title), ["Part One", "Arrival", "End"])
        XCTAssertEqual(document.chapters.map(\.text), ["Part One", "# is a symbol.", "End"])
    }

    func testHeadingOnlyNoteRemainsReadable() throws {
        let note = try extract(Data("<h1>Take the train</h1>".utf8))
        XCTAssertEqual(note.title, "Take the train")
        XCTAssertEqual(note.chapters.first?.text, "Take the train")
    }

    func testLongPageKeepsItsFirstAndLastParagraphs() throws {
        let html = (1...1200).map { "<p>Paragraph \($0) with <em>inline</em> text.</p>" }.joined()
        let result = try extract(Data(html.utf8))
        XCTAssertGreaterThan(result.chapters.count, 1)
        let lines = result.chapters.flatMap { $0.text.split(separator: "\n") }
        XCTAssertEqual(lines.count, 1200)
        XCTAssertEqual(lines.first, "Paragraph 1 with inline text.")
        XCTAssertEqual(lines.last, "Paragraph 1200 with inline text.")
    }

    func testLegacyEncodingAndUTF16() throws {
        let legacy = #"<meta http-equiv="Content-Type" content="text/html; charset=windows-1252"><p>Café — £5</p>"#
        let bytes = try XCTUnwrap(legacy.data(using: .windowsCP1252))
        XCTAssertEqual(try extract(bytes).chapters.first?.text, "Café — £5")
        let utf16 = try XCTUnwrap("<p>日本語</p>".data(using: .utf16))
        XCTAssertEqual(try extract(utf16).chapters.first?.text, "日本語")
    }

    func testRejectsInvalidAndEmptyInputs() throws {
        for data in [Data(), Data([0, 1, 2]), Data([0xff, 0x81]), Data("<script>only()</script>".utf8)] {
            XCTAssertThrowsError(try extract(data)) { error in
                XCTAssertTrue(error is DocumentImportError)
            }
        }
    }
}
