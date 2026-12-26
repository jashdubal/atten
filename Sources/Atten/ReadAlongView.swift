import AttenCore
import SwiftUI

/// The player, full window: the playing cover as light, the words being
/// spoken in the reading face, and the transport at the foot.
///
/// A view over `AppModel`, not another player. Everything it plays, seeks
/// and skips goes through the same `AVAudioPlayer` the mini player and the
/// system's media keys address.
struct ReadAlongView: View {
    @Bindable var model: AppModel
    /// Shared with the mini player, which grows into this.
    let namespace: Namespace.ID

    @State private var script = ReadAlongScript.empty
    /// Chapter names over the sentence each chapter starts on, for a book
    /// played as one recording.
    @State private var headings: [Int: String] = [:]
    /// The text a narration has not reached yet, while it is generating.
    @State private var remainder: [ReadAlongRemainder] = []
    /// What `script` was built from.
    @State private var shownSource: ReadAlongSession.Source?
    @State private var playhead = ReadAlongPlayhead()
    @State private var scroll = ReadAlongScroll()

    @Environment(\.attenIsOffscreenRender) private var isOffscreenRender

    private var session: ReadAlongSession { ReadAlongSession(model: model) }

    var body: some View {
        ZStack {
            AttenColor.bg
                .overlay { AmbientFieldLayer(pausedStrength: 0.5) }
                .ignoresSafeArea()
            if session.source == nil {
                VStack(spacing: AttenSpacing.md) {
                    AttenEmptyState(title: "Nothing playing", systemImage: "waveform", detail: "")
                    Button("Library") { model.returnToShelf() }
                        .buttonStyle(AttenTertiaryButtonStyle())
                }
            } else {
                player
            }
        }
        .onChange(of: session.isPlaying) { _, playing in
            scroll.playbackChanged(isPlaying: playing)
        }
        .task(id: session.scriptKey) { await loadScript() }
    }

    private var player: some View {
        ZStack {
            if isOffscreenRender {
                // `ImageRenderer` draws no scroll view, so the page is laid
                // out flat from the top.
                page
                    .frame(maxHeight: .infinity, alignment: .top)
                    .clipped()
            } else {
                scrollingPage
            }
            VStack {
                ReadAlongHeader(model: model, scroll: scroll)
                Spacer()
                if !scroll.isFollowing, playhead.sentence != nil {
                    ReadAlongReturnButton(scroll: scroll)
                }
                ReadAlongTransport(model: model, namespace: namespace, script: script, playhead: playhead)
            }
            .padding(.horizontal, AttenSpacing.lg)
            .padding(.vertical, AttenSpacing.sm)
        }
        .background {
            ReadAlongClock(model: model, script: script, playhead: playhead)
            ReadAlongKeys(model: model, script: script, playhead: playhead)
        }
    }

    private var scrollingPage: some View {
        ScrollViewReader { proxy in
            ScrollView { page }
                .coordinateSpace(name: ReadAlongScroll.space)
                .onPreferenceChange(ReadAlongScroll.OffsetKey.self) { offset in
                    MainActor.assumeIsolated { scroll.scrolled(to: offset, isPlaying: session.isPlaying) }
                }
                .background {
                    ReadAlongFollower(proxy: proxy, playhead: playhead, scroll: scroll)
                }
        }
    }

    private var page: some View {
        VStack(spacing: 0) {
            ReadAlongHero(model: model, namespace: namespace, scroll: scroll)
            sentences
        }
        .frame(maxWidth: 680)
        .padding(.horizontal, AttenSpacing.xl)
        // Reserve the return control’s space even when it's hidden so
        // showing it never moves the final line beneath the transport.
        .padding(.bottom, AttenSpacing.xxl * 2)
        .attenScrollPadding()
        .frame(maxWidth: .infinity)
    }

