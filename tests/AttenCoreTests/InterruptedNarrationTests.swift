import AttenCore
import Foundation
import XCTest
@testable import Atten

/// Each launch creates a new player, generator and shelf over the same files.
/// The third chapter is playable but has not yet been checkpointed at quit.
@MainActor
final class InterruptedNarrationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("AttenInterrupted-\(UUID().uuidString)")
    private let suite = "AttenInterrupted.\(UUID().uuidString)"
    private let text = ["The rain stopped.", "The tide turned.", "The boat returned."]
    private let id = UUID()
    private var directories: AppDirectories { AppDirectories(applicationSupport: root) }
    private var model: AppModel!
    private var generator: HeldChapterGenerator!

    override func setUp() async throws {
        try directories.prepare()
        let source = directories.bookSources.appendingPathComponent("Harbour.txt")
        try text.joined(separator: "\n\n").write(to: source, atomically: true, encoding: .utf8)
        let book = BookRecord(
            id: id, title: "Harbour", format: .document, sourcePath: source.path,
            chapters: text.map { BookChapter(title: $0, text: $0) },
            voiceID: "af_heart", speed: 1, audioFormat: .wav
        )
        try await BookLibraryStore(fileURL: directories.booksFile).save([book])
        try await launch()
        model.bookshelf.addBookmark(at: ReadingLocation(chapterIndex: 0, paragraphIndex: 0), excerpt: text[0], in: id)
    }

    override func tearDown() async throws {
        defer {
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        if model != nil { try await quit() }
    }

    func testQuitInSavedChapterRestoresBeforeAssemblyAndAfterAnotherLaunch() async throws {
        try await interrupt(at: 5.25)
        try await resume(at: 5.25, chapter: 1)
        try await finishAndReopen(at: 5.25)
    }

    func testQuitInUnfinishedChapterRestoresWhenItsSpeechReturns() async throws {
        try await interrupt(at: 10.25)
        try await resume(at: 10.25, chapter: 2)
        try await finishAndReopen(at: 10.25)
    }

    func testLaterSeekWinsEvenWhenItRewindsIntoAnEarlierChapter() async throws {
        try await interrupt(at: 10.25)
        try await resume(at: 10.25, chapter: 2)
        model.progressivePlayer.seek(to: 1.5)
        try await finishAndReopen(at: 1.5)
    }

    func testPreparingWithoutListeningDoesNotStartAPlaybackSession() async throws {
        try await interrupt(at: nil)
        model.bookshelf.resumeNarration(id)
        try await waitForThirdChapter()
        XCTAssertEqual(model.progressivePlayer.state, .idle)
        generator.finishChapter()
        try await waitUntil { !self.model.bookshelf.isNarrating }
        try await relaunch()
        let book = try XCTUnwrap(model.bookshelf.book(id: id))
        XCTAssertTrue(book.hasBookAudio)
        XCTAssertNil(book.lastListenedAt)
        XCTAssertTrue(model.queue.isEmpty)
    }

    func testQuittingAReplacementPreservesTheOriginalRecordingAndItsPlace() async throws {
        model.bookshelf.narrate(id, useMPS: false)
        try await waitForThirdChapter()
        generator.finishChapter()
        try await waitUntil { !self.model.bookshelf.isNarrating }
        let original = try XCTUnwrap(model.bookshelf.book(id: id))
        let file = try XCTUnwrap(original.audioURL)
        let bytes = try Data(contentsOf: file)
        model.bookshelf.saveListeningPosition(1.25, for: id)
        model.bookshelf.updateVoice("af_bella", for: id)
        try await interrupt(at: 6.5)
        let restored = try XCTUnwrap(model.bookshelf.book(id: id))
        XCTAssertEqual(restored.audioURL, file)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(restored.listeningPosition, 1.25, accuracy: 0.01)
        XCTAssertEqual(model.playbackPosition, 1.25, accuracy: 0.01)
    }

    func testMissingLookaheadNeverRestartsAtZeroOnRetry() async throws {
        try await interrupt(at: 1.75)
        try await resume(at: 1.75, chapter: 0)
        let player = model.progressivePlayer
        let second = try XCTUnwrap(model.bookshelf.books.first?.chapters[1].audioURL)
        let held = root.appendingPathComponent("held.wav")
        try FileManager.default.moveItem(at: second, to: held)
        for _ in 0..<2 {
            player.play()
            XCTAssertEqual(player.state, .paused)
            XCTAssertEqual(player.scheduledFileCount, 0)
            XCTAssertEqual(player.currentTime, 1.75, accuracy: 0.01)
        }
        try FileManager.default.moveItem(at: held, to: second)
        player.play()
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThanOrEqual(player.currentTime, 1.75)
        player.pause()
    }

    func testMissingTimingKeepsEarlierVerifiedAudioOnly() async throws {
        try await interrupt(at: 1.75)
        let second = try XCTUnwrap(model.bookshelf.books.first?.chapters[1].audioURL)
        try FileManager.default.removeItem(at: NarrationTimings.sidecarURL(for: second))
        model.bookshelf.resumeNarration(id)
        try await waitUntil { self.generator.requests == [self.text[2]] }
        let player = model.progressivePlayer
        XCTAssertEqual(player.timeline.placed.map(\.chapterIndex), [0])
        XCTAssertEqual(player.state, .paused)
        try await finishAndReopen(at: 1.75)
    }

    func testAnotherSelectedTrackKeepsPlayingWhenAssemblyFinishes() async throws {
        try await interrupt(at: 5.25)
        let audio = try ListeningTests.silentAudio(seconds: 30, in: root)
        model.play(tracks: [PlaybackTrack(url: audio)], atPosition: 3)
        XCTAssertTrue(model.isPlaying)
        try await resume(at: 5.25, chapter: 1)
        generator.finishChapter()
        try await waitUntil { !self.model.bookshelf.isNarrating }
        XCTAssertEqual(model.queue.current?.url, audio)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(try XCTUnwrap(model.bookshelf.book(id: id)).listeningPosition, 5.25, accuracy: 0.01)
    }

    func testInvalidMarkerCannotInvalidateTheBookOrMovePlayback() async throws {
        try await interrupt(at: 5.25)
        let book = try XCTUnwrap(model.bookshelf.book(id: id))
        let place = try XCTUnwrap(book.pendingPlace)
        for (words, length) in [(text[1], 3.5), ("A different passage.", 4.0)] {
            let changed = TimedSegment(index: 0, text: words, start: 0, duration: length, words: [])
            XCTAssertFalse(place.matches(changed, voiceID: book.voiceID))
        }
        let encoded = try JSONEncoder().encode(book)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields["pendingPlace"] = ["position": -12]
        let decoded = try JSONDecoder().decode(BookRecord.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertEqual(decoded.chapters, book.chapters)
        XCTAssertEqual(decoded.bookmarks, book.bookmarks)
        XCTAssertNil(decoded.pendingPlace)
    }

    func testChangedVoiceDiscardsThePendingPlace() async throws {
        try await interrupt(at: 5.25)
        XCTAssertNotNil(model.bookshelf.book(id: id)?.pendingPlace)
        model.bookshelf.updateVoice("af_bella", for: id)
        XCTAssertNil(model.bookshelf.book(id: id)?.pendingPlace)
        model.bookshelf.narrate(id, useMPS: false)
        try await waitForThirdChapter()
        XCTAssertEqual(model.progressivePlayer.state, .idle)
        XCTAssertEqual(model.progressivePlayer.position, 0)
    }

    func testFinalSaveFailureKeepsThePlaceForAnAssemblyOnlyRetry() async throws {
        try await interrupt(at: 5.25)
        try await quit()
        let file = directories.booksFile
        let backup = root.appendingPathComponent("saved-books.json")
        let completing = HeldChapterGenerator(audio: try ListeningTests.silentAudio(seconds: 4, in: root), heldText: "")
        let failing = BookshelfModel(directories: directories, generator: completing, assembler: { urls, directory in
            let result = try BookAudioAssembler.assemble(urls, in: directory)
            try FileManager.default.moveItem(at: file, to: backup)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            return result
        })
        await failing.load()
        failing.resumeNarration(id)
        try await waitUntil { !failing.isNarrating }
        do {
            try await failing.flushPersistence()
            XCTFail("The metadata destination is a directory")
        } catch {}
        XCTAssertNotNil(failing.book(id: id)?.pendingPlace)
        XCTAssertEqual(failing.book(id: id)?.narratedCount, 3)
        XCTAssertNil(failing.book(id: id)?.audioPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        try await launch()
        XCTAssertEqual(model.bookshelf.book(id: id)?.narratedCount, 3)
        model.bookshelf.narrate(id, useMPS: false)
        try await waitUntil { !self.model.bookshelf.isNarrating }
        XCTAssertTrue(generator.requests.isEmpty)
        XCTAssertNil(model.bookshelf.book(id: id)?.pendingPlace)
        XCTAssertEqual(model.playbackPosition, 5.25, accuracy: 0.01)
    }

    private func launch() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        generator = HeldChapterGenerator(audio: try ListeningTests.silentAudio(seconds: 4, in: root), heldText: text[2])
        model = AppModel(directories: directories, settingsStore: SettingsStore(defaults: defaults), generator: generator)
        model.narrationNotifier.isAppFrontmost = { true }
        model.setPlaybackVolume(0)
        await model.bookshelf.load()
        model.restoreStartupPlayback()
        XCTAssertFalse(model.isPlaying || model.progressivePlayer.isPlaying)
        XCTAssertTrue(generator.requests.isEmpty)
    }

    private func quit() async throws {
        model.prepareForTermination()
        try await model.saveStartupDraftIfNeeded()
        try await model.bookshelf.stopAndSave()
        model = nil
    }

    private func relaunch() async throws {
        try await quit()
        try await launch()
        XCTAssertEqual(model.bookshelf.book(id: id)?.bookmarks.count, 1)
    }

    private func interrupt(at position: TimeInterval?) async throws {
        model.bookshelf.narrate(id, useMPS: false)
        try await waitForThirdChapter()
        if let position {
            model.progressivePlayer.seek(to: position)
            XCTAssertEqual(model.progressivePlayer.state, .paused)
            XCTAssertEqual(model.progressivePlayer.position, position, accuracy: 0.01)
        }
        try await relaunch()
        XCTAssertTrue(model.bookshelf.isPaused(id))
        XCTAssertEqual(model.bookshelf.book(id: id)?.narratedCount, 2)
    }

    private func resume(at position: TimeInterval, chapter: Int) async throws {
        model.bookshelf.resumeNarration(id)
        try await waitForThirdChapter()
        XCTAssertEqual(generator.requests, [text[2]])
        let player = model.progressivePlayer
        XCTAssertEqual(player.state, .paused)
        XCTAssertEqual(player.activeSentence?.chapterIndex, chapter)
        XCTAssertEqual(player.currentTime, position, accuracy: 0.01)
    }

    private func finishAndReopen(at position: TimeInterval) async throws {
        generator.finishChapter()
        try await waitUntil { !self.model.bookshelf.isNarrating }
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.playbackPosition, position, accuracy: 0.01)
        try await relaunch()
        let book = try XCTUnwrap(model.bookshelf.book(id: id))
        XCTAssertTrue(book.hasBookAudio)
        XCTAssertEqual(book.listeningPosition, position, accuracy: 0.01)
        XCTAssertEqual(model.playbackPosition, position, accuracy: 0.01)
    }

    private func waitForThirdChapter() async throws {
        try await waitUntil { self.model.progressivePlayer.timeline.placed.last?.chapterIndex == 2 }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(model.bookshelf.errorMessage ?? "Timed out waiting for narration")
        throw CancellationError()
    }
}

