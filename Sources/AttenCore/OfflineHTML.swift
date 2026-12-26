import Foundation
import libxml2

/// Parse local bytes with the system HTML parser. AppKit's HTML renderer can
/// load remote stylesheets and images even when we only ask for plain text.
struct OfflineHTML {
    private static let ignored: Set<String> = [
        "head", "script", "style", "template", "iframe", "object", "embed", "svg", "canvas"
    ]
    private static let blocks: Set<String> = [
        "address", "article", "aside", "blockquote", "br", "dd", "div", "dt", "figcaption",
        "footer", "header", "hr", "li", "main", "nav", "p", "pre", "section", "td", "th", "tr"
    ]

    private var title: String?
    private var heading: String?
    private var text = ""
    private var chapters: [DocumentChapter] = []

    static func extract(from url: URL, name: String) throws -> ExtractedDocument {
        guard url.isFileURL, let data = try? Data(contentsOf: url), !data.isEmpty,
              let source = decode(data), !source.utf8.contains(0),
              let length = Int32(exactly: source.utf8.count) else {
            throw DocumentImportError.unreadable(name)
        }

        let flags = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
        guard let document = source.withCString({ htmlReadMemory($0, length, nil, "UTF-8", Int32(flags)) }) else {
            throw DocumentImportError.unreadable(name)
        }
        defer { xmlFreeDoc(document) }

        var page = OfflineHTML()
        page.append(xmlDocGetRootElement(document))
        if page.chapters.isEmpty, page.heading == nil {
            let body = DocumentText.normalize(page.text)
            page.chapters = FlatDocumentExtractor.chunk(body.isEmpty ? page.title ?? "" : body)
        } else {
            page.finishSection()
        }
        guard !page.chapters.isEmpty else { throw DocumentImportError.noText(name) }
        return ExtractedDocument(title: page.title ?? name, author: nil, chapters: page.chapters)
    }

    private static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            return String(data: data, encoding: .utf16)
        }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }

        // Older saved web pages may declare an encoding in either a charset
        // attribute or a Content-Type meta tag.
        let prefix = String(decoding: data.prefix(4096), as: UTF8.self)
        guard let match = prefix.firstMatch(of: /(?i)<meta\s[^>]*?charset\s*=\s*["']?([a-z0-9._-]+)/) else {
            return nil
        }
        let encoding = CFStringConvertIANACharSetNameToEncoding(String(match.1) as CFString)
        guard encoding != kCFStringEncodingInvalidId else { return nil }
        return String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding)))
    }

    private mutating func finishSection() {
        let body = DocumentText.normalize(text)
        text = ""
        if !body.isEmpty {
            chapters.append(DocumentChapter(title: heading ?? "Beginning", text: body))
        } else if let heading {
            // A part heading can be followed immediately by a chapter heading.
            chapters.append(DocumentChapter(title: heading, text: heading))
        }
        heading = nil
    }

    private mutating func append(_ first: xmlNodePtr?) {
        var cursor = first
        while let node = cursor {
            cursor = node.pointee.next
            if node.pointee.type == XML_TEXT_NODE, let content = node.pointee.content {
                text += String(cString: content).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                continue
            }
            guard node.pointee.type == XML_ELEMENT_NODE else { continue }
            let tag = String(cString: node.pointee.name)
            guard !Self.ignored.contains(tag), xmlHasProp(node, "hidden") == nil else { continue }
            if tag.count == 2, tag.first == "h", let level = tag.last?.wholeNumberValue, (1...6).contains(level) {
                var label = OfflineHTML()
                label.append(node.pointee.children)
                let words = label.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                guard !words.isEmpty else { continue }
                finishSection()
                if level == 1, title == nil, chapters.isEmpty {
                    title = words
                } else {
                    heading = words
                }
            } else {
                let block = Self.blocks.contains(tag)
                if block { text += "\n\n" }
                append(node.pointee.children)
                if block { text += "\n\n" }
            }
        }
    }
}
