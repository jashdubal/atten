import AttenCore
import AVFoundation
import Foundation
import Observation

/// Plays narration as it is generated, segment by segment, so listening can
/// start before the whole book — or even the whole chapter — is done.
///
/// A timeline tracks everything generated. The audio node only needs
/// the next few files, which can be whole chapters after a checkpoint.
/// Once narration finishes, `handoff()` hands the ordinary `AVAudioPlayer`
/// path the exact position to pick up from.
@MainActor
@Observable
final class ProgressivePlayer {
    enum State: Equatable {
        case idle
        case playing
        case paused
        /// Playback has reached the end of what has been generated so far and
        /// is waiting for more — not an error.
        case catchingUp
    }

    private(set) var state: State = .idle
    private(set) var position: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    /// The book this player is following. Nil once idle.
    private(set) var bookID: UUID?
    /// Fires whenever anything a listener (Now Playing, the mini player)
    /// would want to know about changes.
    var onChange: (() -> Void)?

    var isPlaying: Bool { state == .playing || state == .catchingUp }

    struct ActiveSentence {
        let chapterIndex: Int
        let wordsBefore: Int
        let wordCount: Int
    }

    /// The sentence sounding right now, placed by `NarrationTimings` rather
    /// than the running word count the generation sweep uses.
    var activeSentence: ActiveSentence? {
        guard !timeline.placed.isEmpty else { return nil }
        let located = timeline.narrationTimings.locate(time: position)
        guard located.segment >= 0, timeline.placed.indices.contains(located.segment) else { return nil }
        let entry = timeline.placed[located.segment]
        return ActiveSentence(chapterIndex: entry.chapterIndex, wordsBefore: entry.wordsBefore, wordCount: entry.wordCount)
    }

    /// Where the chapter being heard ends, once the next one has begun.
    var chapterEnd: TimeInterval? { timeline.chapterEnd(at: position) }

    /// The position right now, read from the engine rather than the last
    /// poll, for the read-along player to follow word by word.
    var currentTime: TimeInterval {
        guard state == .playing, let last = node.lastRenderTime,
              let playerTime = node.playerTime(forNodeTime: last) else { return position }
        // The engine can report negative sample times during preroll.
        // A seek resets position, including when the user rewinds.
        let rendered = anchor + Double(playerTime.sampleTime) / playerTime.sampleRate
        return min(max(position, rendered), duration)
    }

    /// The sleep timer's fade.
    var volume: Float {
        get { node.volume }
        set { node.volume = newValue }
    }

    private(set) var timeline = ProgressiveTimeline()
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    /// The last timeline entry covered by the node's bounded file queue.
    private var lastScheduledIndex = -1
    static let lookahead = 8
    @ObservationIgnored private var scheduled: [Int: AVAudioFile] = [:]
    var scheduledFileCount: Int { scheduled.count }
    private var scheduleID = UUID()
    private var checkpoints: [Int: URL] = [:]

    func place(in book: BookRecord) -> NarrationPlace? {
        let time = currentTime
        guard bookID == book.id, state != .idle, let index = timeline.index(at: time) else { return nil }
        let entry = timeline.placed[index]
        guard book.chapters.indices.contains(entry.chapterIndex) else { return nil }
        let offset = entry.timing.start + min(time - entry.start, entry.timing.duration)
        guard offset.isFinite, offset >= entry.timing.start else { return nil }
        return NarrationPlace(chapterID: book.chapters[entry.chapterIndex].id, voiceID: book.voiceID,
                              segment: entry.timing, position: offset)
    }

    func restorePlace(in book: BookRecord, from entries: ArraySlice<ProgressiveTimeline.Placed>) {
        guard bookID == book.id, state == .idle, book.audioPath == nil, book.previousChapters == nil,
              let place = book.pendingPlace,
              let entry = entries.first(where: {
                  book.chapters.indices.contains($0.chapterIndex)
                      && book.chapters[$0.chapterIndex].id == place.chapterID
                      && place.matches($0.timing, voiceID: book.voiceID)
              }) else { return }
        seek(to: entry.start + (place.position - entry.timing.start))
    }

