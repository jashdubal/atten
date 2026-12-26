import AttenCore
import Foundation
import XCTest
@testable import Atten

/// `ProgressivePlayer` schedules real (if silent) segment WAVs onto an
/// `AVAudioEngine` as they land — these cover the state machine that lets
/// Create's inspector and the mini player listen while a narration is still
/// being generated (P5).
@MainActor
final class ProgressivePlayerTests: XCTestCase {
    func testPrerollCannotMoveBeforeTheSelectedPosition() async throws {
        let directory = try makeDirectory()
        let player = ProgressivePlayer()
        defer { player.stop() }
        let file = try ListeningTests.silentAudio(seconds: 5, in: directory)
        player.receive(bookID: UUID(), chapterIndex: 0, segment: SegmentReady(
            url: file, timing: TimedSegment(index: 0, text: "First.", start: 0, duration: 5, words: [])
        ))
        player.play()
        XCTAssertNotNil(player.timeline.index(at: player.currentTime))
        player.pause()
        XCTAssertGreaterThanOrEqual(player.position, 0)

        player.play()
        player.seek(to: 3)
        XCTAssertGreaterThanOrEqual(player.currentTime, 3)
        player.seek(to: 1)
        XCTAssertEqual(player.position, 1)
        XCTAssertGreaterThanOrEqual(player.currentTime, 1)
        let deadline = ContinuousClock.now + .seconds(2)
        while player.currentTime <= 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(player.currentTime, 1)
        player.seek(to: 0.5)
        XCTAssertGreaterThanOrEqual(player.handoff().position, 0.5)
    }

    func testOnlyABoundedWindowOfFilesIsScheduled() async throws {
        let directory = try makeDirectory()
        let player = ProgressivePlayer()
        let book = UUID()
        defer { player.stop() }
        let file = try ListeningTests.silentAudio(seconds: 0.1, in: directory)
        let count = 3 * ProgressivePlayer.lookahead
        for i in 0..<count {
            let timing = TimedSegment(index: i, text: "Words.", start: Double(i) / 10, duration: 0.1, words: [])
            player.receive(bookID: book, chapterIndex: 0, segment: SegmentReady(url: file, timing: timing))
        }
        XCTAssertEqual(player.scheduledFileCount, 0)
        player.play()
        XCTAssertEqual(player.scheduledFileCount, ProgressivePlayer.lookahead)
        player.pause()
        player.seek(to: 0.2)
        XCTAssertEqual(player.scheduledFileCount, ProgressivePlayer.lookahead)

        // The first window is already scheduled. The rest must come from
        // the correct offset in the consolidated chapter, without a repeat.
        let chapter = try ListeningTests.silentAudio(seconds: Double(count) / 10, in: directory)
        player.checkpoint(bookID: book, chapter: 0, file: chapter)
        try FileManager.default.removeItem(at: file)
        player.play()
        let deadline = ContinuousClock.now + .seconds(6)
        while player.state == .playing, ContinuousClock.now < deadline {
            XCTAssertLessThanOrEqual(player.scheduledFileCount, ProgressivePlayer.lookahead)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.state, .catchingUp)
        XCTAssertEqual(player.scheduledFileCount, 0)
        XCTAssertEqual(player.position, Double(count) / 10, accuracy: 0.001)
    }

