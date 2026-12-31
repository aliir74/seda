import AppKit
import SedaCore
import SwiftUI

/// A system banner can time out. Keep the question on every Space without taking focus.
@MainActor
final class MeetingReminder {
    private(set) var panel: NSPanel?
    private var currentID: UUID?
    private var accountID: String?

    func show(_ event: CalendarEventContext, in state: AppState, expired: Bool = false) {
        dismiss()
        // A delayed click must not act on a replacement panel, even for the same event.
        let id = UUID()
        currentID = id
        accountID = event.accountEmail.lowercased()
        let view = MeetingReminderView(
            title: event.title,
            expired: expired,
            record: { [weak state, weak self] in
                guard self?.currentID == id, !expired else { return }
                state?.acceptScheduledPrompt(eventId: event.eventId)
            },
            dismiss: { [weak state, weak self] in
                guard let self, currentID == id else { return }
                if expired { self.dismiss() } else { state?.declineScheduledPrompt(eventId: event.eventId) }
            }
        )
        let host = ReminderHost(rootView: view)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: host.fittingSize),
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
        Self.present(panel, bundled: SedaNotifications.isRunningInsideAppBundle)
    }

    static func present(_ panel: NSPanel, bundled: Bool) {
        if bundled { panel.orderFrontRegardless() }
    }

    // An expired reminder can outlive the scheduled prompt.
    func dismiss(forAccount id: String) {
        if accountID == id { dismiss() }
    }

    func dismiss() {
        accountID = nil
        currentID = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

private final class ReminderHost: NSHostingView<MeetingReminderView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
