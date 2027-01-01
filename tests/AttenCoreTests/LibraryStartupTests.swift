import AttenCore
import Foundation
import XCTest
@testable import Atten

@MainActor
final class LibraryStartupTests: XCTestCase {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var directories: AppDirectories {
        AppDirectories(applicationSupport: root.appendingPathComponent("Support"))
    }
    private var settings: AppSettings { AppSettings(outputDirectory: directories.defaultExports.path) }
    private let original = "First paragraph.\n\nKeep this place."
    private var prior: BookRecord!

    override func setUp() async throws {
        try directories.prepare()
        let shelf = makeShelf()
        await shelf.load()
        let source = try write(original, named: "original.txt")
        await shelf.importBook(from: source, defaults: settings)
        let id = try XCTUnwrap(shelf.books.first?.id)
        let location = ReadingLocation(chapterIndex: 0, paragraphIndex: 1)
        shelf.addBookmark(at: location, excerpt: "Keep this place.", in: id)
        shelf.updateReadingLocation(location, for: id)
        // Only positions.json has this latest listening position at startup.
        shelf.saveListeningPosition(37, for: id)
        try await shelf.stopAndSave()
        prior = try XCTUnwrap(shelf.book(id: id))
        XCTAssertEqual(prior.lastLocation, location)
        XCTAssertEqual(prior.bookmarks.count, 1)
        XCTAssertEqual(prior.listeningPosition, 37)
    }

    override func tearDown() async throws {
        try files.removeItem(at: root)
    }

    func testConcurrentLoadAndImportKeepBothBooksAfterQuit() async throws {
        let shelf = makeShelf()
        let incoming = try write("Another book.", named: "another.txt")
        async let loading: Void = shelf.load()
        let result = await shelf.importBook(from: incoming, defaults: settings)
        await loading
        guard case let .imported(added) = result else { return XCTFail("Expected a distinct book") }
        XCTAssertEqual(shelf.book(id: prior.id), prior)
        XCTAssertEqual(shelf.book(id: added.id), added)
        try await checkRelaunch(shelf, added: [added])
    }

    func testImportBeforeExplicitLoadMatchesTheExistingBook() async throws {
        let shelf = makeShelf()
        let copy = try write(original, named: "renamed.txt")
        let result = await shelf.importBook(from: copy, defaults: settings)
        XCTAssertEqual(result, .alreadyInLibrary(prior.id))
        XCTAssertEqual(shelf.books, [prior])
        XCTAssertEqual(try sources(), [prior.sourceURL.lastPathComponent])
        try await checkRelaunch(shelf)
    }

    func testRepeatedLoadDoesNotReplaceAnAlreadyLoadedLibrary() async throws {
        let shelf = makeShelf()
        await shelf.load()
        let backup = root.appendingPathComponent("saved.json")
        try files.moveItem(at: directories.booksFile, to: backup)
        await shelf.load()
        XCTAssertEqual(shelf.books, [prior])
        try files.moveItem(at: backup, to: directories.booksFile)
        try await checkRelaunch(shelf)
    }

    func testDraftBeforeLoadLeavesTheIndexAndSourcesUntouched() async throws {
        let shelf = makeShelf()
        let before = try Data(contentsOf: directories.booksFile)
        XCTAssertThrowsError(try saveDraft(on: shelf))
        XCTAssertTrue(shelf.books.isEmpty)
        XCTAssertEqual(try Data(contentsOf: directories.booksFile), before)
        XCTAssertEqual(try sources(), [prior.sourceURL.lastPathComponent])
        await shelf.load()
        let draft = try saveDraft(on: shelf)
        try await checkRelaunch(shelf, added: [draft])
    }

