import Foundation
import XCTest
@testable import Atten
@testable import AttenCore

final class ParagraphContinuationTests: XCTestCase {
    func testParagraphSplitInsideASentenceKeepsItsSeekTimeAndWordRanges() throws {
        let json = """
        {"segments":[
            {"index":0,"start":0,"duration":2,"text":"I heard the","words":[{"text":"I","start":0.25,"end":0.5}]},
            {"index":1,"start":2,"duration":2,"text":"river. The tide","paragraphSeparator":" ",
             "words":[{"text":"river","start":0.1,"end":0.4},{"text":"The","start":1,"end":1.25}]},
            {"index":2,"start":4,"duration":2,"text":"had turned.","paragraphSeparator":" ",
             "words":[{"text":"turned","start":0.2,"end":0.8}]},
            {"index":3,"start":6,"duration":1,"text":"Dawn.","paragraphSeparator":" ","words":[]},
            {"index":4,"start":7,"duration":1,"text":"We left.","words":[]}
        ]}
        """
        let timings = try JSONDecoder().decode(NarrationTimings.self, from: Data(json.utf8))
        let script = ReadAlongScript(timings: timings)
        XCTAssertEqual(script.sentences.map(\.text), ["I heard the river.", "The tide had turned.", "Dawn.", "We left."])
        XCTAssertEqual(script.sentences.map(\.paragraph), [0, 0, 0, 1])
        XCTAssertEqual(script.sentences.map(\.start), [0.25, 3, 6, 7])
        XCTAssertEqual(script.locate(time: 2), ReadAlongPlace(sentence: 0))
        XCTAssertEqual(script.locate(time: 2.2), ReadAlongPlace(sentence: 0, word: 12..<17))
        XCTAssertEqual(script.locate(time: 3.1), ReadAlongPlace(sentence: 1, word: 0..<3))
        XCTAssertEqual(script.locate(time: 4.3), ReadAlongPlace(sentence: 1, word: 13..<19))
    }

    func testContinuationDoesNotMoveAnUntimedOpeningOrStealAMissingWord() {
        let script = ReadAlongScript(timings: NarrationTimings(segments: [
            TimedSegment(index: 0, text: "The boat they believed", start: 0, duration: 2,
                         words: [TimedWord(text: "would", start: 1, end: 1.5)]),
            TimedSegment(index: 1, text: "would bring them home.", start: 2, duration: 2,
                         words: [TimedWord(text: "would", start: 0.2, end: 0.4)], paragraphSeparator: " "),
        ]))
        XCTAssertEqual(script.sentences.map(\.start), [0])
        XCTAssertEqual(script.locate(time: 1.1), ReadAlongPlace(sentence: 0))
        XCTAssertEqual(script.locate(time: 2.3), ReadAlongPlace(sentence: 0, word: 23..<28))
    }

    func testExactSeparatorAndGraphemeSpanningTwoSegments() throws {
        let script = ReadAlongScript(timings: NarrationTimings(segments: [
            TimedSegment(index: 0, text: "東京", start: 0, duration: 1, words: []),
            TimedSegment(index: 1, text: "駅。", start: 1, duration: 1, words: [], paragraphSeparator: ""),
            TimedSegment(index: 2, text: "Cafe", start: 2, duration: 1, words: []),
            TimedSegment(index: 3, text: "\u{301}", start: 3, duration: 1, words: [], paragraphSeparator: ""),
            TimedSegment(index: 4, text: "noir.", start: 4, duration: 1,
                         words: [TimedWord(text: "noir", start: 0, end: 1)], paragraphSeparator: "  \t"),
        ]))
        XCTAssertEqual(script.sentences.map(\.text), ["東京駅。", "Café  \tnoir."])
        let place = try XCTUnwrap(script.locate(time: 4.5))
        let sentence = try XCTUnwrap(script.sentences.last)
        XCTAssertEqual(place.sentence, sentence.id)
        XCTAssertEqual(String(Array(sentence.text)[try XCTUnwrap(place.word)]), "noir")
    }

