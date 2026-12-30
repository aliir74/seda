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

    private static func signalHook(_ process: Process, signal: Int32) -> pid_t? {
        let pid = process.processIdentifier
        let target = signalTarget(pid: pid, group: getpgid(pid), ownGroup: getpgrp(), running: process.isRunning)
        if let target { kill(target, signal) }
        return target
    }

    // A timed-out shell can exit while a child ignores TERM. Only reuse the isolated
    // group target if the original leader's PID is still vacant.
    private static func finishGroup(_ target: pid_t) {
        if target < -1, getpgid(-target) == -1, errno == ESRCH, -target != getpgrp() {
            kill(target, SIGKILL)
        }
    }

    static func decode(_ data: Data, cutOff: Bool) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        guard cutOff else { return "" }
        // Only discard a suffix that can be completed to one valid UTF-8 scalar.
        for length in 1...min(3, data.count) {
            let suffix = data.suffix(length)
            let lead = suffix[suffix.startIndex]
            guard (0xC2...0xF4).contains(lead) else { continue }
            let width = lead < 0xE0 ? 2 : (lead < 0xF0 ? 3 : 4)
            guard length < width else { return "" }
            var scalar = Array(suffix)
            if scalar == [0xE0] { scalar.append(0xA0) }
            if scalar == [0xF0] { scalar.append(0x90) }
            scalar += Array(repeating: 0x80, count: width - scalar.count)
            guard String(bytes: scalar, encoding: .utf8)?.unicodeScalars.count == 1 else { return "" }
            return String(data: data.dropLast(length), encoding: .utf8) ?? ""
        }
        return ""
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
        var termTarget: pid_t?
        var timeoutSignal: Int32?
        var escalation: ContinuousClock.Instant?
        var drainUntil: ContinuousClock.Instant?
        while true {
            let now = ContinuousClock.now
            if !process.isRunning {
                if let escalation, let termTarget, termTarget < -1 {
                    if now >= escalation {
                        finishGroup(termTarget)
                        break
                    }
                } else if descriptors.allSatisfy({ $0.fd < 0 }) {
                    break
                }
                if drainUntil == nil { drainUntil = escalation ?? (now + .milliseconds(200)) }
            } else if let escalation, now >= escalation, drainUntil == nil {
                timeoutSignal = SIGKILL
                if signalHook(process, signal: SIGKILL) != nil { termTarget = nil }
                drainUntil = now + .milliseconds(200)
            } else if escalation == nil, now >= deadline {
                timeoutSignal = SIGTERM
                termTarget = signalHook(process, signal: SIGTERM)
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
            stdout: decode(output[0], cutOff: descriptors[0].fd >= 0),
            stderr: decode(output[1], cutOff: descriptors[1].fd >= 0))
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
