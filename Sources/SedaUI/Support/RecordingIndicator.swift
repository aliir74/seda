import AppKit
import SwiftUI
import UserNotifications

/// Shows the user that Seda is recording: a notification banner on start and a floating panel while recording.
@MainActor
public protocol RecordingIndicatorPresenting {
    func recordingDidStart(appState: AppState, title: String)
    func recordingDidStop()
}

/// Real presenter: posts a "Recording started" notification and keeps a floating pill on screen.
@MainActor
public final class RecordingIndicatorController: RecordingIndicatorPresenting {
    private var panel: NSPanel?
    private let postsNotifications: Bool

    public init(postsNotifications: Bool = SedaNotifications.isRunningInsideAppBundle) {
        self.postsNotifications = postsNotifications
    }

    public var isPanelVisible: Bool {
        panel?.isVisible ?? false
    }

    var hasPanelContent: Bool {
        panel?.contentView != nil
    }

    /// Whether the view actually installed in the panel takes the first click (Stop works first try).
    var installedContentAcceptsFirstMouse: Bool {
        panel?.contentView?.acceptsFirstMouse(for: nil) ?? false
    }

    public func recordingDidStart(appState: AppState, title: String) {
        if postsNotifications {
            SedaNotifications.post(
                identifier: "seda-recording-started",
                title: "Recording started",
                body: title,
                stillRelevant: { [weak appState] in appState?.isRecording == true }
            )
        }
        showPanel(appState: appState)
    }

    public func recordingDidStop() {
        panel?.orderOut(nil)
        panel?.contentView = nil // release the hosting view, which holds AppState
    }

    private func showPanel(appState: AppState) {
        let panel = self.panel ?? Self.makePanel()
        self.panel = panel

        let hosting = FirstClickHostingView(rootView: RecordingPanelView(appState: appState))
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        panel.contentView = hosting
        panel.setContentSize(size)
        panel.setFrameOrigin(Self.defaultOrigin(for: size, on: NSScreen.main))
        panel.orderFrontRegardless()
    }

    /// Top-right corner of the visible frame, just under the menu bar.
    static func defaultOrigin(for size: NSSize, on screen: NSScreen?) -> NSPoint {
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 16
        return NSPoint(x: visible.maxX - size.width - margin, y: visible.maxY - size.height - margin)
    }

    static func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // `isFloatingPanel = true` resets `level` to `.floating`, so set it first.
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.canHide = false // Cmd-H on the Inspector must not hide the pill mid-recording
        panel.worksWhenModal = true // Stop stays clickable while a folder picker is open
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.title = ""
        return panel
    }
}

/// Used by tests and any `AppState` built without a presenter.
public struct NoopRecordingIndicator: RecordingIndicatorPresenting {
    public init() {}
    public func recordingDidStart(appState: AppState, title: String) {}
    public func recordingDidStop() {}
}

/// Local notification helpers. `UNUserNotificationCenter` crashes outside an `.app` bundle, so every call is gated.
public enum SedaNotifications {
    public static var isRunningInsideAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    /// Lets banners show while Seda itself is frontmost (Inspector or popover open).
    private static let foregroundDelegate = ForegroundBannerDelegate()

    @MainActor
    public static func requestAuthorization() {
        guard isRunningInsideAppBundle else { return }
        UNUserNotificationCenter.current().delegate = foregroundDelegate
        Task.detached {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        }
    }

    /// `stillRelevant` is checked after any permission prompt, so a late "Allow" never posts a stale banner.
    public static func post(
        identifier: String,
        title: String,
        body: String,
        stillRelevant: (@MainActor @Sendable () -> Bool)? = nil
    ) {
        guard isRunningInsideAppBundle else { return }
        Task.detached {
            // Ask first: a post sent while the permission prompt is still pending is dropped.
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
            if let stillRelevant, !(await stillRelevant()) { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(identifier: "\(identifier)-\(UUID().uuidString)", content: content, trigger: nil)
            try? await center.add(request)
        }
    }
}

/// Takes the first click even when another app is frontmost, so Stop works on the first try.
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class ForegroundBannerDelegate: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
