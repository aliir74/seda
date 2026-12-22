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

    @Test("One misheard and one missed word do not hide an echo")
    func toleratesRecognizerErrors() {
        let remote = words("we should ship the new build on Friday", channel: 1, at: 1)
        var echo = words("we should skip the new build on Friday", channel: 0, at: 1.1)
        echo.remove(at: 4)
        #expect(micText(remote + echo).isEmpty)
    }

    @Test("Persian echo is dropped")
    func dropsPersianEcho() {
        let remote = words("صدات قطع شد، نمیدونم چرا", channel: 1, at: 1)
        let echo = words("صدات قطع شد نمیدونم چرا", channel: 0, at: 1.05)
        #expect(micText(remote + echo).isEmpty)
    }

    @Test("Greeting each other at the same time keeps the user's words")
    func keepsShortOverlap() {
        #expect(micText(words("hello Ali", channel: 1, at: 1) + words("hello there", channel: 0, at: 1.1)) == "hello there")
        #expect(micText(words("good morning everyone", channel: 1, at: 1) + words("good morning", channel: 0, at: 1.1)) == "good morning")
    }

    @Test("Repeating someone's sentence later is not echo")
    func keepsLaterRepeat() {
        let said = "the deadline is next Monday"
        #expect(micText(words(said, channel: 1, at: 1) + words(said, channel: 0, at: 5)) == said)
    }

    @Test("The user talking over the remote speaker keeps every word")
    func keepsDoubleTalk() {
        let mine = "sorry let me stop you there"
        #expect(micText(words("and then the server went down again", channel: 1, at: 1) + words(mine, channel: 0, at: 1)) == mine)
    }
}