    func testAMissingRefillPausesAtTheGapAndCanResume() async throws {
        let directory = try makeDirectory()
        let player = ProgressivePlayer()
        let book = UUID()
        defer { player.stop() }
        let file = try ListeningTests.silentAudio(seconds: 0.1, in: directory)
        let missing = directory.appendingPathComponent("restore.wav")
        try FileManager.default.copyItem(at: file, to: missing)
        let window = ProgressivePlayer.lookahead
        for i in 0..<(3 * window) {
            let timing = TimedSegment(index: i, text: "A sentence.", start: Double(i) / 10, duration: 0.1, words: [])
            let segment = SegmentReady(url: i == window ? missing : file, timing: timing)
            player.receive(bookID: book, chapterIndex: 0, segment: segment)
        }
        try FileManager.default.removeItem(at: missing)
        player.play()
        let deadline = ContinuousClock.now + .seconds(8)
        while player.state == .playing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.state, .paused)
        XCTAssertEqual(player.position, Double(window) / 10, accuracy: 0.001)
        try FileManager.default.copyItem(at: file, to: missing)
        player.play()
        XCTAssertEqual(player.state, .playing)
        while player.state == .playing, ContinuousClock.now < deadline {
            XCTAssertLessThanOrEqual(player.scheduledFileCount, window)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.state, .catchingUp)
        XCTAssertEqual(player.scheduledFileCount, 0)
    }

    func testTruncatedCheckpointCannotMarkAnEntireChapterAsHeard() throws {
        let directory = try makeDirectory()
        let player = ProgressivePlayer()
        let book = UUID()
        defer { player.stop() }
        let file = try ListeningTests.silentAudio(seconds: 0.1, in: directory)
        for i in 0..<2 {
            let timing = TimedSegment(index: i, text: "Words.", start: Double(i) / 10, duration: 0.1, words: [])
            player.receive(bookID: book, chapterIndex: 0, segment: SegmentReady(url: file, timing: timing))
        }
        player.checkpoint(bookID: book, chapter: 0, file: file)
        player.play()
        XCTAssertEqual(player.state, .paused)
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(player.scheduledFileCount, 0)
    }

    func testMissingSegmentDoesNotAdvertisePlayback() throws {
        let player = ProgressivePlayer()
        let missing = try makeDirectory().appendingPathComponent("missing.wav")
        player.receive(bookID: UUID(), chapterIndex: 0, segment: SegmentReady(
            url: missing, timing: TimedSegment(index: 0, text: "First.", start: 0, duration: 1, words: [])
        ))
        XCTAssertNil(player.bookID)
        XCTAssertEqual(player.duration, 0)
        XCTAssertEqual(player.state, .idle)
    }

    func testPlayIsPossibleAssoonAsTheFirstSegmentArrives() async throws {
        let player = ProgressivePlayer()
        let bookID = UUID()
        let generator = ImmediateGenerator()
        let directory = try makeDirectory()

        XCTAssertFalse(player.isPlaying)

        let segment = try await makeSegment(generator, in: directory, text: "First sentence.", start: 0, duration: 0.1)
        player.receive(bookID: bookID, chapterIndex: 0, segment: segment)

        XCTAssertEqual(player.bookID, bookID)
        XCTAssertEqual(player.duration, 0.1, accuracy: 0.001)
        player.play()
        XCTAssertTrue(player.isPlaying)
        player.pause()
    }

    func testDurationGrowsAcrossChaptersInOneContinuousTimeline() async throws {
        let player = ProgressivePlayer()
        let bookID = UUID()
        let generator = ImmediateGenerator()
        let directory = try makeDirectory()

        player.receive(bookID: bookID, chapterIndex: 0, segment: try await makeSegment(generator, in: directory, text: "One.", start: 0, duration: 0.1))
        player.receive(bookID: bookID, chapterIndex: 0, segment: try await makeSegment(generator, in: directory, text: "Two.", start: 0.1, duration: 0.1))
        XCTAssertEqual(player.duration, 0.2, accuracy: 0.001)

        // A new chapter's own segment timing restarts at zero; the virtual
        // timeline should still run on from where chapter 0 left off.
        player.receive(bookID: bookID, chapterIndex: 1, segment: try await makeSegment(generator, in: directory, text: "Next chapter.", start: 0, duration: 0.1))
        XCTAssertEqual(player.duration, 0.3, accuracy: 0.001)
    }

    func testSeekingBeyondWhatHasBeenGeneratedClampsToTheEnd() async throws {
        let player = ProgressivePlayer()
        let bookID = UUID()
        let generator = ImmediateGenerator()
        let directory = try makeDirectory()
        player.receive(bookID: bookID, chapterIndex: 0, segment: try await makeSegment(generator, in: directory, text: "Only sentence.", start: 0, duration: 0.1))

        player.seek(to: 10)

        XCTAssertEqual(player.position, player.duration, accuracy: 0.001)
    }

    func testPausingFreezesPositionUntilResumed() async throws {
        let player = ProgressivePlayer()
        let bookID = UUID()
        let generator = ImmediateGenerator()
        let directory = try makeDirectory()
        player.receive(bookID: bookID, chapterIndex: 0, segment: try await makeSegment(generator, in: directory, text: "One.", start: 0, duration: 2))

        player.play()
        try await Task.sleep(for: .milliseconds(150))
        player.pause()
        let frozen = player.position
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(player.position, frozen, accuracy: 0.001, "position moved while paused")
    }

    /// Reaching the end of what has been generated shows a "catching up"
    /// state, not an error, and it resumes the moment more audio arrives.
    func testRunningOutOfGeneratedAudioCatchesUpRatherThanErroring() async throws {
        let player = ProgressivePlayer()
        let bookID = UUID()
        let generator = ImmediateGenerator()
        let directory = try makeDirectory()
        player.receive(bookID: bookID, chapterIndex: 0, segment: try await makeSegment(generator, in: directory, text: "Short.", start: 0, duration: 0.1))

        player.play()
        // Wait for the audio completion callback, which may arrive after
        // the WAV's duration when the device or main actor is busy.
        let deadline = ContinuousClock.now + .seconds(2)
        while player.state == .playing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(player.state, .catchingUp)
        XCTAssertTrue(player.isPlaying, "catching up should still read as playing, not stopped")

        player.receive(bookID: bookID, chapterIndex: 0, segment: try await makeSegment(generator, in: directory, text: "More.", start: 0.1, duration: 0.1))

        XCTAssertEqual(player.state, .playing)
    }

    func testSeekUsesCheckpointAfterSegmentCleanupAndIgnoresStaleCompletions() async throws {
        let directory = try makeDirectory()
        let player = ProgressivePlayer()
        let id = UUID()
        defer { player.stop() }
        let first = try ListeningTests.silentAudio(seconds: 1, in: directory)
        let second = try ListeningTests.silentAudio(seconds: 1, in: directory)
        for (index, url) in [first, second].enumerated() {
            player.receive(bookID: id, chapterIndex: 0, segment: SegmentReady(
                url: url, timing: TimedSegment(index: index, text: "One.", start: Double(index), duration: 1, words: [])
            ))
        }
        let chapter = try ListeningTests.silentAudio(seconds: 2, in: directory)
        player.checkpoint(bookID: id, chapter: 0, file: chapter)
        try FileManager.default.removeItem(at: first)
        try FileManager.default.removeItem(at: second)
        player.play()
        player.seek(to: 1.2)
        player.seek(to: 0.5)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(player.state, .playing)
        XCTAssertGreaterThan(player.currentTime, 0.5)
        player.pause()
        let position = player.position
        try FileManager.default.removeItem(at: chapter)
        player.seek(to: 1.5)
        XCTAssertEqual(player.position, position, "Unavailable sources must leave the active queue intact")
    }

    func testHandoffReportsPositionAndClearsTheEngine() async throws {
        let player = ProgressivePlayer()
        let bookID = UUID()
        let directory = try makeDirectory()
        let file = try ListeningTests.silentAudio(seconds: 1, in: directory)
        player.receive(bookID: bookID, chapterIndex: 0, segment: SegmentReady(
            url: file, timing: TimedSegment(index: 0, text: "One.", start: 0, duration: 1, words: [])
        ))
        player.seek(to: 0.4)

        let handoff = player.handoff()

        XCTAssertEqual(handoff.position, 0.4, accuracy: 0.001)
        XCTAssertFalse(handoff.wasPlaying)
        XCTAssertNil(player.bookID)
        XCTAssertEqual(player.duration, 0)
    }

    func testASegmentForADifferentBookStartsOver() async throws {
        let player = ProgressivePlayer()
        let generator = ImmediateGenerator()
        let directory = try makeDirectory()
        player.receive(bookID: UUID(), chapterIndex: 0, segment: try await makeSegment(generator, in: directory, text: "Old book.", start: 0, duration: 5))

        let newBook = UUID()
        player.receive(bookID: newBook, chapterIndex: 0, segment: try await makeSegment(generator, in: directory, text: "New book.", start: 0, duration: 0.1))

        XCTAssertEqual(player.bookID, newBook)
        XCTAssertEqual(player.duration, 0.1, accuracy: 0.001)
    }

    func testStopClearsAnInProgressFollow() async throws {
        let player = ProgressivePlayer()
        let generator = ImmediateGenerator()
        let directory = try makeDirectory()
        player.receive(bookID: UUID(), chapterIndex: 0, segment: try await makeSegment(generator, in: directory, text: "Text.", start: 0, duration: 1))

        player.stop()

        XCTAssertNil(player.bookID)
        XCTAssertEqual(player.state, .idle)
        XCTAssertFalse(player.isPlaying)
    }

    // MARK: -

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AttenProgressivePlayerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// A real (if silent) segment WAV, wrapped with the timing metadata a
    /// test wants — the file's own length does not need to match `duration`
    /// for the player's virtual timeline to be exercised.
    private func makeSegment(
        _ generator: ImmediateGenerator, in directory: URL, text: String, start: Double, duration: Double
    ) async throws -> SegmentReady {
        let url = try await generator.generate(chapter: "seg-\(UUID().uuidString)", in: directory)
        return SegmentReady(url: url, timing: TimedSegment(index: 0, text: text, start: start, duration: duration, words: []))
    }
}