    private var sentences: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(script.sentences) { sentence in
                ReadAlongSentenceRow(
                    sentence: sentence,
                    heading: headings[sentence.id],
                    startsParagraph: sentence.id > 0
                        && script.sentences[sentence.id - 1].paragraph != sentence.paragraph,
                    showsWords: script.hasWordTimings,
                    playhead: playhead
                ) {
                    session.seek(to: sentence.start)
                    scroll.follow()
                }
                .id(sentence.id)
            }
            // Ids of their own, apart from the sentences' the follower scrolls to.
            ForEach(remainder) { RemainderRow(part: $0).id("remainder.\($0.id)") }
        }
    }

    /// Word timings sit beside a book's recording. A recording without them —
    /// and a Create project, which never has them — is followed by the
    /// sentence, with times estimated from each sentence's length.
    ///
    /// A narration still generating is built again with each segment, and
    /// then handed on to its finished recording. Both are the same text going
    /// on, so the place is held and the page left where the reader has it.
    private func loadScript() async {
        let source = session.source
        let isGrowing = source == shownSource
        let isHandoff = if case let .progressive(book) = shownSource { session.book?.id == book } else { false }
        if !isGrowing, !isHandoff { playhead.set(nil) }
        if session.isProgressive, let book = model.progressiveBook {
            let timeline = model.progressivePlayer.timeline
            let (loaded, rest) = await Task.detached(priority: .userInitiated) {
                (ReadAlongSession.script(for: timeline), ReadAlongSession.remainder(of: book, after: timeline))
            }.value
            guard !Task.isCancelled else { return }
            let chapters = ReadAlongSession.listeningMap(book: book, timeline: timeline).chapters
            show(loaded, remainder: rest, source: source, isGrowing: isGrowing, headings: book.chapters.count > 1
                ? Self.headings(chapters.map { ($0.title, $0.start) }, in: loaded) : [:])
            return
        }
        guard let track = model.queue.current else {
            script = .empty
            remainder = []
            shownSource = nil
            return
        }
        let book = model.playingBook
        let project = model.playingProject
        let duration = model.playbackDuration
        let loaded = await Task.detached(priority: .userInitiated) { () -> ReadAlongScript in
            if book != nil, let timings = try? NarrationTimings.load(beside: track.url) {
                return ReadAlongScript(timings: timings)
            }
            if let book, book.hasBookAudio, book.audioURL == track.url {
                let chapters = book.playbackChapters
                return ReadAlongScript(estimating: chapters.map {
                    ($0.text, $0.startTime ?? 0, $0.endTime ?? duration)
                })
            }
            if let chapter = book?.chapters.first(where: { $0.id == track.id }) {
                return ReadAlongScript(estimating: [(chapter.text, 0, duration)])
            }
            if let project { return ReadAlongScript(estimating: [(project.text, 0, duration)]) }
            return .empty
        }.value
        guard !Task.isCancelled else { return }
        show(loaded, remainder: [], source: source, isGrowing: isGrowing,
             headings: Self.headings(for: book, trackURL: track.url, in: loaded))
    }

    private func show(
        _ loaded: ReadAlongScript, remainder: [ReadAlongRemainder], source: ReadAlongSession.Source?,
        isGrowing: Bool, headings: [Int: String]
    ) {
        script = loaded
        self.remainder = remainder
        self.headings = headings
        shownSource = source
        playhead.set(loaded.locate(time: session.clock))
        if !isGrowing { scroll.follow() }
    }

    private static func headings(for book: BookRecord?, trackURL: URL, in script: ReadAlongScript) -> [Int: String] {
        guard let book, book.hasBookAudio, book.audioURL == trackURL,
              book.playbackChapters.count > 1 else { return [:] }
        return headings(book.playbackChapters.map { ($0.title, $0.startTime ?? 0) }, in: script)
    }

    private static func headings(_ chapters: [(title: String, start: Double)], in script: ReadAlongScript) -> [Int: String] {
        var headings: [Int: String] = [:]
        for chapter in chapters {
            if let first = script.sentences.first(where: { $0.start >= chapter.start - 0.05 }), headings[first.id] == nil {
                headings[first.id] = chapter.title
            }
        }
        return headings
    }
}

