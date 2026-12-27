import AttenCore
import Foundation
import XCTest
@testable import Atten

private final class OfflineCatalog: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var captured: [URL] = []
    static var requests: [URL] { lock.withLock { captured } }
    static func reset() { lock.withLock { captured.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.captured.append(request.url!) }
        client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
    }
    override func stopLoading() {}
}

private final class TransferSpy: ModelDownloading, @unchecked Sendable {
    private let lock = NSLock()
    private var started = 0
    private var stopped = 0
    var attempts: Int { lock.withLock { started } }
    var stops: Int { lock.withLock { stopped } }

    func download(_ id: String, progress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        lock.withLock { started += 1 }
        try? await Task.sleep(for: .milliseconds(300))
        // Simulate a late callback and success racing revocation.
        progress(.init(percent: 100, status: "Complete"))
    }
    func stop(_ id: String) { lock.withLock { stopped += 1 } }
}

@MainActor
final class NetworkConsentTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suite = "AttenTests.\(UUID().uuidString)"
    private let id = "test/model"
    private let spy = TransferSpy()
    private var store: ModelStore { ModelStore(root: root.appendingPathComponent("models")) }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
        VoiceCatalog.setInstalledModels([])
    }

    private func library(notice: String? = nil) -> ModelLibrary {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineCatalog.self]
        return ModelLibrary(store: store, catalog: HuggingFaceCatalog(session: URLSession(configuration: configuration)),
                            downloader: spy, deliveryNotice: notice, sizeCacheURL: root.appendingPathComponent("sizes"))
    }

    func testNoImplicitConsentOnUpgradeOrFirstRun() throws {
        XCTAssertFalse(AppSettings(outputDirectory: "/tmp").checksForUpdates)
        for legacy in ["", ", \"checksForUpdates\":true", ", \"checksForUpdates\":false"] {
            let data = Data("{\"outputDirectory\":\"/tmp\",\"defaultSpeed\":1.5\(legacy)}".utf8)
            let settings = try JSONDecoder().decode(AppSettings.self, from: data)
            XCTAssertFalse(settings.checksForUpdates)
            XCTAssertEqual(settings.defaultSpeed, 1.5)
        }
    }

    func testLaunchAndLocalFiltersIgnorePendingDownloadsAndOldQueries() async throws {
        OfflineCatalog.reset()
        let lib = library()
        lib.loadPendingDownloads = { [id] in [id] }
        lib.start()
        lib.query = "private-phrase"
        lib.sort = .mostStars
        lib.refresh()
        lib.setDownloadsEnabled(true)
        lib.download(id)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(OfflineCatalog.requests.isEmpty)
        XCTAssertEqual(spy.attempts, 0)
        XCTAssertFalse(lib.downloadsEnabled)
        XCTAssertEqual(lib.downloads[id]?.phase, .paused)
        XCTAssertTrue(lib.isInstalled(ModelStore.kokoroID))

        lib.setCatalogEnabled(true)
        for _ in 0..<100 where OfflineCatalog.requests.count < 6 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(OfflineCatalog.requests.count, 6)
        XCTAssertTrue(OfflineCatalog.requests.allSatisfy {
            $0.host == "huggingface.co" && !$0.absoluteString.contains("private-phrase")
        })
        lib.query = "revoked"
        lib.setCatalogEnabled(false)
        lib.refresh()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(OfflineCatalog.requests.contains { $0.absoluteString.contains("revoked") })
        XCTAssertFalse(lib.isSearching)
        XCTAssertTrue(lib.discovered.isEmpty)
        XCTAssertEqual(spy.attempts, 0)
    }

    func testPendingWeightBetweenFilesStaysPausedUntilMarkedComplete() throws {
        let folder = store.directory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 1_048_577).write(to: folder.appendingPathComponent("model.bin"))
        XCTAssertTrue(store.isInstalled(id), "Preserve legacy discovery outside pending transfers")
        var pending: Set<String> = [id]
        let first = library()
        first.loadPendingDownloads = { pending }
        first.savePendingDownloads = { pending = $0 }
        first.start()
        XCTAssertEqual(pending, [id])
        XCTAssertEqual(first.downloads[id]?.phase, .paused)
        XCTAssertFalse(first.isInstalled(id))

        try Data("complete".utf8).write(to: folder.appendingPathComponent(".atten_complete"))
        let next = library()
        next.loadPendingDownloads = { pending }
        next.savePendingDownloads = { pending = $0 }
        next.start()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(next.isInstalled(id))
        XCTAssertEqual(spy.attempts, 0)
    }

    func testRevokePausesAndPreservesPartialAcrossRestart() async throws {
        let part = store.directory(for: id).appendingPathComponent(".audio.part")
        try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2]).write(to: part)
        var pending: Set<String> = []
        let lib = library(notice: "Test stub")
        lib.loadPendingDownloads = { pending }
        lib.savePendingDownloads = { pending = $0 }
        lib.setDownloadsEnabled(true)
        lib.download(id)
        for _ in 0..<100 where spy.attempts == 0 { try await Task.sleep(for: .milliseconds(5)) }
        lib.setDownloadsEnabled(false)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(lib.downloads[id]?.phase, .paused)
        XCTAssertEqual(pending, [id])
        XCTAssertEqual(spy.stops, 1)
        let next = library(notice: "Test stub")
        next.loadPendingDownloads = { pending }
        next.start()
        XCTAssertEqual(next.downloads[id]?.phase, .paused)
        XCTAssertTrue(next.visibleModels.contains { $0.id == id })
        next.download(id)
        XCTAssertEqual(spy.attempts, 1)
        XCTAssertEqual(try Data(contentsOf: part), Data([1, 2]))
    }

    func testUpdateChoiceIsSeparateFromManualCheck() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let prefs = SettingsStore(defaults: defaults)
        let model = AppModel(directories: .init(applicationSupport: root), settingsStore: prefs,
                             generator: ImmediateGenerator(), library: library())
        var calls = 0
        model.lookupRelease = { _ in
            calls += 1
            throw URLError(.timedOut)
        }
        await model.performUpdateCheck(manual: false)
        XCTAssertEqual(calls, 0)
        await model.performUpdateCheck(manual: true)
        XCTAssertEqual(calls, 1)
        XCTAssertNotNil(model.updateMessage)
        XCTAssertFalse(model.settings.checksForUpdates)
        model.setLaunchUpdateChecks(true)
        XCTAssertTrue(prefs.load(defaultOutputDirectory: root).checksForUpdates)
        await model.performUpdateCheck(manual: false)
        XCTAssertEqual(calls, 2)
        model.setLaunchUpdateChecks(false)
        XCTAssertFalse(prefs.load(defaultOutputDirectory: root).checksForUpdates)
        XCTAssertFalse(model.library.catalogEnabled)
    }

    func testLocalBookJourneyAndRelaunchStayOffline() async throws {
        OfflineCatalog.reset()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let prefs = SettingsStore(defaults: defaults)
        let dirs = AppDirectories(applicationSupport: root)
        try dirs.prepare()
        let source = root.appendingPathComponent("sample.txt")
        let bytes = Data("A page from a small book. The lantern was still burning.".utf8)
        try bytes.write(to: source)
        let legacy = Data("""
        {"checksForUpdates":true,"pendingDownloadModelIDs":["test/model"],"outputDirectory":"/tmp"}
        """.utf8)
        defaults.set(legacy, forKey: SettingsStore.currentKey)
        for pass in 0...1 {
            let model = AppModel(directories: dirs, settingsStore: prefs,
                                 generator: ImmediateGenerator(), library: library())
            model.lookupRelease = { _ in XCTFail("Unrequested update"); return nil }
            await model.start()
            XCTAssertFalse(model.settings.checksForUpdates)
            XCTAssertEqual(model.library.downloads[id]?.phase, .paused)
            model.settingsTab = "models"
            model.library.refresh()
            if pass == 0 {
                model.settings.defaultFormat = .wav
                guard case .imported(let book) = await model.bookshelf.importBook(from: source, defaults: model.settings)
                else { return XCTFail("Import failed") }
                model.bookshelf.narrate(book.id, useMPS: false)
                for _ in 0..<300 where model.bookshelf.isNarrating {
                    try await Task.sleep(for: .milliseconds(10))
                }
                let ready = try XCTUnwrap(model.bookshelf.book(id: book.id))
                let url = try XCTUnwrap(ready.audioURL)
                model.listen(to: ready)
                model.pause()
                model.seek(to: 0.05)
                let export = root.appendingPathComponent("book.m4a")
                try await BookAudioExport.export(url, to: export)
                XCTAssertGreaterThan(try Data(contentsOf: export).count, 0)
                try await model.bookshelf.flushPersistence()
            } else {
                XCTAssertFalse(model.isPlaying)
                XCTAssertEqual(model.bookshelf.books.count, 1)
            }
            model.closePlayer()
            try await model.bookshelf.flushPersistence()
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertTrue(OfflineCatalog.requests.isEmpty)
        XCTAssertEqual(spy.attempts, 0)
    }

    func testRevokeBeforeScheduledTransferAndSearchDoNotConnect() async throws {
        OfflineCatalog.reset()
        let lib = library(notice: "Test double")
        lib.setCatalogEnabled(true)
        lib.setDownloadsEnabled(true)
        lib.download(id)
        lib.setCatalogEnabled(false)
        lib.setDownloadsEnabled(false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(OfflineCatalog.requests.isEmpty)
        XCTAssertEqual(spy.attempts, 0)
        XCTAssertEqual(lib.downloads[id]?.phase, .paused)
    }

    func testSpeechProcessOverridesInheritedOnlineFlags() {
        let env = BackendRuntime.environment(for: .development(root: root), inheriting: ["HF_HUB_OFFLINE": "0", "UV_OFFLINE": "0"])
        XCTAssertEqual(env["HF_HUB_OFFLINE"], "1")
        XCTAssertEqual(env["UV_OFFLINE"], "1")
        XCTAssertEqual(env["TRANSFORMERS_OFFLINE"], "1")
        XCTAssertEqual(env["HF_HUB_DISABLE_TELEMETRY"], "1")
    }
}
