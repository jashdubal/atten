import AttenCore
import SwiftUI

enum ListeningSelection {
    static func book(in books: [BookRecord], playing: BookRecord?, activeURL: URL?, isPlaying: Bool) -> BookRecord? {
        if let playing, let activeURL, playing.audioURL == activeURL,
           let current = books.first(where: { $0.id == playing.id && $0.audioURL == activeURL }),
           current.hasBookAudio, isPlaying || AttenCore.LibraryItem.book(current).isListening {
            return current
        }
        // Check files newest first. A missing recording mustn't strand the listener.
        return books.filter { $0.lastListenedAt != nil && AttenCore.LibraryItem.book($0).isListening }
            .sorted { ($0.lastListenedAt ?? .distantPast) > ($1.lastListenedAt ?? .distantPast) }
            .first { $0.hasBookAudio }
    }
}

struct ContinueListeningHero: View {
    let model: AppModel
    let book: BookRecord
    let width: CGFloat

    @Environment(\.colorScheme) private var scheme
    @State private var timings: NarrationTimings?
    private var isLoaded: Bool { model.activeAudioURL == book.audioURL && model.playingBook?.id == book.id }
    private var isPlaying: Bool { isLoaded && model.isPlaying }
    private var compact: Bool { width < 620 }
    private var inset: CGFloat { compact ? 22 : min(52, width * 0.045) }
    private var background: Color { scheme == .dark ? AttenColor.printInk : AttenColor.printPaper }
    private var ink: Color { scheme == .dark ? AttenColor.printPaper : AttenColor.printInk }

    var body: some View {
        HStack(spacing: AttenSpacing.md) {
            VStack(alignment: .leading, spacing: AttenSpacing.sm) {
                Label(isPlaying ? "NOW PLAYING" : "CONTINUE LISTENING", systemImage: "waveform")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .tracking(1)
                    .foregroundStyle(ink.opacity(0.8))
                    .padding(.bottom, AttenSpacing.xs)
                let titleSize = min(76, max(36, width * 0.067))
                let longTitle = book.title.prefix(24).count == 24
                Text(book.title)
                    .font(.system(size: longTitle ? titleSize * 0.65 : titleSize, weight: .medium))
                    .tracking(compact ? -0.6 : -1.4)
                    .lineLimit(2)
                    .help(book.title)
                    .accessibilityAddTraits(.isHeader)
                metadata
                if let sentence = currentSentence {
                    Text(sentence)
                        .font(AttenTypography.callout)
                        .foregroundStyle(ink.opacity(0.72))
                        .lineLimit(1)
                        .help(sentence)
                }
                controls.padding(.top, AttenSpacing.md)
            }
            .frame(maxWidth: compact ? .infinity : width * 0.5, alignment: .leading)
            Spacer(minLength: 0)
            if width >= 410, let cover = model.bookshelf.covers.cover(for: book.id) {
                BookJacket(book: book, cover: cover, height: compact ? 108 : 190,
                           dominantColor: model.bookshelf.covers.dominantColor(for: book.id))
            }
        }
        .foregroundStyle(ink)
        .padding(inset)
        .background {
            ZStack {
                if scheme == .dark {
                    LibraryPrint(plate: .panorama)
                } else {
                    LibraryPrint(plate: .daylight)
                }
                LinearGradient(stops: [
                    .init(color: background, location: 0.24),
                    .init(color: background.opacity(0.82), location: compact ? 0.82 : 0.54),
                    .init(color: background.opacity(0), location: compact ? 1 : 0.66),
                ], startPoint: .leading, endPoint: .trailing)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: AttenRadius.panel))
        .overlay {
            RoundedRectangle(cornerRadius: AttenRadius.panel).strokeBorder(AttenColor.hairline)
                .allowsHitTesting(false)
        }
        .task(id: book.id) { await model.bookshelf.covers.load(book) }
        .task(id: book.audioURL) {
            timings = nil
            guard let url = book.audioURL else { return }
            let result = await Task.detached(priority: .utility) { try? NarrationTimings.load(beside: url) }.value
            if !Task.isCancelled { timings = result }
        }
    }