// MARK: - Playhead

/// Where the voice is, published only when it moves to another word — a few
/// times a second — never once per frame.
///
/// The sentence and the word are held apart so that a new word re-draws the
/// one sentence it is in, and only a new sentence re-draws the rest.
@MainActor
@Observable
final class ReadAlongPlayhead {
    private(set) var sentence: Int?
    private(set) var word: Range<Int>?

    func set(_ place: ReadAlongPlace?) {
        if sentence != place?.sentence { sentence = place?.sentence }
        if word != place?.word { word = place?.word }
    }
}

/// Reads the player's clock every frame while it plays and moves the
/// playhead when the word under it changes. The binary search runs every
/// frame; the model hears about a word, not a frame.
private struct ReadAlongClock: View {
    let model: AppModel
    let script: ReadAlongScript
    let playhead: ReadAlongPlayhead

    private var session: ReadAlongSession { ReadAlongSession(model: model) }

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: !session.isPlaying)) { context in
            let place = locate(context.date)
            Color.clear.onChange(of: place, initial: true) { _, place in playhead.set(place) }
        }
        // A seek while paused moves the playhead with no frame to notice it.
        .onChange(of: session.position) { _, _ in playhead.set(locate(.now)) }
        .accessibilityHidden(true)
    }

    private func locate(_: Date) -> ReadAlongPlace? {
        script.locate(time: session.clock)
    }
}

// MARK: - Scrolling

/// How far the page has scrolled, and whether the page is following the
/// voice. While paused the reader can browse indefinitely. During playback
/// the page follows again after a few seconds without scrolling.
@MainActor
@Observable
final class ReadAlongScroll {
    static let space = "readalong"
    static let collapseDistance: CGFloat = 260
    static let resumeAfter: Duration = .seconds(4)

    /// How far the top of the page has moved up, in points.
    private(set) var offset: CGFloat = 0
    private(set) var isFollowing = true
    /// Bumped to ask the follower to bring the current sentence back.
    private(set) var recall = 0

    @ObservationIgnored private var programmaticUntil = Date.distantPast
    @ObservationIgnored private var resume: Task<Void, Never>?

    /// 0 with the cover at full size, 1 once it has become the header.
    var collapse: Double { min(1, max(0, Double(offset / Self.collapseDistance))) }

    func scrolled(to minY: CGFloat, isPlaying: Bool) {
        let moved = -minY
        guard abs(moved - offset) >= 0.5 else { return }
        offset = moved
        guard Date() > programmaticUntil else { return }
        isFollowing = false
        resume?.cancel()
        guard isPlaying else { return }
        resume = Task { [weak self] in
            try? await Task.sleep(for: Self.resumeAfter)
            guard !Task.isCancelled else { return }
            self?.follow()
        }
    }

    func playbackChanged(isPlaying: Bool) {
        resume?.cancel()
        if isPlaying && !isFollowing { follow() }
    }

    /// Follow the voice again, now.
    func follow() {
        resume?.cancel()
        isFollowing = true
        recall += 1
    }

    /// The follower is about to scroll; what moves in the next moment is not
    /// the reader's hand.
    func willScroll() {
        programmaticUntil = Date().addingTimeInterval(0.9)
    }

    struct OffsetKey: PreferenceKey {
        static let defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
    }
}

struct ReadAlongReturnButton: View {
    let scroll: ReadAlongScroll

