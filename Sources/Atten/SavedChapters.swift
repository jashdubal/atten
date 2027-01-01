import AttenCore
import AVFoundation
import Foundation

/// Rebuild as much of a contiguous run as can be verified, off the main
/// actor. Never skip a gap or discard valid chapters before one.
struct SavedChapters: Sendable {
    private(set) var timeline = ProgressiveTimeline()
    private(set) var files: [Int: URL] = [:]

    init(_ book: BookRecord, in range: Range<Int>) {
        var format: AVAudioFormat?
        for index in range {
            guard !Task.isCancelled, book.chapters.indices.contains(index),
                  let url = book.chapters[index].audioURL,
                  let file = try? AVAudioFile(forReading: url),
                  let times = try? NarrationTimings.load(beside: url),
                  Self.valid(times, for: file) else { break }
            if let format, format != file.processingFormat { break }
            format = file.processingFormat
            files[index] = url
            for segment in times.segments {
                timeline.append(chapterIndex: index, url: url, timing: segment)
            }
        }
    }

    private static func valid(_ times: NarrationTimings, for file: AVAudioFile) -> Bool {
        var end = 0.0
        for segment in times.segments {
            guard segment.start >= 0, abs(segment.start - end) < 0.001,
                  segment.duration > 0, segment.duration.isFinite else { return false }
            end = segment.start + segment.duration
        }
        // Allow encoder padding, never a truncated last sentence.
        let rate = file.processingFormat.sampleRate
        return end > 0 && rate > 0 && (end * rate).rounded() <= Double(file.length)
            && Double(file.length) / rate - end < 0.1
    }
}
