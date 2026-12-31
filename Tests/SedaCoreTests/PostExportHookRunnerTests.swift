import Foundation
import Testing

@testable import SedaCore

@Suite("PostExportHookRunner shell execution")
struct PostExportHookRunnerTests {
    @Test("Executes shell command with SEDA_* env vars, captures stderr/exit code, handles empty & timeout")
    func realShellExecution() async throws {
        let runner = PostExportHookRunner()

        let empty = try await runner.run(command: "   ", environment: [:], timeoutSeconds: 5)
        #expect(empty.exitCode == 0)
        #expect(empty.stdout.isEmpty)

        let ok = try await runner.run(
            command: "printf '%s|%s' \"$SEDA_TITLE\" \"$SEDA_CALENDAR\"",
            environment: ["SEDA_TITLE": "Sprint Review", "SEDA_CALENDAR": "OVOU"],
            timeoutSeconds: 5
        )
        #expect(ok.exitCode == 0)
        #expect(ok.stdout == "Sprint Review|OVOU")

        let fail = try await runner.run(
            command: "echo boom >&2; exit 7",
            environment: [:],
            timeoutSeconds: 5
        )
        #expect(fail.exitCode == 7)
        #expect(fail.stderr.contains("boom"))

        let timedOut = try await runner.run(
            command: "sleep 30",
            environment: [:],
            timeoutSeconds: 5
        )
        #expect(timedOut.exitCode != 0)
    }
}

extension PostExportHookRunnerTests {
    @Test("Large stderr and stdout cannot block each other while the hook is running")
    func largeHookOutput() async throws {
        let result = try await PostExportHookRunner().run(
            command: "printf '%524288s' err >&2; printf '%524288s' out; exit 7",
            environment: [:], timeoutSeconds: 10)
        #expect(result.exitCode == 7)
        #expect(result.stderr.utf8.count == 524288)
        #expect(result.stdout.utf8.count == 524288)
        #expect(result.stderr.hasSuffix("err"))
        #expect(result.stdout.hasSuffix("out"))
    }
}

extension PostExportHookRunnerTests {
    @Test("Non-UTF8 output affects only the stream containing the invalid bytes")
    func binaryOutput() async throws {
        for stream in [1, 2] {
            let result = try await PostExportHookRunner().run(
                command: "printf '\\377' >&\(stream); printf valid >&\(3-stream)",
                environment: [:], timeoutSeconds: 5)
            #expect(result.exitCode == 0)
            #expect(result.stdout == (stream == 1 ? "" : "valid"))
            #expect(result.stderr == (stream == 2 ? "" : "valid"))
        }
    }

    @Test("Missing shell reports a launch failure without waiting for the hook timeout")
    func missingShell() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        await #expect(throws: CocoaError.self) {
            _ = try await PostExportHookRunner(shell: missing).run(command: "true", environment: [:])
        }
    }
}

extension PostExportHookRunnerTests {
    @Test(
        "A child inheriting both streams cannot hold the hook open after shell exit or timeout",
        arguments: [
            "sleep 30; echo done",
            // Exit on a closed pipe instead of leaving an orphan sleep for 30 seconds.
            "(for i in {1..30}; do sleep 1; echo tick || break; done) & echo ok",
            // The shell ignores TERM, but its sleep can still be interrupted.
            // Keep waiting for escalation unless the full sleep completes.
            "trap '' TERM; until sleep 30; do :; done; echo done",
        ])
    func inheritedStreams(_ command: String) async throws {
        let start = ContinuousClock.now
        let result = try await PostExportHookRunner().run(
            command: "echo ready >&2; " + command, environment: [:], timeoutSeconds: 5)
        let elapsed = start.duration(to: .now)
        // Allow for scheduling on shared runners, but fail well before natural completion.
        #expect(elapsed < .seconds(15))
        #expect(result.stderr.contains("ready"))
        if command.contains("&") {
            #expect(result.exitCode == 0)
            #expect(result.stdout.contains("ok"))
        } else {
            #expect(result.exitCode != 0)
            #expect(!result.stdout.contains("done"))
        }
    }
}

extension PostExportHookRunnerTests {
    @Test("Only a running hook leading its own isolated group can receive a group signal")
    func signalTargets() {
        let target = PostExportHookRunner.signalTarget
        #expect(target(42, 42, 20, true) == -42)
        #expect(target(42, 42, 42, true) == 42)
        #expect(target(42, 20, 20, true) == 42)
        #expect(target(42, -1, 20, true) == nil)
        #expect(target(1, 1, 20, true) == nil)
        #expect(target(42, 42, 20, false) == nil)
    }

    @Test("Interrupted reads retry while EOF and permanent errors close the stream")
    func streamReads() {
        let ended = PostExportHookRunner.streamEnded
        #expect(!ended(-1, EINTR))
        #expect(!ended(1, EIO))
        #expect(ended(0, EINTR))
        #expect(ended(-1, EIO))
    }

    @Test(
        "Invalid or oversized deadlines still allow normal exit",
        arguments: [Double.infinity, Double.greatestFiniteMagnitude])
    func invalidDeadline(_ timeout: Double) async throws {
        let result = try await PostExportHookRunner().run(command: "exit 3", environment: [:], timeoutSeconds: timeout)
        #expect(result.exitCode == 3)
    }
}

extension PostExportHookRunnerTests {
    @Test("A drain cutoff preserves text before a split UTF-8 scalar")
    func splitScalar() throws {
        // Hold the write ends ourselves so even a delayed collector sees a cutoff, never EOF.
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try shell.run()
        shell.waitUntilExit()
        let stdout = Pipe()
        let stderr = Pipe()
        defer {
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForWriting.close()
        }
        try stdout.fileHandleForWriting.write(contentsOf: Data("ready".utf8) + [0xF0, 0x9F, 0x98])
        try stderr.fileHandleForWriting.write(contentsOf: Data("ok".utf8) + [0xE2])
        let result = PostExportHookRunner.collect(shell, pipes: [stdout, stderr], timeout: 1)
        #expect(result.exitCode == 0)
        #expect(result.stdout == "ready")
        #expect(result.stderr == "ok")
    }

    @Test("A timed-out hook cannot leave a TERM-ignoring child in its group")
    func survivingChild() async throws {
        let result = try await PostExportHookRunner().run(
            command: "(trap '' TERM; exec sleep 30) & echo $!; wait; echo done", environment: [:], timeoutSeconds: 5)
        #expect(result.exitCode != 0)
        let child = try #require(Int32(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        // An orphan may briefly remain a zombie until the system reaps it.
        let deadline = ContinuousClock.now + .seconds(3)
        while kill(child, 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(kill(child, 0) == -1 && errno == ESRCH)
    }
}

extension PostExportHookRunnerTests {
    @Test("Only incomplete UTF-8 scalars may be discarded at a drain cutoff")
    func partialUTF8() {
        for scalar in ["é", "ࠀ", "€", "𐀀", "😀"] {
            let bytes = Array(scalar.utf8)
            for n in 1..<bytes.count {
                let data = Data("abc".utf8) + bytes.prefix(n)
                #expect(PostExportHookRunner.decode(data, cutOff: true) == "abc")
                #expect(PostExportHookRunner.decode(data, cutOff: false).isEmpty)
            }
        }
        for invalid: [UInt8] in [[0xff], [0xc2, 0x41], [0xed, 0xa0], [0xff, 0xc2], [0xe0, 0x80], [0xf4, 0x90]] {
            #expect(PostExportHookRunner.decode(Data("abc".utf8) + invalid, cutOff: true).isEmpty)
        }
    }
}