    var body: some View {
        Button(action: scroll.follow) {
            Label("Return to narration", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        .buttonStyle(AttenSecondaryButtonStyle())
        .background(AttenColor.surface1, in: RoundedRectangle(cornerRadius: AttenRadius.control))
        .keyboardShortcut("l", modifiers: .command)
        .help("Show the current sentence (⌘L)")
        .accessibilityHint("Shows the current sentence without changing the playback position")
    }
}

/// Keeps the sentence being spoken a little above the middle of the window.
private struct ReadAlongFollower: View {
    let proxy: ScrollViewProxy
    let playhead: ReadAlongPlayhead
    let scroll: ReadAlongScroll
    @Environment(\.attenReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .onChange(of: playhead.sentence) { _, _ in bringCurrentIntoView() }
            .onChange(of: scroll.recall) { _, _ in bringCurrentIntoView() }
    }

    private func bringCurrentIntoView() {
        guard scroll.isFollowing, let sentence = playhead.sentence else { return }
        scroll.willScroll()
        withAnimation(AttenMotion.animation(.large, reduceMotion: reduceMotion)) {
            proxy.scrollTo(sentence, anchor: UnitPoint(x: 0.5, y: 0.4))
        }
    }
}

// MARK: - Text

struct ReadAlongSentenceRow: View {
    let sentence: ReadAlongSentence
    let heading: String?
    let startsParagraph: Bool
    let showsWords: Bool
    let playhead: ReadAlongPlayhead
    let seek: () -> Void

    var body: some View {
        let isCurrent = playhead.sentence == sentence.id
        VStack(alignment: .leading, spacing: AttenSpacing.sm) {
            if let heading {
                Text(heading)
                    .attenText(.label)
                    .foregroundStyle(AttenColor.text2)
                    .padding(.top, AttenSpacing.xl)
                    .accessibilityAddTraits(.isHeader)
            }
            Button(action: seek) {
                text(isCurrent: isCurrent)
                    .attenText(.reading)
                    .foregroundStyle(AttenColor.text1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    // Mark the margin so following the voice never changes
                    // line breaks or obscures a sentence the reader can seek to.
                    .overlay(alignment: .leading) {
                        if isCurrent {
                            Capsule()
                                .fill(AttenColor.signal)
                                .frame(width: 3)
                                .padding(.vertical, AttenSpacing.xxs)
                                .offset(x: -AttenSpacing.md)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isCurrent ? .isSelected : [])
            .accessibilityHint("Plays from this sentence")
        }
        .padding(.top, startsParagraph ? AttenSpacing.lg : AttenSpacing.xs)
    }

    /// The word being spoken is underlined in `signal`; the rest of the
    /// sentence is plain text.
    private func text(isCurrent: Bool) -> Text {
        guard isCurrent, showsWords, let word = playhead.word, word.upperBound <= sentence.text.count else {
            return Text(sentence.text)
        }
        let characters = Array(sentence.text)
        return Text(String(characters[..<word.lowerBound]))
            + Text(String(characters[word])).underline(true, color: AttenColor.signal)
            + Text(String(characters[word.upperBound...]))
    }
}

// MARK: - Cover and header

/// The large cover at the top of the page. Scrolling shrinks and fades it,
/// and the header takes over.
private struct ReadAlongHero: View {
    @Bindable var model: AppModel
    let namespace: Namespace.ID
    let scroll: ReadAlongScroll

    private var session: ReadAlongSession { ReadAlongSession(model: model) }

    var body: some View {
        let collapse = scroll.collapse
        VStack(spacing: AttenSpacing.md) {
            PlayingArtwork(model: model, height: 280)
                .matchedGeometryEffect(id: PlayerMatch.cover, in: namespace)
                .shadow(color: AttenColor.shadow.opacity(0.25), radius: 24, y: 12)
                .scaleEffect(1 - 0.2 * collapse, anchor: .bottom)
                .opacity(1 - collapse)
            VStack(spacing: AttenSpacing.xxs) {
                Text(session.title ?? "")
                    .attenText(.title1)
                    .foregroundStyle(AttenColor.text1)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .matchedGeometryEffect(id: PlayerMatch.title, in: namespace)
                if let subtitle {
                    Text(subtitle)
                        .attenText(.callout)
                        .foregroundStyle(AttenColor.text2)
                        .lineLimit(1)
                }
            }
            .opacity(1 - collapse)
            actions
        }
        .padding(.top, AttenSpacing.xxl)
        .padding(.bottom, AttenSpacing.xl)
        .frame(maxWidth: .infinity)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: ReadAlongScroll.OffsetKey.self,
                    value: proxy.frame(in: .named(ReadAlongScroll.space)).minY
                )
            }
        }
    }

    private var subtitle: String? {
        let parts = [session.subtitle, model.queue.position].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: AttenSpacing.lg) {
            if let book = session.book {
                Button("Read") {
                    model.section = .library
                    model.openInLibrary(.reader(book.id))
                }
                Button("Details") {
                    model.section = .library
                    model.openInLibrary(.book(book.id))
                }
            } else if model.playingProject != nil {
                Button("Open in Create") { model.section = .studio }
            }
        }
        .buttonStyle(AttenTertiaryButtonStyle())
    }
}

/// The cover and title, small, once the large cover has scrolled away.
private struct ReadAlongHeader: View {
    @Bindable var model: AppModel
    let scroll: ReadAlongScroll