    func restore(_ book: BookRecord, saved: SavedChapters) -> Bool {
        guard let first = saved.timeline.placed.first else { return false }
        let count = timeline.placed.count
        if bookID == nil {
            guard first.chapterIndex == 0 else { return false }
            bookID = book.id
            timeline = saved.timeline
        } else {
            guard bookID == book.id, let last = timeline.placed.last,
                  first.chapterIndex == last.chapterIndex + 1 else { return false }
            for entry in saved.timeline.placed {
                timeline.append(chapterIndex: entry.chapterIndex, url: entry.url, timing: entry.timing)
            }
        }
        checkpoints.merge(saved.files) { _, new in new }
        duration = timeline.duration
        restorePlace(in: book, from: timeline.placed[count...])
        if state == .playing { fillQueue() }
        if state == .catchingUp { play() }
        return true
    }

    func checkpoint(bookID: UUID, chapter: Int, file: URL) {
        guard self.bookID == bookID else { return }
        checkpoints[chapter] = file
    }

    /// The timeline position at which the node's own clock last restarted —
    /// only a seek moves this, since a pause leaves the node's sample clock
    /// where it was.
    private var anchor: TimeInterval = 0
    private var poll: Timer?

    /// Starts (or continues) following `bookID`. A segment for a different
    /// book means narration moved on; this player starts over for it.
    func receive(bookID: UUID, chapterIndex: Int, segment: SegmentReady) {
        guard let file = try? AVAudioFile(forReading: segment.url), file.length > 0 else { return }
        if self.bookID != bookID {
            reset()
            self.bookID = bookID
        }
        if format == nil && timeline.placed.isEmpty { configure(file.processingFormat) }
        timeline.append(chapterIndex: chapterIndex, url: segment.url, timing: segment.timing)
        duration = timeline.duration
        if state == .playing {
            fillQueue()
        } else if state == .catchingUp {
            play()
            return
        }
        onChange?()
    }

