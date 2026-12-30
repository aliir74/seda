import CoreAudio
import Foundation
import Testing

@testable import SedaCore

@Suite("Core Audio process properties")
struct CallAudioPropertyTests {
    let monitor = CallAudioMonitor(ignoredPID: 103)
    let system = AudioObjectID(kAudioObjectSystemObject)
    let width = UInt32(MemoryLayout<AudioObjectID>.stride)

    @Test("Stop at the returned process count when a process exits between reads")
    func shrinkingList() {
        var queried: [AudioObjectID] = []
        let calls = monitor.activeCallProcesses(
            sizeOf: { id, property, size in
                #expect(id == system)
                #expect(property.mSelector == kAudioHardwarePropertyProcessObjectList)
                size = 8 * width
                return noErr
            },
            read: { id, property, size, output in
                #expect(property.mScope == kAudioObjectPropertyScopeGlobal)
                #expect(property.mElement == kAudioObjectPropertyElementMain)
                switch property.mSelector {
                case kAudioHardwarePropertyProcessObjectList:
                    #expect(id == system)
                    #expect(size == 8 * width)
                    size = 7 * width
                    for index in 0..<7 {
                        output.assumingMemoryBound(to: AudioObjectID.self)[index] = AudioObjectID(index + 10)
                    }
                case kAudioProcessPropertyIsRunningInput:
                    queried.append(id)
                    #expect(size == MemoryLayout<UInt32>.size)
                    if id == 10 { return kAudioHardwareBadObjectError }
                    output.assumingMemoryBound(to: UInt32.self).pointee = id == 11 ? 0 : 1
                case kAudioProcessPropertyPID:
                    #expect(size == MemoryLayout<pid_t>.size)
                    if id == 12 { return kAudioHardwareBadObjectError }
                    output.assumingMemoryBound(to: pid_t.self).pointee = pid_t(id + 90)
                case kAudioProcessPropertyBundleID:
                    #expect(size == MemoryLayout<Unmanaged<CFString>?>.size)
                    if id == 14 { return kAudioHardwareBadObjectError }
                    if id == 15 { return noErr }
                    output.assumingMemoryBound(to: Unmanaged<CFString>?.self).pointee = .passRetained(
                        "us.zoom.xos" as CFString)
                default:
                    Issue.record("Unexpected process property")
                    return kAudioHardwareUnknownPropertyError
                }
                return noErr
            })
        #expect(queried == Array(10...16))
        #expect(calls == [ActiveCallProcess(pid: 106, bundleId: "us.zoom.xos")])
    }

    @Test("Invalid or unavailable process lists never trigger process queries")
    func invalidLists() {
        for (status, bytes) in [(kAudioHardwareBadObjectError, width), (noErr, 0), (noErr, width + 1)] {
            let calls = monitor.activeCallProcesses(
                sizeOf: { _, _, size in
                    size = bytes
                    return status
                },
                read: { _, _, _, _ in
                    Issue.record("Unexpected read")
                    return noErr
                })
            #expect(calls.isEmpty)
        }
        for (status, bytes) in [
            (kAudioHardwareBadObjectError, width), (noErr, width + 1), (noErr, width * 2), (noErr, 0),
        ] {
            let calls = monitor.activeCallProcesses(
                sizeOf: { _, _, size in
                    size = width
                    return noErr
                },
                read: { id, _, size, _ in
                    #expect(id == system)
                    size = bytes
                    return status
                })
            #expect(calls.isEmpty)
        }
    }
}
