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
    private let shell: URL

    public init() { self.init(shell: URL(fileURLWithPath: "/bin/zsh")) }

    init(shell: URL) { self.shell = shell }

    // A blocking pipe read must not occupy a Swift cooperative executor thread.
    private static func drain(_ pipe: Pipe) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: String(data: data, encoding: .utf8) ?? "")
            }
        }
    }

    public func run(
        command: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval = 30
    ) async throws -> HookExecutionResult {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return HookExecutionResult(exitCode: 0, stdout: "", stderr: "")
        }

        let process = Process()
        process.executableURL = shell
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

        try process.run()
        // Either pipe can fill before the child exits. Start both readers immediately.
        async let stdout = Self.drain(outPipe)
        async let stderr = Self.drain(errPipe)
        let timeoutTask = Task.detached {
            do {
                try await Task.sleep(for: .seconds(max(1, timeoutSeconds)))
            } catch { return }
            if process.isRunning { process.terminate() }
        }
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                process.waitUntilExit()
                finished.resume()
            }
        }
        timeoutTask.cancel()
        return await HookExecutionResult(exitCode: process.terminationStatus, stdout: stdout, stderr: stderr)
    }
}
