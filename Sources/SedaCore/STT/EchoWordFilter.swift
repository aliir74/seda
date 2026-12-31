import Foundation

/// Drops remote speech that the mic picked up from the speakers, so it is not credited to the local user.
///
/// The system track (channel 1) holds the clean copy of everything the speakers played. A run of mic words
/// (channel 0) that repeats system words in the same order at the same time is echo. Short matches stay:
/// two people often say "hello" or "yes" together, and losing the user's words is worse than a stray echo.
enum EchoWordFilter {
    /// Echo follows playback. The small lead only absorbs recognizer timing jitter; a larger one
    /// would match the user's words against their own voice coming back from a remote speaker.
    static let maxLeadSeconds: TimeInterval = 0.15
    static let maxLagSeconds: TimeInterval = 0.75
    /// A longer pause between matched mic words ends the run, so separate short replies never add up.
    static let maxPauseSeconds: TimeInterval = 1.5
    /// Mic words closer than this belong to the same breath.
    static let sameBreathSeconds: TimeInterval = 0.3
    static let minMatchedWords = 3
    /// System words the mic may have missed or misheard between two matches.
    static let maxMissedWords = 2
    /// Extra mic words in a row that still count as the user adding to a phrase ("we should REALLY NOT ship").
    static let maxAddedWords = 3
    /// Mic words on each side of an added word that stay, because the user is the one talking there.
    static let protectedWords = 8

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
            while firstUnusedSystem < system.count,
                system[firstUnusedSystem].start < mic[index].start - maxLagSeconds
            {
                firstUnusedSystem += 1
            }
            if firstUnusedSystem >= system.count { break }
            var best = Run()
            for candidate in firstUnusedSystem..<system.count {
                if system[candidate].start > mic[index].start + maxLeadSeconds { break }
                guard tracks.matches(index, candidate) else { continue }
                let run = followRun(from: Match(mic: index, system: candidate), in: tracks)
                if run.matches.count > best.matches.count { best = run }
            }
            if best.matches.count >= minMatchedWords, let last = best.matches.last {
                echo.formUnion(best.echoIndices)
                index = last.mic + 1
                firstUnusedSystem = last.system + 1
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

    private struct Run {
        var matches: [Match] = []
        /// Mic indices of words the system track does not have.
        var added: [Int] = []

        var echoIndices: [Int] {
            matches.map(\.mic).filter { index in
                added.allSatisfy { abs($0 - index) > protectedWords }
            }
        }
    }

    private struct Tracks {
        let mic: [TimedWord]
        let system: [TimedWord]
        let micKeys: [String]
        let systemKeys: [String]

        func matches(_ m: Int, _ s: Int) -> Bool {
            guard m < mic.count, s < system.count, !micKeys[m].isEmpty, micKeys[m] == systemKeys[s] else {
                return false
            }
            let lag = mic[m].start - system[s].start
            return lag >= -maxLeadSeconds && lag <= maxLagSeconds
        }

        /// Whether mic word `m` was said in the same breath as its neighbor, with no system word at that time.
        func isAddedWord(_ m: Int, besideMic neighbor: Int, system s: Int) -> Bool {
            guard mic.indices.contains(m) else { return false }
            let (first, second) = m < neighbor ? (mic[m], mic[neighbor]) : (mic[neighbor], mic[m])
            guard second.start - first.end <= sameBreathSeconds else { return false }
            guard system.indices.contains(s) else { return true }
            let lag = mic[m].start - system[s].start
            return lag < -maxLeadSeconds || lag > maxLagSeconds
        }

        func isContinuous(_ last: Match, _ next: Match) -> Bool {
            mic[next.mic].start - mic[last.mic].end <= maxPauseSeconds
        }
    }

    /// Extends a match forward in both tracks.
    private static func followRun(from start: Match, in tracks: Tracks) -> Run {
        var run = Run(matches: [start])
        var last = start
        var lastWasMisheard = false
        while let next = nextMatch(after: last, in: tracks) {
            // Echo is mostly consecutive matches. Skipping every other word is two different sentences.
            let isMisheard = next.mic > last.mic + 1 && next.system > last.system + 1
            if isMisheard, lastWasMisheard { break }
            lastWasMisheard = isMisheard
            // Skipping a mic word without skipping a system word means the user added it.
            if next.system == last.system + 1 {
                run.added.append(contentsOf: (last.mic + 1)..<next.mic)
            }
            run.matches.append(next)
            last = next
        }
        // "I don't think we should ship it": words around the run that the system track has no counterpart for.
        if tracks.isAddedWord(start.mic - 1, besideMic: start.mic, system: start.system - 1) {
            run.added.append(start.mic - 1)
        }
        if tracks.isAddedWord(last.mic + 1, besideMic: last.mic, system: last.system + 1) {
            run.added.append(last.mic + 1)
        }
        return run
    }

    private static func nextMatch(after last: Match, in tracks: Tracks) -> Match? {
        // First the echo shapes: the next word, missed system words, or one misheard word.
        for micStep in 1...2 {
            for systemStep in micStep...(maxMissedWords + 1) {
                let next = Match(mic: last.mic + micStep, system: last.system + systemStep)
                if tracks.matches(next.mic, next.system) { return tracks.isContinuous(last, next) ? next : nil }
            }
        }
        for micStep in 2...(maxAddedWords + 1) {
            let next = Match(mic: last.mic + micStep, system: last.system + 1)
            if tracks.matches(next.mic, next.system) { return tracks.isContinuous(last, next) ? next : nil }
        }
        return nil
    }

    /// The two tracks are transcribed separately, so one word can come back in different Unicode forms,
    /// or with Arabic instead of Persian letters.
    private static func normalized(_ text: String) -> String {
        let folded = text.lowercased().precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "\u{064A}", with: "\u{06CC}")
            .replacingOccurrences(of: "\u{0643}", with: "\u{06A9}")
        return String(
            folded.unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0) && !CharacterSet.nonBaseCharacters.contains($0)
            })
    }
}
