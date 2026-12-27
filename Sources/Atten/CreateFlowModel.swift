import AppKit
import AttenCore
import Foundation
import Observation
import UniformTypeIdentifiers

/// The states Create moves through.
enum CreateState: Equatable {
    /// Nothing yet: a place to drop, paste or start writing.
    case empty
    /// Text is here, with a narrator and a Generate button beside it.
    case editing
    /// The draft is being narrated; the text is read-only in place.
    case generating
    /// The draft waits in the narration queue behind another book, read-only
    /// like `generating` so what was queued is what gets narrated.
    case queued
    /// Narration finished; the cover is on its way to the Library.
    case done
}

/// Create as a flow over the window.
///
/// The draft is a silent book on the shelf from its first saved word
/// (`BookshelfModel.saveDraft`), and generating it is `narrate` like any other
/// book — so narration keeps going if Create is left, and a finished draft is
/// simply a voiced book in the Library. The text and title live on `AppModel`
/// so every older way into Create (duplicating a project, the menu) still
/// lands its text here.
@MainActor
@Observable
final class CreateFlowModel {
    /// Set by `AppModel` once it exists.
    @ObservationIgnored weak var app: AppModel?

    /// The shelf's record for this draft, once it has been saved.
    private(set) var draftID: UUID?
    /// Set when someone chose to write, so an empty editor is still editing.
    private(set) var isWriting = false
    private(set) var isSaved = false
    private(set) var importingName: String?
    var chapterDetection = ChapterDetection.auto
    var pronunciations: [Pronunciation] = [] { didSet { scheduleSave() } }
    var pauseLength = PauseLength.normal { didSet { scheduleSave() } }
    var errorMessage: String?
    var isCasting = false
    var isDropTargeted = false
    /// Drafts narrating or queued from here, which may no longer include the
    /// one being written.
    @ObservationIgnored private var narratingIDs: Set<UUID> = []
    /// The draft that just finished, while its cover is shown.
    private(set) var finishedBookID: UUID?
    /// The narration "Added to Library" is offering to undo.
    private(set) var toastBookID: UUID?

    @ObservationIgnored private(set) var hasPendingStartupEdit = false
    @ObservationIgnored private var editRevision = 0
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    /// The text the "Try a sample" link starts from.
    static let sampleText = "The creek is bright this morning, and the meadow is ready for a new story."
    static let formats = "PDF · EPUB · MOBI · TXT · MD · RTF · DOCX · HTML"

    var title: String {
        get { app?.draftTitle ?? "" }
        set {
            app?.draftTitle = newValue
            scheduleSave()
        }
    }

    /// The title the draft is saved under: the one typed, or else one taken
    /// from its opening words, so a draft is never just "Untitled".
    var resolvedTitle: String {
        let typed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? ChapterDetection.derivedTitle(from: text) ?? "" : typed
    }

    var text: String {
        get { app?.draftText ?? "" }
        set {
            app?.draftText = newValue
            if !newValue.isEmpty { isWriting = true }
            scheduleSave()
        }
    }

    var state: CreateState {
        if finishedBookID != nil { return .done }
        if isGenerating { return .generating }
        if queuePosition != nil { return .queued }
        return isWriting || !text.isEmpty ? .editing : .empty
    }

    private var isGenerating: Bool {
        guard let draftID else { return false }
        return app?.bookshelf.progress?.bookID == draftID
    }

    /// Where the draft waits in the narration queue, counting from 1 for
    /// the next to run.
    var queuePosition: Int? {
        guard let draftID, let shelf = app?.bookshelf, shelf.isQueued(draftID) else { return nil }
        return shelf.queue.filter { $0.bookID != shelf.narratingBookID }.firstIndex { $0.bookID == draftID }.map { $0 + 1 }
    }

    var isQueuePaused: Bool {
        guard let draftID else { return false }
        return app?.bookshelf.isPaused(draftID) == true
    }

    private var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: - Narrator

    var voice: Voice { app?.selectedVoice ?? VoiceCatalog.defaultVoice }

