import Foundation

/// One sentence of a narration, as the read-along player lays it out.
public struct ReadAlongSentence: Identifiable, Equatable, Sendable {
    public let id: Int
    public let text: String
    /// When it starts being spoken, in seconds from the top of the track.
    public let start: Double
    /// Sentences of one paragraph share this, so the player can space
    /// paragraphs apart without a row of its own for each gap.
    public let paragraph: Int
}

/// Where the playhead is: the sentence being spoken, and the word within it
/// as a range of `Character` offsets into the sentence's text.
public struct ReadAlongPlace: Equatable, Sendable {
    public let sentence: Int
    public let word: Range<Int>?

    public init(sentence: Int, word: Range<Int>? = nil) {
        self.sentence = sentence
        self.word = word
    }
}

/// A narration broken into sentences, with each timed word placed inside the
/// sentence it belongs to.
///
/// Timed narration comes as segments — a paragraph, or part of a long one —
/// each with its own word times. A segment is too coarse to highlight and a
/// word is too fine to read by, so the sentence is the unit the player shows,
/// and a word is only ever underlined inside one.
public struct ReadAlongScript: Equatable, Sendable {
    public let sentences: [ReadAlongSentence]
    /// Nil when the words were never timed and sentence times are estimated
    /// from their length; the player then highlights sentences alone.
    public let timings: NarrationTimings?
    /// For each segment of `timings`, where each of its words landed.
    private let places: [[ReadAlongPlace?]]

    public var hasWordTimings: Bool { timings != nil }

    public static let empty = ReadAlongScript(sentences: [], timings: nil, places: [])

    private init(sentences: [ReadAlongSentence], timings: NarrationTimings?, places: [[ReadAlongPlace?]]) {
        self.sentences = sentences
        self.timings = timings
        self.places = places
    }

    /// From word timings: segment times are exact, and a sentence starts on
    /// its first word.
    public init(timings: NarrationTimings) {
        var sentences: [ReadAlongSentence] = []
        var places: [[ReadAlongPlace?]] = []
        var remaining = timings.segments[...]
        var paragraph = 0
        while !remaining.isEmpty {
            let end = remaining.dropFirst().firstIndex(where: Self.startsParagraph) ?? remaining.endIndex
            let parts = remaining[..<end]
            // Split the reconstructed paragraph into sentences, while keeping
            // the audio clocks and word lookups local to each chunk.
            let (text, spans, ranges) = Self.paragraph(parts)
            let firstSentence = sentences.count
            var starts: [Double] = []
            var span = 0
            for (part, range) in zip(parts, ranges) {
                // Estimate only sentences beginning here. A continuation's
                // first timed word must never move an earlier seek target.
                let firstNewSpan = starts.count
                while starts.count < spans.count, spans[starts.count].lowerBound < range.upperBound {
                    let position = max(0, spans[starts.count].lowerBound - range.lowerBound)
                    starts.append(part.start + part.duration * Double(position) / Double(max(1, range.count)))
                }

                // Match against this chunk alone. A missing token must not
                // accidentally highlight a word from the next audio file.
                let localText = parts.count == 1 ? part.text : String(text[range])
                let lowered = Array(localText.lowercased())
                let haystack = lowered.count == range.count ? lowered : Array(text[range])
                var cursor = 0
                var timedSpan: Int?
                var segmentPlaces: [ReadAlongPlace?] = []
                for word in part.words {
                    guard let found = Self.find(word.text, in: haystack, from: cursor) else {
                        segmentPlaces.append(nil)
                        continue
                    }
                    let lower = range.lowerBound + found.lowerBound
                    while span < spans.count, spans[span].upperBound <= lower { span += 1 }
                    guard span < starts.count, spans[span].contains(lower) else {
                        segmentPlaces.append(nil)
                        continue
                    }
                    cursor = found.upperBound
                    if span >= firstNewSpan, timedSpan != span {
                        starts[span] = part.start + word.start
                        timedSpan = span
                    }
                    let start = spans[span].lowerBound
                    let upper = min(range.lowerBound + found.upperBound, spans[span].upperBound)
                    segmentPlaces.append(ReadAlongPlace(
                        sentence: firstSentence + span, word: (lower - start)..<(upper - start)
                    ))
                }
                places.append(segmentPlaces)
            }
            for (index, range) in spans.enumerated() {
                let start = max(starts[index], sentences.last?.start ?? 0)
                sentences.append(ReadAlongSentence(
                    id: sentences.count, text: String(text[range]), start: start, paragraph: paragraph
                ))
            }
            paragraph += 1
            remaining = remaining[end...]
        }
        self.init(sentences: sentences, timings: timings, places: places)
    }

    private static func startsParagraph(_ part: TimedSegment) -> Bool {
        guard let separator = part.paragraphSeparator else { return true }
        // Sidecars are user files. Never insert extra prose from a malformed separator.
        return separator.contains { !$0.isWhitespace || $0.isNewline }
    }

