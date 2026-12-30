import Foundation

public struct HookExecutionResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
}

public protocol PostExportHookRunning: Sendable {
    func run(command: String, environment: [String: String], timeoutSeconds: TimeInterval) async throws
        -> HookExecutionResult
}

public struct PostExportHookRunner: PostExportHookRunning {
    public init() {}

    public func run(
        command: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval = 30
    ) async throws -> HookExecutionResult {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return HookExecutionResult(exitCode: 0, stdout: "", stderr: "")
        }

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-lc", trimmed]

            var env = ProcessInfo.processInfo.environment
            for (k, v) in environment {
                env[k] = v
            }
            process.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let timeoutTask = Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(max(1, timeoutSeconds) * 1_000_000_000))
                if process.isRunning {
                    process.terminate()
                }
            }

            process.terminationHandler = { proc in
                timeoutTask.cancel()
                let stdoutData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let result = HookExecutionResult(
                    exitCode: proc.terminationStatus,
                    stdout: String(data: stdoutData, encoding: .utf8) ?? "",
                    stderr: String(data: stderrData, encoding: .utf8) ?? ""
                )
                continuation.resume(returning: result)
            }

            do {
                try process.run()
            } catch {
                timeoutTask.cancel()
                continuation.resume(throwing: error)
            }
        }
    }
}
