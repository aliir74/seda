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
            command: "sleep 5",
            environment: [:],
            timeoutSeconds: 1
        )
        #expect(timedOut.exitCode != 0)
    }
}

extension PostExportHookRunnerTests {
    @Test("Large stderr and stdout cannot block each other while the hook is running")
    func largeHookOutput() async throws {
        let result = try await PostExportHookRunner().run(
            command: "printf '%524288s' err >&2; printf '%524288s' out; exit 7",
            environment: [:], timeoutSeconds: 3)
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
