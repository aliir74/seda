import AppKit
import SedaCore
import SwiftUI

/// A system banner can time out. Keep the question on every Space without taking focus.
@MainActor
final class MeetingReminder {
    private(set) var panel: NSPanel?

    func show(_ event: CalendarEventContext, in state: AppState, expired: Bool = false) {
        dismiss()
        let view = MeetingReminderView(
            title: event.title,
            expired: expired,
            record: { [weak state] in state?.acceptScheduledPrompt(eventId: event.eventId) },
            dismiss: { [weak state, weak self] in
                if expired { self?.dismiss() }
                else { state?.declineScheduledPrompt(eventId: event.eventId) }
            }
        )
        let host = ReminderHost(rootView: view)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - panel.frame.width - 16, y: frame.maxY - 16))
        }
        self.panel = panel
        if SedaNotifications.isRunningInsideAppBundle { panel.orderFrontRegardless() }
    }

    func dismiss() {
        panel?.orderOut(nil)
        panel = nil
    }
}

private final class ReminderHost: NSHostingView<MeetingReminderView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