    private var session: ReadAlongSession { ReadAlongSession(model: model) }

    var body: some View {
        let shown = min(1, max(0, (scroll.collapse - 0.6) / 0.4))
        HStack(spacing: AttenSpacing.sm) {
            PlayingArtwork(model: model, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title ?? "")
                    .attenText(.callout)
                    .fontWeight(.semibold)
                    .foregroundStyle(AttenColor.text1)
                    .lineLimit(1)
                if let subtitle = session.subtitle {
                    Text(subtitle)
                        .attenText(.callout)
                        .foregroundStyle(AttenColor.text2)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(AttenSpacing.xs)
        .frame(maxWidth: 680)
        .attenGlass(cornerRadius: AttenRadius.card)
        .opacity(shown)
        .offset(y: -8 * (1 - shown))
        .allowsHitTesting(shown > 0.5)
        .accessibilityHidden(shown < 0.5)
    }
}

/// Names shared with the mini player for the flight between the two.
enum PlayerMatch {
    static let cover = "player.cover"
    static let title = "player.title"
    static let play = "player.play"
}

// MARK: - Transport

struct ReadAlongTransport: View {
    @Bindable var model: AppModel
    let namespace: Namespace.ID
    let script: ReadAlongScript
    let playhead: ReadAlongPlayhead

    @State private var isShowingChapters = false
    @State private var isShowingBookmarks = false
    @Environment(\.attenIsOffscreenRender) private var isOffscreenRender

    private var session: ReadAlongSession { ReadAlongSession(model: model) }

    private var hasChapters: Bool {
        (model.playingBook?.playbackChapters.count ?? 0) > 1 || model.queue.tracks.count > 1
    }

    /// The recording's own chapters, when it has more than one.
    private var chapters: [ListeningMap.Chapter] {
        guard let map = session.listeningMap, map.chapters.count > 1 else { return [] }
        return map.chapters
    }

    var body: some View {
        VStack(spacing: AttenSpacing.xs) {
            HStack(spacing: AttenSpacing.sm) {
                Text(PlaybackFormat.timeText(session.position))
                    .frame(minWidth: 44, alignment: .leading)
                ScrubBar(
                    position: session.position,
                    duration: session.duration,
                    seek: session.seek(to:),
                    neutral: true,
                    chapters: chapters
                )
                Text(session.isCatchingUp ? "Catching up…" : "-" + PlaybackFormat.timeText(session.remaining))
                    .frame(minWidth: 44, alignment: .trailing)
            }
            .attenText(.label)
            .foregroundStyle(AttenColor.text2)
            // The scrubber names the chapter under the pointer just below
            // itself, over the row of buttons.
            .zIndex(1)

            ZStack {
                HStack(spacing: 0) {
                    VoiceLevelGlyph(model: model)
                    if !chapters.isEmpty { chapterButton }
                    if session.book != nil { bookmarkButton }
                    Spacer()
                    SleepTimerControl(timer: model.sleepTimer)
                    // A narration is heard as it is generated, at 1×.
                    if !session.isProgressive {
                        speed
                            .padding(.leading, AttenSpacing.xs)
                    }
                }
                HStack(spacing: AttenSpacing.xs) {
                    if hasChapters {
                        transportButton("backward.end.fill", "Previous chapter",
                                        enabled: model.hasPreviousChapter || model.playbackPosition > 3,
                                        action: model.playPrevious)
                    }
                    transportButton("gobackward.15", "Back 15 seconds") {
                        session.skip(by: -NowPlayingCenter.skipInterval)
                    }
                    ReadAlongPlayButton(model: model)
                        .matchedGeometryEffect(id: PlayerMatch.play, in: namespace)
                    transportButton("goforward.15", "Forward 15 seconds") {
                        session.skip(by: NowPlayingCenter.skipInterval)
                    }
                    if hasChapters {
                        transportButton("forward.end.fill", "Next chapter",
                                        enabled: model.hasNextChapter, action: model.playNext)
                    }
                }
            }
        }
        .padding(.horizontal, AttenSpacing.md)
        .padding(.vertical, AttenSpacing.sm)
        .frame(maxWidth: 680)
        .attenGlass(cornerRadius: AttenRadius.panel)
        .matchedGeometryEffect(id: "player", in: namespace)
    }

    private var chapterButton: some View {
        PlayerToolButton(systemImage: "list.bullet", label: "Chapters") { isShowingChapters = true }
            .popover(isPresented: $isShowingChapters, arrowEdge: .top) { chapterList }
    }

    private var chapterList: some View {
        let map = session.listeningMap
        return PlayerChapterList(
            chapters: chapters,
            current: map?.chapterIndex(at: session.position)
        ) { chapter in
            session.seek(to: chapter.start)
            if !session.isPlaying { session.toggle() }
            isShowingChapters = false
        }
    }

    private var bookmarkButton: some View {
        PlayerToolButton(systemImage: "bookmark", label: "Bookmarks") { isShowingBookmarks = true }
            .popover(isPresented: $isShowingBookmarks, arrowEdge: .top) { bookmarkList }
    }

    private var bookmarkList: some View {
        let book = session.book
        let map = session.listeningMap
        let entries = (book?.bookmarks ?? []).map { bookmark in
            PlayerBookmarkList.Entry(
                bookmark: bookmark,
                chapterTitle: book.flatMap { book in
                    book.chapters.indices.contains(bookmark.location.chapterIndex)
                        ? book.chapters[bookmark.location.chapterIndex].title : nil
                } ?? book?.title ?? "",
                time: map?.chapters.contains { $0.index == bookmark.location.chapterIndex } == true
                    ? session.time(of: bookmark, script: script) : nil
            )
        }
        return PlayerBookmarkList(
            entries: entries,
            add: { session.addBookmark(sentence: playhead.sentence, of: script) },
            jump: { entry in
                guard let time = entry.time else { return }
                session.seek(to: time)
                if !session.isPlaying { session.toggle() }
                isShowingBookmarks = false
            },
            remove: { entry in
                guard let book else { return }
                model.bookshelf.removeBookmark(entry.bookmark.id, from: book.id)
            }
        )
    }

    private func transportButton(
        _ systemImage: String,
        _ label: String,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(AttenColor.text1)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : AttenState.disabledOpacity)
        .help(label)
        .accessibilityLabel(label)
    }

    /// Speed is cheap to change and undoable, so it sits here, one click
    /// away, rather than being asked for before anything plays.
    @ViewBuilder private var speed: some View {
        if isOffscreenRender {
            speedLabel
        } else {
            speedMenu
        }
    }

    private var speedLabel: some View {
        Text(PlaybackFormat.rateText(model.playbackRate))
            .attenText(.label)
            .foregroundStyle(AttenColor.text2)
    }

    private var speedMenu: some View {
        Menu {
            ForEach(PlaybackFormat.rates, id: \.self) { rate in
                Button {
                    model.setPlaybackRate(rate)
                } label: {
                    if rate == model.playbackRate {
                        Label(PlaybackFormat.rateText(rate), systemImage: "checkmark")
                    } else {
                        Text(PlaybackFormat.rateText(rate))
                    }
                }
            }
        } label: {
            speedLabel
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(AttenColor.text2)
        .fixedSize()
        .help("Listening speed")
        .accessibilityLabel("Listening speed")
        .accessibilityValue(PlaybackFormat.rateText(model.playbackRate))
    }
}

/// Play and pause, with a glow that breathes with the voice while it plays.
private struct ReadAlongPlayButton: View {
    @Bindable var model: AppModel

    private var session: ReadAlongSession { ReadAlongSession(model: model) }

    var body: some View {
        Button(action: session.toggle) {
            Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(AttenColor.bg)
                .frame(width: 52, height: 52)
                .background(Circle().fill(AttenColor.text1))
                .contentTransition(.symbolEffect(.replace))
                .contentShape(Circle())
                .background {
                    if model.isPlaying {
                        VoiceLevel(model: model) { level in
                            Circle()
                                .fill(AttenColor.signal)
                                .blur(radius: 10)
                                .scaleEffect(1 + 0.22 * level)
                                .opacity(0.25 + 0.35 * level)
                        }
                        .transition(.opacity)
                    }
                }
        }
        .buttonStyle(.plain)
        .attenFocusRing(cornerRadius: 26)
        .help(session.isPlaying ? "Pause (Space)" : "Play (Space)")
        .accessibilityLabel(session.isPlaying ? "Pause" : "Play")
        .animation(.easeInOut(duration: AttenMotion.state), value: session.isPlaying)
    }
}

/// Four bars that rise and fall with the voice. Signal while it speaks.
private struct VoiceLevelGlyph: View {
    @Bindable var model: AppModel
    private static let shape: [CGFloat] = [0.55, 1, 0.75, 0.4]

    var body: some View {
        VoiceLevel(model: model) { level in
            HStack(spacing: 2) {
                ForEach(Self.shape.indices, id: \.self) { index in
                    Capsule()
                        .frame(width: 3, height: 16)
                        .scaleEffect(y: model.isPlaying ? Self.shape[index] * (0.3 + 0.7 * level) : 0.2)
                }
            }
            .foregroundStyle(model.isPlaying ? AttenColor.signal : AttenColor.text3)
        }
        .frame(width: 40, height: 40, alignment: .leading)
        .accessibilityHidden(true)
    }
}

/// Hands `content` the voice's level, fresh every frame while it plays.
/// Under Reduce Motion the level holds still at a middle value.
private struct VoiceLevel<Content: View>: View {
    let model: AppModel
    @ViewBuilder let content: (Double) -> Content
    @Environment(\.attenReduceMotion) private var reduceMotion

    static var heldLevel: Double { 0.5 }

    var body: some View {
        if reduceMotion {
            content(Self.heldLevel)
        } else {
            TimelineView(.animation(minimumInterval: nil, paused: !model.isPlaying)) { context in
                content(model.levelMeter.level(at: context.date))
            }
        }
    }
}

// MARK: - Keyboard

/// Space plays and pauses; the arrows skip fifteen seconds; ⌘D marks the
/// sentence being spoken, as it marks the page in the Reader.
private struct ReadAlongKeys: View {
    let model: AppModel
    let script: ReadAlongScript
    let playhead: ReadAlongPlayhead

    private var session: ReadAlongSession { ReadAlongSession(model: model) }

    var body: some View {
        ZStack {
            Button("Add bookmark") {
                session.addBookmark(sentence: playhead.sentence, of: script)
            }
            .keyboardShortcut("d", modifiers: .command)
            Button("Play or pause", action: session.toggle)
                .keyboardShortcut(.space, modifiers: [])
            Button("Back 15 seconds") { session.skip(by: -NowPlayingCenter.skipInterval) }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("Forward 15 seconds") { session.skip(by: NowPlayingCenter.skipInterval) }
                .keyboardShortcut(.rightArrow, modifiers: [])
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
