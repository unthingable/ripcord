import Foundation
import Observation

/// A single word emitted by live transcript streaming.
struct TranscriptWord: Sendable {
    let word: String
    let start: TimeInterval
    let end: TimeInterval
    let source: String  // "sys" or "mic"
    /// Confirmed-through end time at emission. Words with end <= confirmedThrough are confirmed.
    let confirmedThrough: TimeInterval
    /// Whether a later decoder revision can replace this word.
    let isHypothesis: Bool
}

enum LiveTranscriptEvent: Sendable {
    case word(TranscriptWord)
    case retractHypotheses(source: String, from: TimeInterval)
    case confirm(source: String, through: TimeInterval)
    case sourceError(source: String, message: String?)
}

/// A phrase — a sequence of words from the same source separated by < pauseThreshold.
struct TranscriptPhrase: Identifiable {
    let id = UUID()
    var words: [TranscriptWord]
    var source: String

    var text: String { words.map(\.word).joined(separator: " ") }
    var startTime: TimeInterval? { words.first?.start }
}

/// A speaker turn — one or more consecutive phrases from the same source.
struct TranscriptTurn: Identifiable {
    let id = UUID()
    var source: String
    var phrases: [TranscriptPhrase]

    var startTime: TimeInterval? { phrases.first?.startTime }

    var speakerLabel: String { source == "mic" ? "You" : "Other" }

    var fullText: String {
        phrases.map(\.text).joined(separator: " ")
    }
}

/// Observable state for the live transcript panel.
///
/// Consumes live transcript events and groups words into phrases
/// (by pause detection) and turns (by speaker change).
@MainActor
@Observable
final class TranscriptState {
    private(set) var turns: [TranscriptTurn] = []
    private(set) var sourceErrors: [String: String] = [:]

    /// Whether the user has scrolled up (disables auto-scroll).
    var userScrolledUp = false

    /// Confirmed-through end time per source. Words with end <= this are confirmed.
    private(set) var confirmedThrough: [String: TimeInterval] = [:]

    private static let pauseThreshold: TimeInterval = 0.5
    private static let turnBreakThreshold: TimeInterval = 2.0

    /// Drop turns older than this relative to the newest confirmed word.
    /// Protects against unbounded growth if the user leaves live transcript on for days.
    private static let retentionSeconds: TimeInterval = 90 * 60
    /// Hard backstop if word rate or stream-time behavior ever defeats the time-based prune.
    private static let hardTurnCap = 2000

    /// Highest word.end observed from full-chunk (non-hypothesis) words.
    /// Used as the reference point for the retention window.
    private var maxSeenEnd: TimeInterval = 0

    private var consumeTask: Task<Void, Never>?

    /// Returns the confirmed-through end time for a given source.
    func confirmedEnd(for source: String) -> TimeInterval {
        confirmedThrough[source] ?? 0
    }

    /// Whether any available live transcript source can still publish words.
    func hasActiveSource(systemEnabled: Bool, microphoneAvailable: Bool) -> Bool {
        (systemEnabled && sourceErrors["sys"] == nil)
            || (microphoneAvailable && sourceErrors["mic"] == nil)
    }

    func startConsuming(_ stream: AsyncStream<LiveTranscriptEvent>) {
        consumeTask?.cancel()
        consumeTask = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                self?.apply(event)
            }
        }
    }

    func apply(_ event: LiveTranscriptEvent) {
        switch event {
        case .word(let word):
            addWord(word)
        case .retractHypotheses(let source, let from):
            retractHypotheses(source: source, from: from)
        case .confirm(let source, let through):
            confirm(source: source, through: through)
        case .sourceError(let source, let message):
            sourceErrors[source] = message
        }
    }

    /// Wait for the producer's completed stream to deliver its final events.
    func finishConsuming() async {
        await consumeTask?.value
        consumeTask = nil
    }

    func clear() {
        turns.removeAll()
        confirmedThrough.removeAll()
        sourceErrors.removeAll()
        maxSeenEnd = 0
    }

    private func confirm(source: String, through end: TimeInterval) {
        if end > (confirmedThrough[source] ?? 0) {
            confirmedThrough[source] = end
        }
    }

    private func addWord(_ word: TranscriptWord) {
        confirm(source: word.source, through: word.confirmedThrough)
        appendWord(word)
        if !word.isHypothesis {
            maxSeenEnd = max(maxSeenEnd, word.end)
            pruneOldTurns()
        }
    }

    /// Drop turns whose last word is older than the retention window, plus a hard count backstop.
    /// Only runs on full-chunk words (hypothesis words are transient).
    private func pruneOldTurns() {
        let cutoff = maxSeenEnd - Self.retentionSeconds
        while let first = turns.first,
              let lastEnd = first.phrases.last?.words.last?.end,
              lastEnd < cutoff {
            turns.removeFirst()
        }
        if turns.count > Self.hardTurnCap {
            turns.removeFirst(turns.count - Self.hardTurnCap)
        }
    }

    /// Append a word to the turn/phrase structure (standard path for both full-chunk and hypothesis).
    private func appendWord(_ word: TranscriptWord) {
        if var lastTurn = turns.last, lastTurn.source == word.source,
           let lastEnd = lastTurn.phrases.last?.words.last?.end
        {
            let gap = word.start - lastEnd

            if gap >= Self.turnBreakThreshold {
                // Long pause — start a new turn (same speaker, new "message")
                let phrase = TranscriptPhrase(words: [word], source: word.source)
                turns.append(TranscriptTurn(source: word.source, phrases: [phrase]))
            } else if gap >= Self.pauseThreshold {
                // Short pause — new phrase within the same turn
                lastTurn.phrases.append(TranscriptPhrase(words: [word], source: word.source))
                turns[turns.count - 1] = lastTurn
            } else {
                // Continuous speech — append to current phrase
                var lastPhrase = lastTurn.phrases[lastTurn.phrases.count - 1]
                lastPhrase.words.append(word)
                lastTurn.phrases[lastTurn.phrases.count - 1] = lastPhrase
                turns[turns.count - 1] = lastTurn
            }
        } else if turns.last?.source == word.source {
            // Same source but no words yet (empty turn after retraction)
            var lastTurn = turns[turns.count - 1]
            lastTurn.phrases.append(TranscriptPhrase(words: [word], source: word.source))
            turns[turns.count - 1] = lastTurn
        } else {
            // Different speaker or first word
            let phrase = TranscriptPhrase(words: [word], source: word.source)
            turns.append(TranscriptTurn(source: word.source, phrases: [phrase]))
        }
    }

    /// Remove provisional words retired by a token revision. Confirmed words stay intact.
    private func retractHypotheses(source: String, from: TimeInterval) {
        for turnIndex in turns.indices.reversed() where turns[turnIndex].source == source {
            var turn = turns[turnIndex]
            for phraseIndex in turn.phrases.indices.reversed() {
                turn.phrases[phraseIndex].words.removeAll {
                    $0.isHypothesis && $0.start >= from - 0.01
                }
                if turn.phrases[phraseIndex].words.isEmpty {
                    turn.phrases.remove(at: phraseIndex)
                }
            }
            if turn.phrases.isEmpty {
                turns.remove(at: turnIndex)
            } else {
                turns[turnIndex] = turn
            }
        }
    }
}
