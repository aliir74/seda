import Foundation
import Testing

@testable import SedaCore

@Suite("Speaker echo in the mic track")
struct EchoWordFilterTests {
    private func words(_ text: String, channel: Int, at start: Double, step: Double = 0.3) -> [TimedWord] {
        text.split(separator: " ").enumerated().map { i, word in
            let begin = start + Double(i) * step
            return TimedWord(
                speakerId: channel == 0 ? "ch0_local" : "ch1_speaker_0",
                channel: channel, start: begin, end: begin + 0.2, text: String(word)
            )
        }
    }

    private func micText(_ words: [TimedWord]) -> String {
        EchoWordFilter.removingEcho(from: words).filter { $0.channel == 0 }.map(\.text).joined(separator: " ")
    }

    @Test("Remote speech picked up from the speakers is dropped; the user's own reply stays")
    func dropsEchoKeepsReply() {
        let remote = words("Can you share the report today?", channel: 1, at: 1)
        let echo = words("can you share the report today", channel: 0, at: 1.1)
        let reply = words("Yes I will send it", channel: 0, at: 4)
        let result = EchoWordFilter.removingEcho(from: remote + echo + reply)
        #expect(result.filter { $0.channel == 1 } == remote)
        #expect(result.filter { $0.channel == 0 } == reply)
    }

    @Test("One misheard and one missed word do not hide an echo; the misheard word stays, it could be the user's")
    func toleratesRecognizerErrors() {
        let remote = words("we should ship the new build on Friday", channel: 1, at: 1)
        var echo = words("we should skip the new build on Friday", channel: 0, at: 1.1)
        echo.remove(at: 4)
        #expect(micText(remote + echo) == "skip")
    }

    @Test("Persian echo is dropped")
    func dropsPersianEcho() {
        let remote = words("صدات قطع شد، نمیدونم چرا", channel: 1, at: 1)
        let echo = words("صدات قطع شد نمیدونم چرا", channel: 0, at: 1.05)
        #expect(micText(remote + echo).isEmpty)
    }

    @Test("Greeting each other at the same time keeps the user's words")
    func keepsShortOverlap() {
        #expect(
            micText(words("hello Ali", channel: 1, at: 1) + words("hello there", channel: 0, at: 1.1)) == "hello there")
        #expect(
            micText(words("good morning everyone", channel: 1, at: 1) + words("good morning", channel: 0, at: 1.1))
                == "good morning")
    }

    @Test("Repeating someone's sentence later is not echo")
    func keepsLaterRepeat() {
        let said = "the deadline is next Monday"
        #expect(micText(words(said, channel: 1, at: 1) + words(said, channel: 0, at: 5)) == said)
    }

    @Test("The user talking over the remote speaker keeps every word")
    func keepsDoubleTalk() {
        let mine = "sorry let me stop you there"
        #expect(
            micText(words("and then the server went down again", channel: 1, at: 1) + words(mine, channel: 0, at: 1))
                == mine)
    }

    @Test("A local addition after a long pause does not protect an earlier echo")
    func additionAfterPause() {
        let remote = words("ready for review", channel: 1, at: 1) + words("ship today", channel: 1, at: 6)
        let mic =
            words("ready for review", channel: 0, at: 1) + words("please ship today", channel: 0, at: 5.8, step: 0.2)
        #expect(micText(remote + mic) == "please ship today")
    }

    @Test("An objection that differs by one added word stays whole")
    func keepsNegation() {
        let mine = "we should not ship today"
        #expect(micText(words("we should ship today", channel: 1, at: 1) + words(mine, channel: 0, at: 1)) == mine)
    }

    @Test(
        "A longer objection keeps its ending too",
        arguments: [
            "we should not ship today after lunch",
            "we should really not ship today after lunch",
        ])
    func keepsWholeLongObjection(mine: String) {
        #expect(
            micText(
                words("we should ship today after lunch", channel: 1, at: 1, step: 0.2)
                    + words(mine, channel: 0, at: 1, step: 0.2)) == mine)
    }

    @Test("An added word protects its own sentence, not a whole monologue of echo")
    func addedWordProtectsLocally() {
        let spoken = (0..<40).map { "word\($0)" }
        var heard = spoken
        heard.insert("not", at: 20)
        let remote = words(spoken.joined(separator: " "), channel: 1, at: 1)
        let mic = words(heard.joined(separator: " "), channel: 0, at: 1)
        #expect(micText(remote + mic) == heard[12...28].joined(separator: " "))
    }

    @Test("Different sentences that share common words stay whole")
    func keepsSentenceSharingCommonWords() {
        let english = "I mean we need to stop now"
        #expect(
            micText(
                words("I think that we have to check it", channel: 1, at: 1, step: 0.25)
                    + words(english, channel: 0, at: 1)) == english)
        let persian = "من گفتم که الان این خراب میشه"
        #expect(
            micText(
                words("من فکر می‌کنم که باید این کار رو انجام بدیم", channel: 1, at: 1, step: 0.25)
                    + words(persian, channel: 0, at: 1)) == persian)
    }

    @Test("Extra words before or after the shared phrase keep the sentence whole")
    func keepsObjectionAroundPhrase() {
        let remote = words("we should ship it today", channel: 1, at: 1, step: 0.25)
        let before = "I don't think we should ship it today"
        #expect(micText(remote + words(before, channel: 0, at: 0.3, step: 0.25)) == before)
        let after = "we should ship it today no way"
        #expect(micText(remote + words(after, channel: 0, at: 1.05, step: 0.25)) == after)
    }

    @Test("Echo is found across Arabic and Persian letter forms")
    func matchesLetterVariants() {
        let remote = words("خیلی خوب کار میکنه", channel: 1, at: 1)
        let echo = words("خيلي خوب كار ميكنه", channel: 0, at: 1.05)
        #expect(micText(remote + echo).isEmpty)
    }

    @Test("The user's voice coming back from a remote speaker does not erase the user")
    func keepsUserWhenRemoteEchoesBack() {
        let said = "I think we should merge this PR today"
        #expect(
            micText(words(said, channel: 0, at: 1, step: 0.25) + words(said, channel: 1, at: 1.25, step: 0.25)) == said)
    }

    @Test("Short replies far apart never add up to an echo")
    func keepsRepliesAcrossSilence() {
        let both = [(1.0, "yes"), (20, "okay"), (45, "bye")]
        let all = both.flatMap { words($0.1, channel: 1, at: $0.0) + words($0.1, channel: 0, at: $0.0 + 0.1) }
        #expect(micText(all) == "yes okay bye")
    }

    @Test("The user saying it first is not echo")
    func keepsUserSpeakingFirst() {
        let said = "I agree completely"
        #expect(
            micText(words(said, channel: 0, at: 1, step: 0.2) + words(said, channel: 1, at: 1.7, step: 0.2)) == said)
    }

    @Test("One remote phrase hides one echo, not the user's repeat right after it")
    func keepsRepeatAfterEcho() {
        let said = "I agree completely"
        let remote = words(said, channel: 1, at: 1, step: 0.18)
        let echo = words(said, channel: 0, at: 1.05, step: 0.18)
        let repeated = words(said, channel: 0, at: 1.65, step: 0.18)
        let kept = EchoWordFilter.removingEcho(from: remote + echo + repeated)
        #expect(repeated.allSatisfy(kept.contains))
    }
}