    private func configure(_ fileFormat: AVAudioFormat) {
        format = fileFormat
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: fileFormat)
        engine.prepare()
    }

    /// Plays from the current position — the start, if nothing has played
    /// yet, or wherever a pause or a catch-up left off.
    func play() {
        guard bookID != nil, !timeline.placed.isEmpty, state != .playing else { return }
        // A recovered timeline has no live audio graph until Play. Avoid
        // opening the output device on the main actor just to restore a pause.
        if format == nil {
            guard let url = timeline.placed.first?.url,
                  let file = try? AVAudioFile(forReading: url) else { return }
            configure(file.processingFormat)
        }
        // A missing lookahead file can make the initial seek fail. Retry
        // the same window on the next Play, never refill from chapter one.
        if state == .paused && lastScheduledIndex == -1 && scheduled.isEmpty {
            seek(to: position)
            guard scheduledFileCount > 0 || position == duration else { return }
        }
        if !engine.isRunning {
            do { try engine.start() } catch { return }
        }
        if position >= duration {
            state = .catchingUp
            onChange?()
            return
        }
        fillQueue()
        guard scheduledFileCount > 0 else {
            state = .paused
            onChange?()
            return
        }
        node.play()
        state = .playing
        startPolling()
        onChange?()
    }

    func pause() {
        guard state == .playing || state == .catchingUp else { return }
        position = currentTime
        node.pause()
        state = .paused
        stopPolling()
        onChange?()
    }

    func toggle() {
        isPlaying ? pause() : play()
    }

    /// Moves to `time`, clamped to what has been generated so far.
    func seek(to time: TimeInterval) {
        guard bookID != nil, !timeline.placed.isEmpty else { return }
        let target = min(max(0, time), duration)
        guard let index = timeline.index(at: target) else { return }
        if format == nil {
            position = target
            state = .paused
            onChange?()
            return
        }
        // Resolve the new window before disturbing existing playback.
        var pending: [Source] = []
        var cursor = index
        while target < duration, cursor < timeline.placed.count, pending.count < Self.lookahead {
            guard let source = source(at: cursor, target: target) else { return }
            pending.append(source)
            cursor = source.last + 1
        }
        let resume = isPlaying
        scheduleID = UUID()
        node.stop()
        scheduled.removeAll()
        lastScheduledIndex = target >= duration ? timeline.placed.count - 1 : index - 1
        for item in pending { schedule(item) }
        anchor = target
        position = target
        state = .paused
        stopPolling()
        if resume { play() } else { onChange?() }
    }

    /// Ends progressive playback and returns where to resume — for the
    /// ordinary `AVAudioPlayer` to pick up seamlessly once the assembled file
    /// exists.
    func handoff() -> (position: TimeInterval, wasPlaying: Bool) {
        let result = (currentTime, isPlaying)
        reset()
        return result
    }

    /// Stops the engine unconditionally: narration was cancelled, failed, or
    /// the app is quitting. Safe to call whether or not this player is
    /// currently following anything.
    func stop() {
        reset()
    }

    private struct Source {
        let file: AVAudioFile
        let frame: AVAudioFramePosition
        let count: AVAudioFrameCount
        let last: Int
    }

    /// Once a chapter is saved it replaces all its temporary segments.
    /// A refill can land midway through that chapter, after the files
    /// already scheduled before the checkpoint.
    private func source(at index: Int, target: TimeInterval) -> Source? {
        let entry = timeline.placed[index]
        let chapter = checkpoints[entry.chapterIndex]
        let start = entry.start - (chapter == nil ? 0 : entry.timing.start)
        guard let file = try? AVAudioFile(forReading: chapter ?? entry.url),
              file.processingFormat == format else { return nil }
        let offset = max(0, target - start)
        let rate = file.processingFormat.sampleRate
        guard let frame = AVAudioFramePosition(exactly: (offset * rate).rounded()),
              frame < file.length else { return nil }
        var end = file.length
        var last = index
        if chapter != nil {
            while last + 1 < timeline.placed.count,
                  timeline.placed[last + 1].chapterIndex == entry.chapterIndex {
                last += 1
            }
            // A short but decodable checkpoint must not mark missing audio
            // as heard. Ignore any extra encoder padding at the end.
            let final = timeline.placed[last].timing
            guard let expected = AVAudioFramePosition(exactly: ((final.start + final.duration) * rate).rounded()),
                  expected <= file.length else { return nil }
            end = expected
        }
        guard end > frame, let count = AVAudioFrameCount(exactly: end - frame) else { return nil }
        return Source(file: file, frame: frame, count: count, last: last)
    }

    private func fillQueue() {
        while scheduledFileCount < Self.lookahead, lastScheduledIndex + 1 < timeline.placed.count {
            let next = lastScheduledIndex + 1
            guard let item = source(at: next, target: timeline.placed[next].start) else { return }
            schedule(item)
        }
    }

    private func schedule(_ source: Source) {
        let (file, frame, index) = (source.file, source.frame, source.last)
        lastScheduledIndex = index
        scheduled[index] = file
        let id = scheduleID
        node.scheduleSegment(
            file, startingFrame: frame, frameCount: source.count, at: nil,
            completionCallbackType: .dataPlayedBack
        ) { @Sendable [weak self] _ in
            Task { @MainActor in self?.handleFinished(index: index, id: id) }
        }
    }

    private func handleFinished(index: Int, id: UUID) {
        guard id == scheduleID, let file = scheduled.removeValue(forKey: index) else { return }
        // The node can retain even a played file until it stops.
        if #available(macOS 15, *) { file.close() }
        guard state == .playing else { return }
        fillQueue()
        guard scheduledFileCount == 0 else { return }
        node.pause()
        if lastScheduledIndex == timeline.placed.count - 1 {
            position = duration
            state = .catchingUp
        } else {
            // A missing source must never be skipped or marked as heard.
            position = timeline.placed[lastScheduledIndex + 1].start
            scheduleID = UUID()
            node.stop()
            anchor = position
            state = .paused
        }
        stopPolling()
        onChange?()
    }

    private func startPolling() {
        stopPolling()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPosition() }
        }
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
    }

    private func stopPolling() {
        poll?.invalidate()
        poll = nil
    }

    private func refreshPosition() {
        guard state == .playing else { return }
        position = currentTime
        onChange?()
    }

    private func reset() {
        scheduleID = UUID()
        checkpoints.removeAll()
        stopPolling()
        node.stop()
        if engine.isRunning { engine.stop() }
        if format != nil {
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
        timeline = ProgressiveTimeline()
        lastScheduledIndex = -1
        scheduled.removeAll()
        anchor = 0
        position = 0
        duration = 0
        format = nil
        state = .idle
        bookID = nil
        onChange?()
    }
}
