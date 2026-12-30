import CoreAudio
import Foundation

public struct ActiveCallProcess: Sendable, Equatable {
    public let pid: pid_t
    public let bundleId: String

    public init(pid: pid_t, bundleId: String) {
        self.pid = pid
        self.bundleId = bundleId
    }
}

public protocol CallAudioMonitoring: Sendable {
    func activeCallProcesses() -> [ActiveCallProcess]
}

/// Queries macOS 14+ Core Audio per-process properties (`kAudioHardwarePropertyProcessObjectList` +
/// `kAudioProcessPropertyIsRunningInput`) so Seda's own recording never triggers or deadlocks auto-stop.
public struct CallAudioMonitor: CallAudioMonitoring {
    public static let defaultBundlePrefixes: [String] = [
        "com.ardia.browser",
        "com.google.Chrome",
        "company.thebrowser.Browser",
        "com.apple.Safari",
        "us.zoom.xos",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "com.microsoft.teams",
    ]

    public let targetBundlePrefixes: [String]
    public let ignoredPID: pid_t

    public init(
        targetBundlePrefixes: [String] = Self.defaultBundlePrefixes,
        ignoredPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) {
        self.targetBundlePrefixes = targetBundlePrefixes
        self.ignoredPID = ignoredPID
    }

    public func activeCallProcesses() -> [ActiveCallProcess] {
        activeCallProcesses(
            sizeOf: { AudioObjectGetPropertyDataSize($0, &$1, 0, nil, &$2) },
            read: { AudioObjectGetPropertyData($0, &$1, 0, nil, &$2, $3) })
    }

    typealias PropertyReader = (AudioObjectID, inout AudioObjectPropertyAddress, inout UInt32, UnsafeMutableRawPointer)
        -> OSStatus

    func activeCallProcesses(
        sizeOf: (AudioObjectID, inout AudioObjectPropertyAddress, inout UInt32) -> OSStatus,
        read: PropertyReader
    ) -> [ActiveCallProcess] {
        var address = property(kAudioHardwarePropertyProcessObjectList)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard sizeOf(system, &address, &size) == noErr, size > 0, size.isMultiple(of: stride) else { return [] }
        let capacity = size
        var objects = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(size / stride))
        guard read(system, &address, &size, &objects) == noErr, size <= capacity, size.isMultiple(of: stride) else {
            return []
        }
        // Processes may exit between the size query and the read. Only inspect returned IDs.
        objects.removeSubrange(Int(size / stride)...)
        return activeCallProcesses(
            in: objects, running: { isRunningInput(processObject: $0, read: read) },
            pidFor: { readPID(processObject: $0, read: read) },
            bundleFor: { readBundleID(processObject: $0, read: read) })
    }

    func activeCallProcesses(
        in processObjects: [AudioObjectID], running: (AudioObjectID) -> Bool,
        pidFor: (AudioObjectID) -> pid_t?, bundleFor: (AudioObjectID) -> String?
    ) -> [ActiveCallProcess] {
        var active: [ActiveCallProcess] = []

        for obj in processObjects {
            guard running(obj) else { continue }
            guard let pid = pidFor(obj), pid != ignoredPID else { continue }
            guard let bundleId = bundleFor(obj), !bundleId.isEmpty else { continue }

            if matchesTargetBundle(bundleId) {
                active.append(ActiveCallProcess(pid: pid, bundleId: bundleId))
            }
        }
        return active
    }

    public func matchesTargetBundle(_ bundleId: String) -> Bool {
        let lowered = bundleId.lowercased()
        return targetBundlePrefixes.contains { prefix in
            let p = prefix.lowercased()
            return lowered == p || lowered.hasPrefix(p + ".")
        }
    }

    private func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private func isRunningInput(processObject: AudioObjectID, read: PropertyReader) -> Bool {
        var address = property(kAudioProcessPropertyIsRunningInput)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = read(processObject, &address, &size, &running)
        return status == noErr && running != 0
    }

    private func readPID(processObject: AudioObjectID, read: PropertyReader) -> pid_t? {
        var address = property(kAudioProcessPropertyPID)
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        let status = read(processObject, &address, &size, &pid)
        return status == noErr ? pid : nil
    }

    private func readBundleID(processObject: AudioObjectID, read: PropertyReader) -> String? {
        var address = property(kAudioProcessPropertyBundleID)
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = read(processObject, &address, &size, &cfStr)
        guard status == noErr, let cfStr else { return nil }
        return cfStr.takeRetainedValue() as String
    }
}
