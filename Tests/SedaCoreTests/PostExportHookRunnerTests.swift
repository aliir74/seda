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