/// Delivers a real WAV segment, withholding only the final completion event.
private final class HeldChapterGenerator: TTSGenerating, @unchecked Sendable {
    private typealias Stream = AsyncThrowingStream<GenerationEvent, Error>
    private let audio: URL
    private let heldText: String
    private let lock = NSLock()
    private var pending: (Stream.Continuation, URL)?
    private var texts: [String] = []
    var requests: [String] { lock.withLock { texts } }

    init(audio: URL, heldText: String) {
        self.audio = audio
        self.heldText = heldText
    }

    func generate(_ request: GenerationRequest) async throws -> GenerationOutput {
        throw BackendError.cancelled
    }

    func generateStream(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        lock.withLock { texts.append(request.text) }
        return Stream { continuation in
            do {
                let directory = try XCTUnwrap(request.segmentsDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let segment = directory.appendingPathComponent("segment.wav")
                let chapter = request.outputDirectory.appendingPathComponent("chapter.wav")
                try FileManager.default.copyItem(at: audio, to: segment)
                try FileManager.default.copyItem(at: audio, to: chapter)
                let timing = TimedSegment(index: 0, text: request.text, start: 0, duration: 4, words: [])
                if request.text == heldText { lock.withLock { pending = (continuation, chapter) } }
                continuation.yield(.segment(SegmentReady(url: segment, timing: timing)))
                if request.text != heldText {
                    continuation.yield(.completed(chapter))
                    continuation.finish()
                }
            } catch { continuation.finish(throwing: error) }
        }
    }

    private func takePending() -> (Stream.Continuation, URL)? {
        lock.withLock {
            defer { pending = nil }
            return pending
        }
    }

    func finishChapter() {
        guard let (continuation, chapter) = takePending() else { return }
        continuation.yield(.completed(chapter))
        continuation.finish()
    }

    func cancel() {
        takePending()?.0.finish(throwing: BackendError.cancelled)
    }
}