    private var metadata: some View {
        let duration = book.playbackChapters.last?.endTime ?? 0
        let remaining = isLoaded ? model.playbackRemaining : max(0, duration - book.listeningPosition)
        return HStack(spacing: AttenSpacing.sm) {
            Text(book.author ?? book.format.displayName).lineLimit(1)
            Text("·")
            Text("\(PlaybackFormat.timeText(remaining)) remaining").monospacedDigit().fixedSize()
        }
        .font(AttenTypography.callout.weight(.medium))
        .foregroundStyle(ink.opacity(0.84))
    }

    private var controls: some View {
        HStack(spacing: AttenSpacing.sm) {
            Button {
                guard book.hasBookAudio else {
                    model.bookshelf.errorMessage = "Audio unavailable for “\(book.title)”. Open the book to prepare it again."
                    return
                }
                model.listen(to: book)
            } label: {
                Label(isPlaying ? "Pause" : "Resume", systemImage: isPlaying ? "pause.fill" : "play.fill")
                    .font(AttenTypography.callout.weight(.semibold))
                    .padding(.horizontal, 22)
                    .frame(height: 42)
                    .foregroundStyle(background)
                    .background(ink, in: Capsule())
                    .contentShape(Capsule())
            }
            .accessibilityLabel("\(isPlaying ? "Pause" : "Resume") \(book.title)")
            Button { model.openInLibrary(.book(book.id)) } label: {
                Image(systemName: "book")
                    .frame(width: 42, height: 42)
                    .background(background.opacity(0.5), in: Circle())
                    .overlay(Circle().strokeBorder(ink.opacity(0.38)))
                    .contentShape(Circle())
            }
            .help("Open book")
            .accessibilityLabel("Open \(book.title)")
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private var currentSentence: String? {
        let position = isLoaded ? model.playbackPosition : book.listeningPosition
        if let timings {
            let (index, _) = timings.locate(time: position)
            if timings.segments.indices.contains(index) {
                return Self.firstSentence(of: timings.segments[index].text)
            }
        }
        guard let chapter = book.playbackChapters.first(where: {
            position >= ($0.startTime ?? 0) && position < ($0.endTime ?? .infinity)
        }) else { return nil }
        return Self.firstSentence(of: chapter.text)
    }

    private static func firstSentence(of text: String) -> String {
        // A chapter can be an entire book. Only inspect enough for the single-line excerpt.
        let text = String(text.prefix(512))
        var sentence: String?
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .bySentences) { substring, _, _, stop in
            sentence = substring
            stop = true
        }
        return sentence?.trimmingCharacters(in: .whitespacesAndNewlines) ?? text
    }
}

struct BookJacket: View {
    let book: BookRecord
    let cover: NSImage?
    let height: CGFloat
    var dominantColor: OKLCHColor?
    var isPlaying = false

    private var seed: CoverSeed { CoverSeed.cached(contentHash: AttenCore.LibraryItem.book(book).coverSeedKey) }

    /// A real cover's shadow is tinted by its own dominant colour; a
    /// generated one is tinted by the same seed its blobs are drawn from, so
    /// neither ever falls back to a flat black shadow.
    private var shadowTint: OKLCHColor {
        dominantColor ?? OKLCHColor(lightness: 0.6, chroma: 0.1, hue: seed.hue)
    }

    var body: some View {
        Group {
            if let cover {
                Image(nsImage: cover)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                GeneratedCover(
                    title: book.title,
                    contentHash: AttenCore.LibraryItem.book(book).coverSeedKey,
                    sourceLabel: book.author ?? book.format.displayName,
                    state: AttenCore.LibraryItem.book(book).state,
                    isPlaying: isPlaying
                )
            }
        }
        .frame(width: height * AttenMetrics.coverAspectRatio, height: height)
        .attenCoverFrame(tint: shadowTint)
        .accessibilityHidden(true)
    }
}
