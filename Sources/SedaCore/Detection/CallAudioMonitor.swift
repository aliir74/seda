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
            in: fetchProcessObjectList(), running: isRunningInput, pidFor: readPID, bundleFor: readBundleID)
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

    private func fetchProcessObjectList() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
            size > 0
        else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &objects)
        guard status == noErr else { return [] }
        return objects
    }

    private func isRunningInput(processObject: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(processObject, &address, 0, nil, &size, &running)
        return status == noErr && running != 0
    }

    private func readPID(processObject: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(processObject, &address, 0, nil, &size, &pid)
        return status == noErr ? pid : nil
    }

    private func readBundleID(processObject: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(processObject, &address, 0, nil, &size, &cfStr)
        guard status == noErr, let cfStr else { return nil }
        return cfStr.takeRetainedValue() as String
    }
}
