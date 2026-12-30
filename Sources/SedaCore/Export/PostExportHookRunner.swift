import Darwin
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

    // Process normally creates a separate group on macOS. Never signal Seda's own group.
    static func signalTarget(pid: pid_t, group: pid_t, ownGroup: pid_t, running: Bool) -> pid_t? {
        guard running, pid > 1, group > 0 else { return nil }
        if group == pid, group != ownGroup { return -pid }
        return pid
    }

    static func streamEnded(count: Int, error: Int32) -> Bool {
        count == 0 || (count < 0 && error != EINTR)
    }

    private static func signalHook(_ process: Process, signal: Int32) {
        let pid = process.processIdentifier
        if let target = signalTarget(pid: pid, group: getpgid(pid), ownGroup: getpgrp(), running: process.isRunning) {
            kill(target, signal)
        }
    }

    // Read both streams on one utility worker. Polling bounds the wait even when a
    // descendant inherits the write ends or closes both streams before exiting.
    private static func collect(_ process: Process, pipes: [Pipe], timeout: TimeInterval) -> HookExecutionResult {
        var descriptors = pipes.map {
            pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        }
        defer { for pipe in pipes { try? pipe.fileHandleForReading.close() } }
        var output = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 65536)
        let deadline = ContinuousClock.now + .seconds(timeout.isFinite ? min(max(1, timeout), 1e12) : 30)
        var timeoutSignal: Int32?
        var escalation: ContinuousClock.Instant?
        var drainUntil: ContinuousClock.Instant?
        while true {
            let now = ContinuousClock.now
            if !process.isRunning {
                if descriptors.allSatisfy({ $0.fd < 0 }) { break }
                if drainUntil == nil { drainUntil = now + .milliseconds(200) }
            } else if let escalation, now >= escalation, drainUntil == nil {
                timeoutSignal = SIGKILL
                signalHook(process, signal: SIGKILL)
                drainUntil = now + .milliseconds(200)
            } else if escalation == nil, now >= deadline {
                timeoutSignal = SIGTERM
                signalHook(process, signal: SIGTERM)
                escalation = now + .milliseconds(250)
            }
            if let drainUntil, now >= drainUntil { break }
            guard poll(&descriptors, 2, 25) > 0 else { continue }
            for i in descriptors.indices where descriptors[i].revents != 0 {
                let count = read(descriptors[i].fd, &buffer, buffer.count)
                if count > 0 {
                    output[i].append(buffer, count: count)
                } else if streamEnded(count: count, error: errno) {
                    descriptors[i].fd = -1
                }
            }
        }
        return HookExecutionResult(
            exitCode: timeoutSignal ?? process.terminationStatus,
            stdout: String(data: output[0], encoding: .utf8) ?? "",
            stderr: String(data: output[1], encoding: .utf8) ?? "")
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
        return await withCheckedContinuation { finished in
            DispatchQueue.global(qos: .utility).async {
                finished.resume(returning: Self.collect(process, pipes: [outPipe, errPipe], timeout: timeoutSeconds))
            }
        }
    }
}
