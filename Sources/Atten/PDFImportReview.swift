import AppKit

/// A single decision for a PDF, even when only part of its text matches
/// because some pages have no text layer.
struct PDFImportReview {
    let filename: String
    let pagesWithoutText: [Int]
    let existingTitle: String?

    /// Physical page numbers arrive in order from the extractor.
    var pageRanges: String {
        var ranges: [String] = []
        var remaining = pagesWithoutText[...]
        while let start = remaining.popFirst() {
            var end = start
            while let next = remaining.first, next == end + 1 {
                end = next
                remaining.removeFirst()
            }
            ranges.append(start == end ? String(start) : "\(start)–\(end)")
        }
        return ranges.joined(separator: ", ")
    }

    // Keep the decision and its consequences visible even with long metadata.
    private func displayName(_ name: String) -> String {
        let line = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count <= 64 ? line : "\(line.prefix(40))…\(line.suffix(20))"
    }

    @MainActor
    func confirm() -> Bool {
        makeAlert().runModal() == .alertFirstButtonReturn
    }

    @MainActor
    func makeAlert() -> NSAlert {
        let alert = NSAlert()
        let ranges = pageRanges
        let longList = ranges.count > 80
        var paragraphs: [String] = []
        if let existingTitle {
            alert.messageText = "Open the book already in your Library?"
            paragraphs.append("The readable text in “\(displayName(filename))” matches “\(displayName(existingTitle))”. Images may differ. Atten won’t add the new file.")
        } else {
            alert.messageText = "Import only the readable text?"
            paragraphs.append("Atten can’t narrate every page of “\(displayName(filename))”. Pages may be blank or contain images.")
        }
        if !ranges.isEmpty {
            if longList {
                paragraphs.append("Atten found no readable text on the PDF pages listed below.")
                let scroll = NSTextView.scrollableTextView()
                scroll.frame.size = NSSize(width: 320, height: 96)
                if let text = scroll.documentView as? NSTextView {
                    text.isEditable = false
                    text.font = .preferredFont(forTextStyle: .body)
                    text.string = ranges
                    text.setAccessibilityLabel("PDF pages without readable text")
                }
                alert.accessoryView = scroll
            } else {
                let label = pagesWithoutText.count == 1 ? "PDF page" : "PDF pages"
                paragraphs.append("No readable text on \(label) \(ranges).")
            }
        }
        paragraphs.append("Text in images can be missed even on pages with readable text.")
        alert.informativeText = paragraphs.joined(separator: "\n\n")
        alert.addButton(withTitle: existingTitle == nil ? "Continue Import" : "Open Existing").keyEquivalent = "\r"
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return alert
    }
}