    /// The sentence tokenizer can end a range after the punctuation,
    /// inside the grapheme formed by an unexpected emoji modifier.
    func testSentenceBoundaryInsideGraphemeKeepsWordRangesValid() throws {
        let script = ReadAlongScript(timings: NarrationTimings(segments: [
            TimedSegment(index: 0, text: "One!", start: 0, duration: 1, words: []),
            TimedSegment(index: 1, text: "\u{1F3FD} Two.", start: 1, duration: 1,
                         words: [TimedWord(text: "Two", start: 0, end: 1)], paragraphSeparator: ""),
        ]))
        let place = try XCTUnwrap(script.locate(time: 1.2))
        let sentence = script.sentences[place.sentence]
        XCTAssertEqual(String(Array(sentence.text)[try XCTUnwrap(place.word)]), "Two")
    }

    func testMalformedSeparatorsCannotInsertTextOrBridgeChapters() throws {
        let parts = ["", "not whitespace", "\n", " "].enumerated().map { index, separator in
            TimedSegment(index: index, text: "part", start: Double(index), duration: 1, words: [],
                         paragraphSeparator: separator)
        }
        let script = ReadAlongScript(timings: NarrationTimings(segments: parts))
        XCTAssertEqual(script.sentences.map(\.text), ["part", "part", "part part"])
        let chapter = NarrationTimings(segments: [parts[0]])
        let next = chapter.offset(by: 1, startingAt: 1)
        XCTAssertNil(next.segments.first?.paragraphSeparator)
        var timeline = ProgressiveTimeline()
        for index in 0..<2 {
            timeline.append(chapterIndex: index, url: URL(fileURLWithPath: "part.wav"), timing: parts[0])
        }
        XCTAssertEqual(ReadAlongSession.script(for: timeline).sentences.map(\.paragraph), [0, 1])
    }

    func testLegacySegmentsKeepSeparateParagraphsEvenWithoutPunctuation() throws {
        let json = """
        {"segments":[
            {"index":0,"start":0,"duration":1,"text":"Only","words":[]},
            {"index":1,"start":1,"duration":1,"text":"one","words":[]}
        ]}
        """
        let timings = try JSONDecoder().decode(NarrationTimings.self, from: Data(json.utf8))
        let script = ReadAlongScript(timings: timings)
        XCTAssertEqual(script.sentences.map(\.paragraph), [0, 1])
        XCTAssertEqual(script.sentences.map(\.text), ["Only", "one"])
    }

    func testStreamRestoresOriginalTextAndMatchesAssembledChapters() async throws {
        let message = """
        {"event":"segment","path":"part.wav","index":1,"start":0.05,"duration":0.05,
         "text":"May ah.","paragraphSeparator":" "}
        """
        let event = try JSONDecoder().decode(ProcessBackendClient.Event.self, from: Data(message.utf8))
        guard case .segment(let spoken) = event.generationEvent else { return XCTFail("Missing segment") }
        var pronounced = PronouncedText("Hello Maia.", pronunciations: [Pronunciation(match: "Maia", say: "May ah")])
        let restored = pronounced.restore(spoken.timing)
        let first = TimedSegment(index: 0, text: "Hello", start: 0, duration: 0.05, words: [])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var urls: [URL] = []
        var timeline = ProgressiveTimeline()
        for chapter in 0..<2 {
            let url = try await ImmediateGenerator().generate(
                chapter: "chapter", in: directory.appendingPathComponent("part-\(chapter)")
            )
            timeline.append(chapterIndex: chapter, url: url, timing: first)
            timeline.append(chapterIndex: chapter, url: url, timing: restored)
            let timings = NarrationTimings(segments: [first, restored].map { $0.estimatingMissingWords() })
            try timings.save(beside: url)
            urls.append(url)
        }
        let stream = ReadAlongSession.script(for: timeline)
        XCTAssertEqual(stream.sentences.map(\.text), ["Hello Maia.", "Hello Maia."])
        XCTAssertEqual(stream.sentences.map(\.paragraph), [0, 1])
        XCTAssertEqual(stream.locate(time: 0.16), ReadAlongPlace(sentence: 1, word: 6..<10))

        let result = try BookAudioAssembler.assemble(urls, in: directory)
        let saved = try XCTUnwrap(NarrationTimings.load(beside: result.url))
        XCTAssertEqual(ReadAlongScript(timings: saved), stream)
    }
}
