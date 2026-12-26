import AttenCore
import XCTest
@testable import Atten

@MainActor
final class LibraryListeningTests: XCTestCase {
    func testResumeSkipsUnavailableFinishedAndUnstartedBooks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func recording(_ position: Double, age: TimeInterval) throws -> BookRecord {
            let url = try ListeningTests.silentAudio(seconds: 10, in: root)
            var book = BookRecord(title: "Shared title", format: .document, sourcePath: url.path,
                                  chapters: [BookChapter(title: "One", text: "A paragraph.")],
                                  voiceID: "af_heart", speed: 1, audioFormat: .wav)
            book.audioPath = url.path
            book.chapters[0].startTime = 0
            book.chapters[0].endTime = 10
            book.lastListenedAt = Date().addingTimeInterval(-age)
            book.listeningPosition = position
            return book
        }

        let old = try recording(1, age: 60)
        let recent = try recording(3, age: 30)
        let missing = try recording(5, age: 15)
        try FileManager.default.removeItem(at: XCTUnwrap(missing.audioURL))
        let excluded = try [missing, recording(10, age: 5), recording(0, age: 0)]
        XCTAssertNil(ListeningSelection.book(in: excluded, playing: nil, activeURL: nil, isPlaying: false))
        let shelf = excluded + [old, recent]
        XCTAssertEqual(ListeningSelection.book(in: shelf, playing: nil, activeURL: nil, isPlaying: false), recent)
        XCTAssertEqual(ListeningSelection.book(in: shelf, playing: old, activeURL: old.audioURL, isPlaying: true), old)
        var replaced = old
        replaced.audioPath = nil
        XCTAssertEqual(ListeningSelection.book(in: [replaced, recent], playing: old,
                                              activeURL: old.audioURL, isPlaying: true), recent)
    }

    func testPrintsAreBoundedAndReused() async throws {
        let jackets = Set((0..<1000).map { LibraryPlate.jacket(for: String($0)) })
        XCTAssertEqual(jackets, [.tide, .orbit, .fold, .loop])
        for plate in LibraryPlate.allCases {
            let first = await LibraryPress.shared.image(for: plate)
            let second = await LibraryPress.shared.image(for: plate)
            XCTAssertNotNil(first)
            XCTAssertTrue(first === second)
            XCTAssertEqual(first?.bitsPerPixel, 8)
        }
    }
}