    func testUnreadableIndexBlocksWritesUntilTheSameShelfCanRetry() async throws {
        let shelf = makeShelf()
        let incoming = try write("Another book.", named: "another.txt")
        let backup = root.appendingPathComponent("saved.json")
        try files.moveItem(at: directories.booksFile, to: backup)
        try files.createDirectory(at: directories.booksFile, withIntermediateDirectories: false)
        await shelf.load()
        XCTAssertNotNil(shelf.errorMessage)
        XCTAssertThrowsError(try saveDraft(on: shelf))
        let blocked = await shelf.importBook(from: incoming, defaults: settings)
        XCTAssertNil(blocked)
        XCTAssertNotNil(shelf.errorMessage)
        XCTAssertFalse(shelf.isImporting)
        XCTAssertTrue(shelf.books.isEmpty)
        XCTAssertEqual(try sources(), [prior.sourceURL.lastPathComponent])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: directories.booksFile.path), [])
        try files.removeItem(at: directories.booksFile)
        try files.moveItem(at: backup, to: directories.booksFile)

        await shelf.load()
        XCTAssertEqual(shelf.books, [prior])
        let result = await shelf.importBook(from: incoming, defaults: settings)
        guard case let .imported(added) = result else { return XCTFail("Expected retry to succeed") }
        let draft = try saveDraft(on: shelf)
        try await checkRelaunch(shelf, added: [added, draft])
    }

    func testMultipleOpenEventsWaitForEachOtherAfterAFailedImport() async throws {
        let shelf = makeShelf()
        let invalid = try write("Not a PDF", named: "invalid.pdf")
        let first = try write("One.", named: "one.txt")
        let second = try write("Two.", named: "two.txt")
        let settings = self.settings
        async let bad = shelf.importBook(from: invalid, defaults: settings)
        async let one = shelf.importBook(from: first, defaults: settings)
        async let two = shelf.importBook(from: second, defaults: settings)
        let results = await (bad, one, two)
        XCTAssertNil(results.0)
        guard case let .imported(a) = results.1, case let .imported(b) = results.2 else {
            return XCTFail("Both documents should have been added")
        }
        XCTAssertFalse(shelf.isImporting)
        try await checkRelaunch(shelf, added: [a, b])
    }

    func testQuittingWithAnEarlyEditLoadsTheShelfBeforeSavingTheDraft() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(directories: directories, settingsStore: SettingsStore(defaults: defaults),
                           generator: ImmediateGenerator())
        app.createFlow.text = "Typed during startup."
        try await app.saveStartupDraftIfNeeded()
        let draft = try XCTUnwrap(app.bookshelf.books.first { $0.id != prior.id })
        XCTAssertEqual(draft.chapters.first?.text, "Typed during startup.")
        try await checkRelaunch(app.bookshelf, added: [draft])
    }

    func testQuitRetriesAnEarlySaveRefusedBeforeTheShelfLoaded() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(directories: directories, settingsStore: SettingsStore(defaults: defaults),
                           generator: ImmediateGenerator())
        app.createFlow.text = "Keep the edit."
        app.createFlow.saveNow()
        XCTAssertFalse(app.createFlow.isSaved)
        await app.bookshelf.load()
        try await app.saveStartupDraftIfNeeded()
        let draft = try XCTUnwrap(app.bookshelf.books.first { $0.id != prior.id })
        XCTAssertEqual(draft.chapters.first?.text, "Keep the edit.")
        try await checkRelaunch(app.bookshelf, added: [draft])
    }

    func testStartupDoesNotReplaceASelectionMadeAfterTheShelfLoaded() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(directories: directories, settingsStore: SettingsStore(defaults: defaults),
                           generator: ImmediateGenerator())
        var book = try XCTUnwrap(prior)
        book.audioPath = try ListeningTests.silentAudio(seconds: 40, in: root).path
        book.chapters[0].startTime = 0
        book.chapters[0].endTime = 40
        try await BookLibraryStore(fileURL: directories.booksFile).save([book])
        await app.bookshelf.load()
        app.restoreStartupPlayback()
        XCTAssertEqual(app.activeAudioURL, book.audioURL)
        let chosen = PlaybackTrack(url: try ListeningTests.silentAudio(seconds: 4, in: root))
        app.play(tracks: [chosen], autoplay: false)
        app.restoreStartupPlayback()
        XCTAssertEqual(app.activeAudioURL, chosen.url)
        app.closePlayer()
        try await app.bookshelf.flushPersistence()
    }

    private func makeShelf() -> BookshelfModel {
        BookshelfModel(directories: directories, generator: ImmediateGenerator())
    }

    private func write(_ text: String, named name: String) throws -> URL {
        let file = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        return file
    }

    private func sources() throws -> [String] {
        try files.contentsOfDirectory(atPath: directories.bookSources.path)
    }

    private func saveDraft(on shelf: BookshelfModel) throws -> BookRecord {
        try shelf.saveDraft(title: "Draft", text: "New draft.", voiceID: "af_heart", defaults: settings)
    }

    private func checkRelaunch(_ shelf: BookshelfModel, added: [BookRecord] = []) async throws {
        try await shelf.stopAndSave()
        let reopened = makeShelf()
        await reopened.load()
        XCTAssertEqual(reopened.books.count, 1 + added.count)
        XCTAssertEqual(reopened.book(id: prior.id), prior)
        XCTAssertEqual(try Data(contentsOf: prior.sourceURL), Data(original.utf8))
        for book in added {
            XCTAssertEqual(reopened.book(id: book.id), book)
        }
    }
}
