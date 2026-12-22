import Foundation

/// Drops remote speech that the mic picked up from the speakers, so it is not credited to the local user.
///
/// The system track (channel 1) holds the clean copy of everything the speakers played. A run of mic words
/// (channel 0) that repeats system words in the same order at the same time is echo. Short matches stay:
/// two people often say "hello" or "yes" together, and losing the user's words is worse than a stray echo.
enum EchoWordFilter {
    /// Echo follows playback. The small lead only absorbs recognizer timing jitter.
    static let maxLeadSeconds: TimeInterval = 0.3
    static let maxLagSeconds: TimeInterval = 0.75
    /// A longer pause between matched mic words ends the run, so separate short replies never add up.
    static let maxPauseSeconds: TimeInterval = 1.5
    static let minMatchedWords = 3
    /// System words the mic may have missed or misheard between two matches.
    static let maxMissedWords = 2

    static func removingEcho(from words: [TimedWord]) -> [TimedWord] {
        let mic = words.filter { $0.channel == 0 }.sorted { $0.start < $1.start }
        let system = words.filter { $0.channel == 1 }.sorted { $0.start < $1.start }
        guard mic.count >= minMatchedWords, system.count >= minMatchedWords else { return words }

        let tracks = Tracks(
            mic: mic, system: system,
            micKeys: mic.map { normalized($0.text) },
            systemKeys: system.map { normalized($0.text) }
        )
        var echo: Set<Int> = []
        var index = 0
        // Each system word explains at most one mic word, so a real repeat after an echo stays.
        var firstUnusedSystem = 0
        while index < mic.count {
            var best: [Match] = []
            for candidate in firstUnusedSystem..<system.count {
                if system[candidate].start > mic[index].start + maxLeadSeconds { break }
                guard tracks.matches(index, candidate) else { continue }
                let run = followRun(from: Match(mic: index, system: candidate), in: tracks)
                if run.count > best.count { best = run }
            }
            if best.count >= minMatchedWords, let last = best.last {
                echo.formUnion(best.map(\.mic))
                index = last.mic + 1
                firstUnusedSystem = last.system + 1
                if firstUnusedSystem >= system.count { break }
            } else {
                index += 1
            }
        }
        // Only matched words go. An unmatched word inside a run may be the user's own.
        let kept = mic.indices.filter { !echo.contains($0) }.map { mic[$0] }
        return words.filter { $0.channel != 0 } + kept
    }

    private struct Match {
        let mic: Int
        let system: Int
    }

    private struct Tracks {
        let mic: [TimedWord]
        let system: [TimedWord]
        let micKeys: [String]
        let systemKeys: [String]

        func matches(_ m: Int, _ s: Int) -> Bool {
            guard m < mic.count, s < system.count, !micKeys[m].isEmpty, micKeys[m] == systemKeys[s] else { return false }
            let lag = mic[m].start - system[s].start
            return lag >= -maxLeadSeconds && lag <= maxLagSeconds
        }
    }

    /// Extends a match forward in both tracks.
    private static func followRun(from start: Match, in tracks: Tracks) -> [Match] {
        var run = [start]
        var last = start
        while let next = nextMatch(after: last, in: tracks) {
            run.append(next)
            last = next
        }
        return run
    }

    private static func nextMatch(after last: Match, in tracks: Tracks) -> Match? {
        // A misheard word replaces a system word, so skipping a mic word must skip a system word too.
        // An extra mic word ("we should NOT ship") means the user is talking, and ends the run.
        for micStep in 1...2 {
            for systemStep in micStep...(maxMissedWords + 1) {
                let next = Match(mic: last.mic + micStep, system: last.system + systemStep)
                guard tracks.matches(next.mic, next.system) else { continue }
                let pause = tracks.mic[next.mic].start - tracks.mic[last.mic].end
                return pause <= maxPauseSeconds ? next : nil
            }
        }
        return nil
    }

    private static func normalized(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }
}
