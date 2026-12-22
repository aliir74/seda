import Foundation

/// Drops remote speech that the mic picked up from the speakers, so it is not credited to the local user.
///
/// The system track (channel 1) holds the clean copy of everything the speakers played. A run of mic words
/// (channel 0) that repeats system words in the same order at the same time is echo. Short matches stay:
/// two people often say "hello" or "yes" together, and losing the user's words is worse than a stray echo.
enum EchoWordFilter {
    static let maxSkewSeconds: TimeInterval = 0.75
    static let minMatchedWords = 3
    /// Mic words between two matches that the recognizer may have misheard.
    static let maxMisheardWords = 1
    /// System words the mic may have missed between two matches.
    static let maxMissedWords = 2

    static func removingEcho(from words: [TimedWord]) -> [TimedWord] {
        let mic = words.filter { $0.channel == 0 }.sorted { $0.start < $1.start }
        let system = words.filter { $0.channel == 1 }.sorted { $0.start < $1.start }
        guard mic.count >= minMatchedWords, system.count >= minMatchedWords else { return words }

        let micKeys = mic.map { normalized($0.text) }
        let systemKeys = system.map { normalized($0.text) }
        var kept: [TimedWord] = []
        var index = 0
        var windowStart = 0
        while index < mic.count {
            while windowStart < system.count, system[windowStart].start < mic[index].start - maxSkewSeconds {
                windowStart += 1
            }
            var best: (matches: Int, end: Int) = (0, index)
            var candidate = windowStart
            while candidate < system.count, isAligned(mic[index], system[candidate]) {
                if !micKeys[index].isEmpty, micKeys[index] == systemKeys[candidate] {
                    let run = followRun(from: index, candidate, mic, system, micKeys, systemKeys)
                    if run.matches > best.matches { best = run }
                }
                candidate += 1
            }
            if best.matches >= minMatchedWords {
                index = best.end + 1
            } else {
                kept.append(mic[index])
                index += 1
            }
        }
        return words.filter { $0.channel != 0 } + kept
    }

    /// Extends a match forward in both tracks; returns the match count and the last matched mic index.
    private static func followRun(
        from micStart: Int, _ systemStart: Int,
        _ mic: [TimedWord], _ system: [TimedWord],
        _ micKeys: [String], _ systemKeys: [String]
    ) -> (matches: Int, end: Int) {
        var matches = 1
        var micIndex = micStart
        var systemIndex = systemStart
        while let next = nextMatch(after: micIndex, systemIndex, mic, system, micKeys, systemKeys) {
            matches += 1
            (micIndex, systemIndex) = next
        }
        return (matches, micIndex)
    }

    private static func nextMatch(
        after micIndex: Int, _ systemIndex: Int,
        _ mic: [TimedWord], _ system: [TimedWord],
        _ micKeys: [String], _ systemKeys: [String]
    ) -> (Int, Int)? {
        for micStep in 1...(maxMisheardWords + 1) {
            for systemStep in 1...(maxMissedWords + 1) {
                let m = micIndex + micStep
                let s = systemIndex + systemStep
                guard m < mic.count, s < system.count else { continue }
                if !micKeys[m].isEmpty, micKeys[m] == systemKeys[s], isAligned(mic[m], system[s]) { return (m, s) }
            }
        }
        return nil
    }

    private static func isAligned(_ lhs: TimedWord, _ rhs: TimedWord) -> Bool {
        abs(lhs.start - rhs.start) <= maxSkewSeconds
    }

    private static func normalized(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }
}
