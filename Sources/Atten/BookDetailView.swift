import AppKit
import AttenCore
import SwiftUI

struct BookDetailView: View {
    @Bindable var model: AppModel
    let book: BookRecord
    let openReader: () -> Void

    @State private var pendingVoice: Voice?
    @State private var isCasting = false
    /// Chosen in the casting sheet, and acted on once it has closed so a
    /// confirmation never has to open over it.
    @State private var castVoice: Voice?
    @State private var confirmRemoval = false
    @State private var pendingExport: ExportTarget?
    @Environment(\.attenIsOffscreenRender) private var isOffscreenRender

    private var shelf: BookshelfModel { model.bookshelf }

    private var progress: BookshelfModel.NarrationProgress? {
        shelf.progress?.bookID == book.id ? shelf.progress : nil
    }

    private var narratedCount: Int { shelf.narratedCount(of: book) }

    /// Waiting its turn behind another narration, not paused.
    private var isWaiting: Bool { shelf.isQueued(book.id) && !shelf.isPaused(book.id) }

    /// Chapters are left to narrate in a voice whose model isn't here yet.
    /// The narrator card offers the download.
    private var voiceNeedsDownload: Bool {
        narratedCount < book.chapters.count && model.requiredModelID(for: book.voiceID) != nil
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = Self.usesCompactHeader(width: geometry.size.width)
            // `ImageRenderer` draws nothing inside a `ScrollView`; see
            // `attenIsOffscreenRender`.
            if isOffscreenRender {
                page(compact: compact).fixedSize(horizontal: false, vertical: true)
                    .frame(maxHeight: .infinity, alignment: .top)
            } else {
                ScrollView { page(compact: compact) }
            }
        }
        .background(AttenColor.bg)
        .navigationTitle(book.title)
        .task(id: book.id) { await shelf.covers.load(book) }
        .sheet(isPresented: $isCasting, onDismiss: applyCast) {
            CastingSheet(model: model, currentVoiceID: book.voiceID) { castVoice = $0 }
        }
        // A new narrator means narrating again, which is what makes it worth
        // asking about: the dialog says so, and confirming starts it.
        .confirmationDialog(
            "Regenerate \(book.title) with \(pendingVoice.map { VoiceProfile(voice: $0).displayName } ?? "the new voice")?",
            isPresented: Binding(
                get: { pendingVoice != nil },
                set: { if !$0 { pendingVoice = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Change and Regenerate") {
                if let pendingVoice {
                    shelf.updateVoice(pendingVoice.id, for: book.id)
                    if shelf.canStartNarration { shelf.narrate(book.id, useMPS: model.settings.useMPS) }
                }
                pendingVoice = nil
            }
            Button("Keep Current Voice", role: .cancel) { pendingVoice = nil }
        } message: {
            Text(book.hasBookAudio
                ? "Changing the narrator regenerates the whole audiobook. The current recording stays playable until the new one is ready."
                : "Changing the narrator regenerates the chapters already narrated.")
        }
        .confirmationDialog(
            "Remove \(book.title) from your library?",
            isPresented: $confirmRemoval,
            titleVisibility: .visible
        ) {
            Button("Remove Book and Narration", role: .destructive) { shelf.remove(book.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Atten's copy of the book and every chapter it narrated are deleted. The original file is untouched.")
        }
        .sheet(item: $pendingExport) { target in
            ExportSheet(model: model, target: target)
        }
    }

    static func usesCompactHeader(width: CGFloat) -> Bool {
        // At full size leave the voice picker at least 440 points beside the jacket.
        width < 760
    }

    private func page(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: AttenSpacing.lg) {
            HStack {
                AttenBackButton(title: "Library") { model.goBack() }
                Spacer()
                actionsMenu
            }
            header(compact: compact)
            LibraryStatusArea(shelf: shelf, showsPreparation: false)
            if !book.sourceExists { missingSourceNotice }
            chapterList
        }
        .padding(.horizontal, compact ? AttenSpacing.md : AttenSpacing.xl)
        .padding(.vertical, AttenSpacing.lg)
        .attenScrollPadding()
        .frame(maxWidth: 1120, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private var isPlayingBook: Bool { model.playingBook?.id == book.id && model.isPlaying }

    /// Keep the narrator and actions at full width on a narrow page.
    @ViewBuilder private func header(compact: Bool) -> some View {
        if compact {
            HStack(alignment: .center, spacing: AttenSpacing.md) {
                jacket(height: 156)
                titleBlock(compact: true)
            }
            controls
            narrator
        } else {
            HStack(alignment: .center, spacing: AttenSpacing.xl) {
                jacket(height: 336)
                VStack(alignment: .leading, spacing: AttenSpacing.lg) {
                    titleBlock(compact: false)
                    controls
                    narrator
                }
            }
        }
    }

    private var narrator: some View {
        BookNarratorCard(model: model, book: book, isLocked: progress != nil) { isCasting = true }
    }

    /// Use the same key, label and matched transition as the shelf, including
    /// for records whose content hash hasn't been filled in yet.
    private func jacket(height: CGFloat) -> some View {
        Group {
            if let cover = shelf.covers.cover(for: book.id) {
                BookJacket(
                    book: book, cover: cover, height: height,
                    dominantColor: shelf.covers.dominantColor(for: book.id)
                )
            } else {
                let shape = RoundedRectangle(cornerRadius: AttenRadius.cover, style: .continuous)
                LibraryJacket(
                    title: book.title,
                    seed: AttenCore.LibraryItem.book(book).coverSeedKey,
                    source: book.author ?? book.format.displayName,
                    isPlaying: isPlayingBook
                )
                .frame(width: height * AttenMetrics.coverAspectRatio, height: height)
                .clipShape(shape)
                .overlay(shape.strokeBorder(AttenColor.hairline, lineWidth: 0.5))
            }
        }
        .attenMatchedCover(book.id)
    }

    private func titleBlock(compact: Bool) -> some View {
        let words = book.wordCount
        let details = [
            book.format.displayName,
            "\(words.formatted()) \(words == 1 ? "word" : "words")",
            book.bookmarks.isEmpty ? nil : "\(book.bookmarks.count) bookmark\(book.bookmarks.count == 1 ? "" : "s")",
        ].compactMap { $0 }
        return VStack(alignment: .leading, spacing: AttenSpacing.xs) {
            Text(details.joined(separator: "  ·  "))
                .attenText(.label)
                .foregroundStyle(AttenColor.text2)
                .fixedSize(horizontal: false, vertical: true)
            Text(book.title)
                .font(.system(size: compact ? 28 : 44, weight: .medium))
                .tracking(compact ? -0.6 : -1.2)
                .foregroundStyle(AttenColor.text1)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let author = book.author {
                Text(author)
                    .attenText(.body)
                    .foregroundStyle(AttenColor.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The Library card's ⋯, so a book offers the same things from its page
    /// as from the shelf — less Open, since this is where Open leads.
    private var actionsMenu: some View {
        Menu {
            Button("Read", systemImage: "text.alignleft", action: openReader)
                .disabled(!book.sourceExists)
            Divider()
            Button("Export…", systemImage: "square.and.arrow.up") {
                pendingExport = ExportTarget(book: book)
            }
            .disabled(!book.hasBookAudio)
            Button("Reveal Source in Finder", systemImage: "folder") {
                model.revealBookSource(book)
            }
            .disabled(!book.sourceExists)
            Divider()
            Button("Remove from Library", systemImage: "trash", role: .destructive) {
                confirmRemoval = true
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(AttenColor.textPrimary)
                .frame(width: 32, height: 32)
                .background(AttenColor.surface1, in: Circle())
                .overlay(Circle().strokeBorder(AttenColor.hairline))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(AttenColor.text1)
        .fixedSize()
        .accessibilityLabel("Actions for \(book.title)")
    }

    private var missingSourceNotice: some View {
        HStack(alignment: .top, spacing: AttenSpacing.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(AttenColor.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("Source file unavailable")
                    .font(AttenTypography.callout.weight(.semibold))
                    .foregroundStyle(AttenColor.textPrimary)
                Text("Reading and revealing the original file are disabled. Narration already on disk remains available.")
                    .font(AttenTypography.callout)
                    .foregroundStyle(AttenColor.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(AttenSpacing.sm)
        .background(AttenColor.surface)
        .clipShape(RoundedRectangle(cornerRadius: AttenRadius.control))
        .overlay {
            RoundedRectangle(cornerRadius: AttenRadius.control)
                .stroke(AttenColor.warning.opacity(0.8), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }

    private var primaryTitle: String {
        if let progress { return progress.isCombining ? "Finalizing…" : "Preparing…" }
        if isWaiting { return "Queued" }
        if shelf.isFullyNarrated(book) { return model.playingBook?.id == book.id && model.isPlaying ? "Pause" : "Listen" }
        return narratedCount > 0 || book.narrationState == .interrupted || book.narrationState == .failed
            ? "Resume Preparation" : "Prepare Audio"
    }

    private var listeningAndReading: some View {
        HStack(spacing: AttenSpacing.sm) {
            if progress != nil, model.progressivePlayer.bookID == book.id,
               model.progressivePlayer.duration > 0 {
                let playing = model.progressivePlayer.isPlaying
                Button(playing ? "Pause" : "Listen", systemImage: playing ? "pause.fill" : "play.fill") {
                    model.togglePreparationAudio(for: book.id)
                }
                .buttonStyle(BookActionStyle())
                .attenFocusRing(cornerRadius: 21)
                .help("Listen to the available audio while preparation continues.")
                .accessibilityLabel(playing ? "Pause \(book.title)" : "Listen to \(book.title)")
                .accessibilityHint(playing ? "Preparation continues while paused." : "Plays the prepared portion while narration continues.")
            } else {
                primaryButton
            }

            Button(
                book.lastLocation == nil ? "Read" : "Resume",
                systemImage: "book",
                action: openReader
            )
            .buttonStyle(AttenSecondaryButtonStyle())
            .disabled(!book.sourceExists)
        }
    }

    private var preparationActions: some View {
        HStack(spacing: AttenSpacing.sm) {
            if progress != nil {
                Button("Stop", systemImage: "stop.fill") { shelf.cancelNarration() }
                    .buttonStyle(AttenSecondaryButtonStyle())
            }
            if book.hasBookAudio && book.needsPreparation {
                Button("Listen to Existing Audio") { model.listen(to: book) }
                    .buttonStyle(AttenSecondaryButtonStyle())
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: AttenSpacing.sm) {
            if progress != nil || (book.hasBookAudio && book.needsPreparation) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: AttenSpacing.sm) {
                        listeningAndReading.fixedSize()
                        Spacer(minLength: 0)
                        preparationActions.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: AttenSpacing.sm) {
                        listeningAndReading
                        preparationActions
                    }
                }
            } else {
                listeningAndReading
            }

            if let progress {
                AttenProgressStatus(
                    title: progress.isCombining ? "Finalizing audiobook" : "Preparing audio",
                    detail: progress.isCombining ? "Combining chapters into one audio file" : "Chapter \(min(progress.completed + 1, progress.total)) of \(progress.total): \(progress.chapterTitle)",
                    phase: .active,
                    progress: progress.total > 0 ? progress.fraction : nil,
                    progressLabel: shelf.remainingLabel(for: book.id)
                )
            } else {
                if let failure = book.narrationFailure {
                    Text("Preparation stopped: \(failure) Resume to retry. Completed chapters are saved.")
                        .font(AttenTypography.callout).foregroundStyle(AttenColor.destructive)
                }
                if shelf.isFullyNarrated(book) {
                    Label("Ready to listen", systemImage: "headphones")
                        .font(AttenTypography.callout).foregroundStyle(AttenColor.textSecondary)
                } else if voiceNeedsDownload {
                    Text("Voice needs download")
                        .font(AttenTypography.callout).foregroundStyle(AttenColor.textSecondary)
                } else if !isWaiting && !shelf.canStartNarration {
                    Text("Another narration is running")
                        .font(AttenTypography.callout).foregroundStyle(AttenColor.textSecondary)
                } else if narratedCount > 0 {
                    Label("\(narratedCount) of \(book.chapters.count) \(book.chapters.count == 1 ? "chapter" : "chapters") prepared",
                          systemImage: "waveform")
                        .font(AttenTypography.callout).foregroundStyle(AttenColor.textSecondary)
                }
            }
        }
    }

    @ViewBuilder private var primaryButton: some View {
        let isListenable = shelf.isFullyNarrated(book)
        Button {
            if isListenable { model.listen(to: book) }
            else { shelf.narrate(book.id, useMPS: model.settings.useMPS) }
        } label: {
            Label(primaryTitle, systemImage: isListenable ? (isPlayingBook ? "pause.fill" : "play.fill") : "waveform")
        }
        .disabled(progress != nil || isWaiting || (!isListenable && (!shelf.canStartNarration || voiceNeedsDownload)))
        .help(isListenable ? "Listen to the complete book" : "Prepare the complete audiobook. You can keep reading while it works.")
        .buttonStyle(BookActionStyle())
        .attenFocusRing(cornerRadius: 21)
    }

    /// Acts on the sheet's choice. A voice with nothing narrated in it yet
    /// just changes; one that means narrating again asks first.
    private func applyCast() {
        guard let voice = castVoice else { return }
        castVoice = nil
        guard voice.id != book.voiceID else { return }
        if narratedCount > 0 || book.hasBookAudio {
            pendingVoice = voice
        } else {
            shelf.updateVoice(voice.id, for: book.id)
        }
    }

    private var chapterList: some View {
        let count = book.chapters.count
        let playable = book.hasBookAudio
        return VStack(spacing: 0) {
            HStack {
                Text("\(count) \(book.format.sectionNoun)\(count == 1 ? "" : "s")")
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if playable, let duration = book.playbackChapters.last?.endTime {
                    Label(PlaybackFormat.timeText(duration), systemImage: "headphones")
                }
            }
            .attenText(.label)
            .foregroundStyle(AttenColor.text2)
            .padding(.bottom, AttenSpacing.sm)
            Rectangle().fill(AttenColor.hairline).frame(height: 1)
            ForEach(Array(book.chapters.enumerated()), id: \.element.id) { index, chapter in
                ChapterRow(
                    model: model,
                    book: book,
                    chapter: chapter,
                    number: index + 1,
                    playable: playable,
                    isGenerating: progress?.chapterID == chapter.id,
                    narrateOne: {
                        shelf.narrate(book.id, chapters: [index], useMPS: model.settings.useMPS)
                    }
                )
                Rectangle().fill(AttenColor.hairline).frame(height: 1)
            }
        }
    }
}

private struct BookActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .attenText(.callout)
            .fontWeight(.semibold)
            .foregroundStyle(enabled ? AttenColor.bg : AttenColor.text2)
            .padding(.horizontal, AttenSpacing.lg)
            .frame(minHeight: 42)
            .background(enabled ? AttenColor.text1 : AttenColor.surfaceMuted, in: Capsule())
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? AttenState.pressedOpacity : 1)
    }
}

private struct ChapterRow: View {
    @Bindable var model: AppModel
    let book: BookRecord
    let chapter: BookChapter
    let number: Int
    let playable: Bool
    let isGenerating: Bool
    let narrateOne: () -> Void

    @State private var isHovering = false
    /// Filled in once the narration has been measured, off the main thread. A
    /// row that measured it while drawing reopened the file on every redraw,
    /// which a book of two hundred chapters felt keenly.
    @State private var metadata: AudioFileMetadata?

    private var isPlaying: Bool {
        model.isPlaying && model.activeAudioURL == book.audioURL && model.playbackPosition >= (chapter.startTime ?? 0) && model.playbackPosition < (chapter.endTime ?? .infinity)
    }

    var body: some View {
        HStack(spacing: AttenSpacing.sm) {
            Text(String(format: "%02d", number))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(AttenColor.text2)
                .frame(minWidth: 24, alignment: .leading)
                .accessibilityLabel("\(book.format.sectionNoun) \(number)")

            VStack(alignment: .leading, spacing: AttenSpacing.xxs) {
                if chapter.title != book.title {
                    Text(chapter.title)
                        .attenText(.body)
                        .fontWeight(.medium)
                        .foregroundStyle(AttenColor.text1)
                        .lineLimit(1)
                }
                Text(chapter.text.prefix(120))
                    .attenText(.callout)
                    .foregroundStyle(chapter.title == book.title ? AttenColor.text1 : AttenColor.text2)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(detail)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(AttenColor.text2)
                .fixedSize()
            if playable || isGenerating { playbackControl }
        }
        .padding(.horizontal, AttenSpacing.xs)
        .frame(minHeight: 64)
        .background(isHovering ? AttenColor.surfaceMuted.opacity(0.65) : .clear)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Prepare Complete Audiobook", systemImage: "waveform", action: narrateOne)
                .disabled(playable || !model.bookshelf.canStartNarration)
        }
        .task(id: chapter.audioPath) {
            // A chapter placed in the book's recording already knows its
            // length; measuring its file would measure the whole book.
            guard chapter.narratedDuration == nil, let url = chapter.audioURL, chapter.isNarrated else {
                metadata = nil
                return
            }
            metadata = await AudioMetadataStore.shared.measure(url)
        }
    }

    @ViewBuilder private var playbackControl: some View {
        if isGenerating {
            ProgressView()
                .controlSize(.small)
                .frame(width: 30, height: 30)
        } else if playable {
            Button {
                if isPlaying { model.toggleActivePlayback() } else { model.listen(to: book, chapter: chapter) }
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(AttenTypography.callout.weight(.semibold))
                    .foregroundStyle(isPlaying ? AttenColor.bg : AttenColor.text1)
                    .frame(width: 32, height: 32)
                    .background(isPlaying ? AttenColor.text1 : AttenColor.surface1, in: Circle())
                    .overlay(Circle().strokeBorder(AttenColor.hairline))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .attenFocusRing(cornerRadius: 16)
            .accessibilityLabel(isPlaying ? "Pause \(chapter.title)" : "Play \(chapter.title)")
        }
    }

    private var detail: String {
        if isGenerating { return "generating…" }
        guard let duration = chapter.narratedDuration ?? metadata?.duration, duration.isFinite else { return "—" }
        return PlaybackFormat.timeText(duration)
    }
}