    /// Map each audio chunk to a character range in the joined text. Two
    /// graphemes can become one at a join, so adding character counts would
    /// leave every subsequent underline off by one. Walk the UTF-8 boundaries
    /// once, assigning a straddling character to the part where it begins.
    private static func paragraph(
        _ parts: ArraySlice<TimedSegment>
    ) -> (text: [Character], spans: [Range<Int>], ranges: [Range<Int>]) {
        if parts.count == 1, let first = parts.first {
            let text = Array(first.text)
            return (text, sentenceSpans(first.text, characters: text), [text.indices])
        }
        var source = ""
        var ranges: [Range<Int>] = []
        for (index, part) in parts.enumerated() {
            if index > 0, let separator = part.paragraphSeparator { source += separator }
            let start = source.utf8.count
            source += part.text
            ranges.append(start..<source.utf8.count)
        }
        let text = Array(source)
        var cursor = CharacterCursor(text: text)
        for index in ranges.indices {
            let bytes = ranges[index]
            let lower = cursor.advance(to: bytes.lowerBound)
            ranges[index] = lower..<cursor.advance(to: bytes.upperBound)
        }
        return (text, sentenceSpans(source, characters: text), ranges)
    }

    /// Both the speech engine and Foundation can break inside a Swift
    /// Character. Round each boundary forward in the original joined text.
    private struct CharacterCursor {
        let text: [Character]
        var byte = 0
        var character = 0

        mutating func advance(to limit: Int) -> Int {
            while byte < limit, character < text.count {
                byte += text[character].utf8.count
                character += 1
            }
            return character
        }
    }

    /// Without word timings: each passage is spread over its stretch of the
    /// recording by length, which is close enough to follow by the sentence.
    public init(estimating passages: [(text: String, start: Double, end: Double)]) {
        var sentences: [ReadAlongSentence] = []
        var paragraph = 0
        for passage in passages {
            let paragraphs = passage.text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let total = paragraphs.reduce(0) { $0 + $1.count }
            guard total > 0 else { continue }
            let duration = max(0, passage.end - passage.start)
            var consumed = 0
            for text in paragraphs {
                let characters = Array(text)
                for span in Self.sentenceSpans(text, characters: characters) {
                    let start = passage.start + duration * Double(consumed + span.lowerBound) / Double(total)
                    sentences.append(ReadAlongSentence(
                        id: sentences.count, text: String(characters[span]), start: start, paragraph: paragraph
                    ))
                }
                consumed += characters.count
                paragraph += 1
            }
        }
        self.init(sentences: sentences, timings: nil, places: [])
    }

    /// The sentence at `time`, and the word being spoken in it. Both are
    /// binary searches, so this is cheap enough to run every frame.
    public func locate(time: Double) -> ReadAlongPlace? {
        guard !sentences.isEmpty, time.isFinite else { return nil }
        if let timings {
            let found = timings.locate(time: time)
            if let word = found.word, places.indices.contains(found.segment),
               places[found.segment].indices.contains(word), let place = places[found.segment][word] {
                return place
            }
        }
        var lower = 0, upper = sentences.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if sentences[middle].start <= time { lower = middle + 1 } else { upper = middle }
        }
        return ReadAlongPlace(sentence: max(0, lower - 1))
    }

    /// Sentence ranges in `Character` offsets, with the space around each
    /// trimmed off.
    private static func sentenceSpans(_ text: String, characters: [Character]) -> [Range<Int>] {
        var spans: [Range<Int>] = []
        var cursor = CharacterCursor(text: characters)
        func append(through byte: Int) {
            var start = cursor.character
            var end = cursor.advance(to: byte)
            while start < end, characters[start].isWhitespace { start += 1 }
            while start < end, characters[end - 1].isWhitespace { end -= 1 }
            if start < end { spans.append(start..<end) }
        }
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.bySentences, .substringNotRequired]) {
            _, _, enclosing, _ in
            append(through: text.utf8.distance(from: text.startIndex, to: enclosing.upperBound))
        }
        append(through: text.utf8.count)
        return spans
    }

    /// A timed word in the text, near the cursor. Punctuation the engine
    /// timed as a token of its own is not a word to underline, and a word
    /// that cannot be found close by is skipped rather than allowed to drag
    /// the cursor somewhere far ahead.
    private static func find(_ word: String, in text: [Character], from cursor: Int) -> Range<Int>? {
        let needle = Array(word.lowercased())
        guard needle.contains(where: { $0.isLetter || $0.isNumber }), cursor < text.count else { return nil }
        let limit = min(text.count - needle.count, cursor + 64)
        guard limit >= cursor else { return nil }
        for start in cursor...limit where text[start..<(start + needle.count)].elementsEqual(needle) {
            return start..<(start + needle.count)
        }
        return nil
    }
}