    func cast(_ voice: Voice) {
        app?.selectVoice(voice)
        scheduleSave()
    }

    /// What previews say: the draft's own first sentence, once there is one.
    var firstSentence: String? {
        let text = trimmedText
        guard !text.isEmpty else { return nil }
        var first: String?
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, stop in
            let clean = sentence?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !clean.isEmpty else { return }
            first = clean
            stop = true
        }
        return first.map { String($0.prefix(240)) }
    }

    /// `firstSentence` with the draft's pronunciations applied — the same
    /// substitution `narrate` sends the engine, so a preview says a word the
    /// way generation will and, since the cache is keyed on this text, a
    /// changed pronunciation makes a fresh preview rather than replaying the
    /// old one.
    private var spokenFirstSentence: String? {
        firstSentence.map { PronouncedText($0, pronunciations: pronunciations).spoken }
    }

    func preview(_ voice: Voice) {
        app?.previewVoice(voice, speaking: spokenFirstSentence)
    }

    func previewURL(for voice: Voice) -> URL? {
        app?.voicePreviewURL(voice, speaking: spokenFirstSentence)
    }

    // MARK: - Estimates

    var wordCount: Int { ListenEstimator.wordCount(text) }

    private var estimator: ListenEstimator { app?.settings.listenEstimator ?? ListenEstimator() }

    var listenDuration: TimeInterval {
        estimator.listenDuration(words: wordCount, voiceID: voice.id)
    }

    var generationDuration: TimeInterval {
        estimator.generationTime(audioSeconds: listenDuration)
    }

    // MARK: - Getting text in

    func startWriting() {
        isWriting = true
    }

    func loadSample() {
        text = Self.sampleText
    }

    func paste() {
        guard let pasted = NSPasteboard.general.string(forType: .string),
              !pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            NSSound.beep()
            return
        }
        if title.isEmpty, let heading = ChapterDetection.openingHeading(in: pasted) { title = heading }
        text = pasted
    }

    func openImportPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import into Atten"
        panel.allowedContentTypes = DocumentImporter.supportedExtensions
            .compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { importDocument(from: url) }
    }

    /// Reads any document the Library can open into the editor. Its chapters
    /// come in under Markdown headings so chapter detection finds them again.
    /// Text already being written is left on the shelf as its own draft.
    func importDocument(from url: URL) {
        guard importingName == nil, state != .generating else { return }
        errorMessage = nil
        importingName = url.lastPathComponent
        Task {
            defer { importingName = nil }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let document = try await Task.detached(priority: .userInitiated) {
                    try DocumentImporter.extract(from: url)
                }.value
                let body = document.chapters.count > 1
                    ? document.chapters.map { "# \($0.title)\n\n\($0.text)" }.joined(separator: "\n\n")
                    : document.chapters.map(\.text).joined(separator: "\n\n")
                guard state == .empty || state == .editing else { return }
                if !trimmedText.isEmpty {
                    guard await saveBeforeReplacing() else { return }
                    detach()
                }
                title = document.title
                text = body
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// The Studio's scene-stored draft from before drafts were books, put on
    /// the shelf once. True when there is nothing left to import.
    func importLegacyDraft(_ legacy: String) -> Bool {
        guard let app, !legacy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        let hash = ContentHash.of(legacy)
        guard !app.bookshelf.books.contains(where: { $0.contentHash == hash }) else { return true }
        do {
            try app.bookshelf.saveDraft(
                title: ChapterDetection.openingHeading(in: legacy) ?? "",
                text: legacy,
                voiceID: app.selectedVoiceID,
                defaults: app.settings
            )
            return true
        } catch {
            return false
        }
    }

    // MARK: - Saving

    /// Both Import and New replace the editor. Do not rely on the delayed
    /// autosave, which resetting the editor cancels.
    func saveBeforeReplacing() async -> Bool {
        guard state == .editing, !trimmedText.isEmpty else { return true }
        guard let app else { return false }
        saveNow()
        guard isSaved, let savedID = draftID else { return false }
        let revision = editRevision
        isSaved = false
        // The source file is written synchronously, but its Library entry
        // must also be durable before we let go of the editor contents.
        do {
            try await app.bookshelf.waitForLibrarySave()
        } catch {
            if draftID == savedID, state == .editing, editRevision == revision {
                errorMessage = "Your draft could not be saved: \(error.localizedDescription)"
            }
            return false
        }
        // Even a later autosave could have finished during the wait.
        guard draftID == savedID, state == .editing else { return false }
        guard editRevision == revision else {
            errorMessage = "The draft changed while saving. Try again."
            return false
        }
        return true
    }

    func scheduleSave() {
        if app?.bookshelf.isLoaded == false { hasPendingStartupEdit = true }
        editRevision &+= 1
        isSaved = false
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await self?.app?.bookshelf.load()
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// Writes the draft to the shelf now. Nothing is saved until there are
    /// words, so opening Create and leaving does not leave an empty book.
    func saveNow() {
        saveTask?.cancel()
        guard let app, !trimmedText.isEmpty, state == .editing else { return }
        do {
            let draft = try app.bookshelf.saveDraft(
                id: draftID,
                title: resolvedTitle,
                text: text,
                voiceID: voice.id,
                defaults: app.settings,
                pronunciations: pronunciations,
                pauseLength: pauseLength
            )
            draftID = draft.id
            isSaved = true
            hasPendingStartupEdit = false
        } catch {
            isSaved = false
            errorMessage = "Your draft could not be saved: \(error.localizedDescription)"
        }
    }

    // MARK: - Generating

    var generateDisabledReason: String? {
        guard let app else { return nil }
        if trimmedText.isEmpty { return "Add text to generate" }
        if importingName != nil { return "Importing…" }
        if !app.backendIsAvailable { return "Speech engine not found" }
        if app.requiredModelID(for: voice.id) != nil { return "Voice needs download" }
        // Behind another narration the draft queues; anything else holding
        // the engine has to finish first.
        if !app.bookshelf.canStartNarration { return "Another narration is running" }
        return nil
    }

    var canGenerate: Bool { state == .editing && generateDisabledReason == nil }

    func generate() {
        guard let app, canGenerate else { return }
        saveTask?.cancel()
        errorMessage = nil
        let displayTitle = resolvedTitle
        do {
            let draft = try app.bookshelf.saveDraft(
                id: draftID,
                title: displayTitle,
                text: text,
                voiceID: voice.id,
                defaults: app.settings,
                chapters: chapterDetection.chapters(in: text, title: displayTitle.isEmpty ? "Untitled" : displayTitle),
                pronunciations: pronunciations,
                pauseLength: pauseLength
            )
            draftID = draft.id
            isSaved = true
            hasPendingStartupEdit = false
        } catch {
            errorMessage = "Your draft could not be saved: \(error.localizedDescription)"
            return
        }
        guard let draftID else { return }
        app.bookshelf.narrate(draftID, useMPS: app.settings.useMPS)
        if isGenerating || state == .queued { narratingIDs.insert(draftID) } else { errorMessage = app.bookshelf.errorMessage }
    }

    /// Takes the draft out of the queue; the text becomes editable again.
    func removeFromQueue() {
        guard let draftID, state == .queued else { return }
        app?.bookshelf.removeFromQueue(draftID)
        narratingIDs.remove(draftID)
    }

    func cancel() {
        guard isGenerating else { return }
        app?.progressivePlayer.stop()
        app?.bookshelf.cancelNarration()
        // The shelf's own notice speaks for the Library; here the text simply
        // becomes editable again.
        app?.bookshelf.cancelledMessage = nil
    }

    /// How far narration has reached through the text, while it runs.
    var spokenExtent: SpokenExtent? {
        guard let app, let draftID, let progress = app.bookshelf.progress, progress.bookID == draftID,
              let book = app.bookshelf.book(id: draftID) else { return nil }
        let index = book.chapters.firstIndex { $0.id == progress.chapterID } ?? 0
        if progress.isCombining {
            return SpokenExtent(text: text, chapters: [text], chapterIndex: 0, spokenWords: .max)
        }
        return SpokenExtent(
            text: text,
            chapters: book.chapters.map(\.text),
            chapterIndex: index,
            spokenWords: progress.spokenWords
        )
    }

    /// Why the last attempt did not produce a narration, if it did not.
    var failure: String? {
        if let errorMessage { return errorMessage }
        guard let draftID, let book = app?.bookshelf.book(id: draftID), book.narrationState == .failed else { return nil }
        return book.narrationFailure
    }

    var narrationProgress: BookshelfModel.NarrationProgress? {
        guard let draftID, let progress = app?.bookshelf.progress, progress.bookID == draftID else { return nil }
        return progress
    }

    /// Progressive playback, once it exists and is following this draft
    /// rather than some other book's narration.
    var progressivePlayer: ProgressivePlayer? {
        guard let app, let draftID, app.progressivePlayer.bookID == draftID else { return nil }
        return app.progressivePlayer
    }

    /// The sentence sounding right now, as an exact range in the draft's own
    /// text — found through `NarrationTimings`, not the running word count
    /// `spokenExtent` estimates from.
    var playingSentenceRange: (location: Int, length: Int)? {
        guard let app, let draftID, let player = progressivePlayer, let active = player.activeSentence,
              let book = app.bookshelf.book(id: draftID), book.chapters.indices.contains(active.chapterIndex)
        else { return nil }
        let chapters = book.chapters.map(\.text)
        let before = SpokenExtent(text: text, chapters: chapters, chapterIndex: active.chapterIndex, spokenWords: active.wordsBefore)
        let after = SpokenExtent(
            text: text, chapters: chapters, chapterIndex: active.chapterIndex,
            spokenWords: active.wordsBefore + active.wordCount
        )
        // At the very start of a chapter past the first, `before` lands on
        // the heading gap rather than the chapter's own first word — the
        // same gap `AlignedTextEditor` trims before its own sweep.
        let whole = text as NSString
        var start = before.utf16Offset
        while start < after.utf16Offset, let scalar = UnicodeScalar(whole.character(at: start)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) {
            start += 1
        }
        guard after.utf16Offset > start else { return nil }
        return (start, after.utf16Offset - start)
    }

    // MARK: - Done

    func narrationFinished(_ bookID: UUID) {
        guard let app, narratingIDs.remove(bookID) != nil else { return }
        // "Added to Library" says it; the shelf's banner would say it twice.
        app.bookshelf.successMessage = nil
        app.bookshelf.narrationSuccessMessage = nil
        toastBookID = bookID
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.toastBookID = nil
        }
        guard bookID == draftID else { return }
        if app.section == .studio {
            finishedBookID = bookID
        } else {
            detach()
        }
    }

    /// Takes the finished draft to its place on the shelf, then clears Create
    /// for the next one.
    func leaveForLibrary() {
        guard let app, finishedBookID != nil else { return }
        app.returnToShelf()
        Task { [weak self] in
            // After the cover has flown, so the screen it left is not seen
            // emptying underneath it.
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, self.finishedBookID != nil else { return }
            self.detach()
        }
    }

    /// Undo for "Added to Library": the narration goes, the draft stays.
    func undoNarration() {
        guard let app, let bookID = toastBookID else { return }
        if app.playingBook?.id == bookID { app.closePlayer() }
        app.bookshelf.removeNarration(bookID)
        dismissToast()
    }

    func dismissToast() {
        toastTask?.cancel()
        toastBookID = nil
    }

    /// Forgets the draft being written, leaving it on the shelf. The text and
    /// title are `AppModel`'s, and `newDraft()` clears those.
    func reset() {
        saveTask?.cancel()
        draftID = nil
        isWriting = false
        isSaved = false
        errorMessage = nil
        finishedBookID = nil
        isCasting = false
        chapterDetection = .auto
        pronunciations = []
        pauseLength = .normal
        hasPendingStartupEdit = false
        saveTask?.cancel()
    }

    /// Starts a new draft while keeping the current one on the shelf.
    private func detach() {
        reset()
        app?.draftTitle = ""
        app?.draftText = ""
    }
}
