import AppKit
import SedaCore
import SwiftUI
import UserNotifications

/// Shows the user that Seda is recording: a notification banner on start and a floating panel while recording.
@MainActor
public protocol RecordingIndicatorPresenting {
    func recordingDidStart(appState: AppState, title: String)
    /// The calendar event's end time passed while still recording: suggest stopping.
    func meetingDidReachScheduledEnd(appState: AppState, title: String, endedAt: Date)
    func recordingDidStop()
}

/// Real presenter: posts a "Recording started" notification and keeps a floating pill on screen.
@MainActor
public final class RecordingIndicatorController: RecordingIndicatorPresenting {
    private var panel: NSPanel?
    private var expandedFrame: NSRect?
    private let postsNotifications: Bool
    private let defaults: UserDefaults
    private(set) var mover = PanelDragMover()

    /// Where the user last dropped the pill: its top-right corner, in screen coordinates.
    static let savedAnchorKey = "RecordingPanelTopRight"

    public init(
        postsNotifications: Bool = SedaNotifications.isRunningInsideAppBundle, defaults: UserDefaults = .standard
    ) {
        self.postsNotifications = postsNotifications
        self.defaults = defaults
    }

    private func dock(_ panel: NSPanel, visible: NSRect) {
        let left = defaults.bool(forKey: "RecordingDockLeft")
        mover.dockLeft = left
        let top = defaults.object(forKey: "RecordingDockTop") as? Double ?? panel.frame.maxY
        let x = left ? visible.minX : visible.maxX - panel.frame.width
        let y = min(max(top - panel.frame.height, visible.minY), visible.maxY - panel.frame.height)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func toggleDock(_ state: AppState, panel: NSPanel) {
        let previous = expandedFrame
        expandedFrame = previous == nil ? panel.frame : nil
        installControls(in: panel, state: state, compact: previous == nil, anchor: previous ?? panel.frame)
        if previous == nil, let screen = panel.screen { dock(panel, visible: screen.visibleFrame) }
    }

    /// Size the window before attaching the new SwiftUI tree. Otherwise the
    /// controls first appear centered in the previous layout's bounds.
    private func installControls(in panel: NSPanel, state: AppState, compact: Bool, anchor: NSRect) {
        let view = RecordingPanelView(appState: state, mover: mover, compact: compact)
        let hosting = FirstClickHostingView(rootView: view)
        // Report size only. SwiftUI min/max constraints can push the panel offscreen.
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        panel.contentView = nil
        panel.setFrame(Self.refitFrame(old: anchor, newSize: size, visible: panel.screen?.visibleFrame), display: false)
        panel.contentView = hosting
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

    static func recordingIsCurrent(_ appState: AppState) -> @MainActor @Sendable () -> Bool {
        // Permission can arrive after another meeting has already started.
        let id = appState.activeMeetingRecord?.id
        return { [weak appState] in
            guard let id, let appState, appState.isRecording else { return false }
            return appState.activeMeetingRecord?.id == id
        }
    }

    public func recordingDidStart(appState: AppState, title: String) {
        if postsNotifications {
            SedaNotifications.post(
                identifier: "seda-recording-started",
                title: "Recording started",
                body: title,
                stillRelevant: Self.recordingIsCurrent(appState)
            )
        }
        showPanel(appState: appState)
    }

    public func meetingDidReachScheduledEnd(appState: AppState, title: String, endedAt: Date) {
        if postsNotifications {
            SedaNotifications.onStopRecordingRequested = { [weak appState] recordingId in
                appState?.stopRecording(ifRecordingId: recordingId)
            }
            SedaNotifications.post(
                identifier: "seda-meeting-over",
                title: "Meeting is over",
                body: Self.meetingOverBody(title: title, endedAt: endedAt),
                categoryIdentifier: SedaNotifications.meetingOverCategory,
                recordingId: appState.activeMeetingRecord?.id.uuidString,
                stillRelevant: Self.recordingIsCurrent(appState)
            )
        }
        refitPanel()
        // SwiftUI may apply the "Meeting over" state a turn later; measure again then.
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.refitPanel()
        }
    }

    static func meetingOverBody(title: String, endedAt: Date) -> String {
        let time = endedAt.formatted(date: .omitted, time: .shortened)
        return "\(title) was scheduled to end at \(time). Still recording; stop now?"
    }

    /// The pill grows when it shows "Meeting over"; keep its top-right corner where it was.
    func refitPanel() {
        guard let panel, let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        panel.setFrame(
            Self.refitFrame(old: panel.frame, newSize: size, visible: panel.screen?.visibleFrame), display: true)
    }

    /// Keeps the top-right corner fixed, then pulls the frame back inside the visible screen.
    static func refitFrame(old: NSRect, newSize: NSSize, visible: NSRect?) -> NSRect {
        var frame = NSRect(
            x: old.maxX - newSize.width, y: old.maxY - newSize.height, width: newSize.width, height: newSize.height)
        if let visible {
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        }
        return frame
    }

    var panelFrame: NSRect {
        panel?.frame ?? .zero
    }

    public func recordingDidStop() {
        mover.panel = nil
        panel?.orderOut(nil)
        panel?.contentView = nil  // release the hosting view, which holds AppState
    }

    private func showPanel(appState: AppState) {
        let panel = self.panel ?? Self.makePanel()
        self.panel = panel

        expandedFrame = nil
        // A gesture may finish after the panel is reused for another recording.
        mover.panel = nil
        mover = PanelDragMover()
        mover.panel = panel
        mover.onClick = { [weak self, weak appState, weak mover] in
            guard let panel = mover?.panel, let appState else { return }
            self?.toggleDock(appState, panel: panel)
        }
        mover.onDragEnded = { [weak self, weak mover] frame in
            guard let self, let panel = mover?.panel else { return }
            if expandedFrame == nil {
                saveAnchor(of: frame)
            } else if let screen = panel.screen {
                defaults.set(frame.midX < screen.visibleFrame.midX, forKey: "RecordingDockLeft")
                defaults.set(Double(frame.maxY), forKey: "RecordingDockTop")
                dock(panel, visible: screen.visibleFrame)
            }
        }
        installControls(in: panel, state: appState, compact: false, anchor: panel.frame)
        let size = panel.frame.size
        panel.setFrameOrigin(
            Self.restoredOrigin(for: size, savedTopRight: savedAnchor, screens: NSScreen.screens.map(\.visibleFrame))
                ?? Self.defaultOrigin(for: size, on: NSScreen.main))
        panel.orderFrontRegardless()
    }

    var savedAnchor: NSPoint? {
        guard let xy = defaults.array(forKey: Self.savedAnchorKey) as? [Double], xy.count == 2 else { return nil }
        return NSPoint(x: xy[0], y: xy[1])
    }

    private func saveAnchor(of frame: NSRect) {
        defaults.set([Double(frame.maxX), Double(frame.maxY)], forKey: Self.savedAnchorKey)
    }

    /// The saved top-right corner, pulled inside the screen that holds it; `nil` when no screen does
    /// (the display it was on is unplugged), so the pill falls back to the default corner.
    static func restoredOrigin(for size: NSSize, savedTopRight: NSPoint?, screens: [NSRect]) -> NSPoint? {
        guard let anchor = savedTopRight else { return nil }
        // A drop flush against an edge puts the corner on the frame's max edge, which `contains` excludes.
        guard let visible = screens.first(where: { $0.insetBy(dx: -1, dy: -1).contains(anchor) }) else { return nil }
        let old = NSRect(x: anchor.x - size.width, y: anchor.y - size.height, width: size.width, height: size.height)
        return refitFrame(old: old, newSize: size, visible: visible).origin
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
        panel.canHide = false  // Cmd-H on the Inspector must not hide the pill mid-recording
        panel.worksWhenModal = true  // Stop stays clickable while a folder picker is open
        // No `isMovableByWindowBackground`: the SwiftUI hosting view never lets it drag. `PanelDragMover` moves it.
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.title = ""
        return panel
    }
}

/// Moves the floating panel with the mouse while the pill is dragged.
/// Uses screen coordinates (`NSEvent.mouseLocation`): view-local ones shift as the window moves under them.
@MainActor
@Observable
final class PanelDragMover {
    var dockLeft = false
    weak var panel: NSPanel?
    var onClick: (() -> Void)?
    var onDragEnded: ((NSRect) -> Void)?
    private var start: (mouse: NSPoint, origin: NSPoint)?

    func drag(to mouse: NSPoint) {
        guard let panel else { return }
        guard let start else {
            self.start = (mouse, panel.frame.origin)
            return
        }
        panel.setFrameOrigin(
            NSPoint(x: start.origin.x + mouse.x - start.mouse.x, y: start.origin.y + mouse.y - start.mouse.y))
    }

    func endDrag() {
        guard start != nil else { return }
        start = nil
        if let panel { onDragEnded?(panel.frame) }
    }
}

/// Used by tests and any `AppState` built without a presenter.
public struct NoopRecordingIndicator: RecordingIndicatorPresenting {
    public init() {}
    public func recordingDidStart(appState: AppState, title: String) {}
    public func meetingDidReachScheduledEnd(appState: AppState, title: String, endedAt: Date) {}
    public func recordingDidStop() {}
}

/// The command's stdout may contain diagnostic text or private paths. Never display it.
struct AutomationBanner {
    let title: String
    let body: String
    let threadURL: URL?

    init(meetingTitle: String, result: MeetingAutomationResult) {
        title = "Sent to \(result.target.displayName)"
        body = meetingTitle
        threadURL = result.target == .t3Code ? Self.destination(result.output) : nil
    }

    static func destination(_ output: String) -> URL? {
        let line = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: line, encodingInvalidCharacters: false),
            let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
            url.scheme == "https"
                || (url.scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host))
        else { return nil }
        return url
    }
}

protocol NotificationDelivery: AnyObject {
    var delegate: (any UNUserNotificationCenterDelegate)? { get set }
    func setNotificationCategories(_ categories: Set<UNNotificationCategory>)
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    func add(_ request: UNNotificationRequest) async throws
}

protocol BannerCenter: NotificationDelivery, Sendable {
    func authorizationStatus() async -> AccessStatus
}

protocol NotificationPreferences {
    var authorizationStatus: UNAuthorizationStatus { get }
    var alertSetting: UNNotificationSetting { get }
    var alertStyle: UNAlertStyle { get }
}

extension UNNotificationSettings: NotificationPreferences {}

extension NotificationPreferences {
    var accessStatus: AccessStatus {
        .notifications(authorizationStatus, showsAlerts: alertSetting != .disabled && alertStyle != .none)
    }
}

protocol NotificationService: NotificationDelivery {
    associatedtype Preferences: NotificationPreferences
    func notificationSettings() async -> Preferences
}

protocol NotificationProvider {
    associatedtype Service: NotificationService
    static func current() -> Service
}

extension UNUserNotificationCenter: NotificationService, NotificationProvider {}

// Older SDKs do not declare UNUserNotificationCenter Sendable. Resolve the
// system singleton at each call so only this stateless adapter crosses tasks.
final class SystemBannerCenter<Provider: NotificationProvider>: BannerCenter {
    var delegate: (any UNUserNotificationCenterDelegate)? {
        get { Provider.current().delegate }
        set { Provider.current().delegate = newValue }
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        Provider.current().setNotificationCategories(categories)
    }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        try await Provider.current().requestAuthorization(options: options)
    }

    func add(_ request: UNNotificationRequest) async throws {
        try await Provider.current().add(request)
    }

    func authorizationStatus() async -> AccessStatus {
        await Provider.current().notificationSettings().accessStatus
    }
}

/// Local notification helpers. `UNUserNotificationCenter` crashes outside an `.app` bundle, so every call is gated.
public enum SedaNotifications {
    public static var isRunningInsideAppBundle: Bool {
        isAppBundle(Bundle.main)
    }

    static func isAppBundle(_ bundle: Bundle) -> Bool {
        bundle.bundleURL.pathExtension == "app" && bundle.bundleIdentifier != nil
    }

    static var center: (any BannerCenter)? {
        center(for: .main, provider: UNUserNotificationCenter.self)
    }

    static func center<Provider: NotificationProvider>(
        for bundle: Bundle, provider: Provider.Type
    ) -> (any BannerCenter)? {
        guard isAppBundle(bundle) else { return nil }
        return SystemBannerCenter<Provider>()
    }

    /// Lets banners show while Seda itself is frontmost (Inspector or popover open).
    private static let foregroundDelegate = ForegroundBannerDelegate()

    public static let meetingOverCategory = "seda-meeting-over"
    public static let stopRecordingAction = "seda-stop-recording"
    /// "Meeting starting": Start recording / Don't record.
    public static let meetingStartCategory = "seda-meeting-start"
    /// "Call detected" with no calendar event: Start recording / Don't record.
    public static let adHocCallCategory = "seda-adhoc-call"
    public static let startRecordingAction = "seda-start-recording"
    public static let skipRecordingAction = "seda-skip-recording"

    static let recordingIdKey = "recordingId"
    static let eventIdKey = "eventId"
    static let threadURLKey = "threadURL"

    /// Called with the banner's recording id when the user clicks "Stop recording" on the meeting-over banner.
    @MainActor public static var onStopRecordingRequested: (@MainActor (String) -> Void)?
    @MainActor static var currentAdHocPromptID: (@MainActor () -> String?)?
    /// Called when the user answers a "Meeting starting" or "Call detected" banner.
    @MainActor public static var onRecordingPromptAnswered: (@MainActor (RecordingPromptAnswer) -> Void)?

    @MainActor
    static func handleResponse(
        actionIdentifier: String,
        categoryIdentifier: String = "",
        recordingId: String?,
        eventId: String? = nil,
        threadURL: String? = nil,
        open: (URL) -> Bool = NSWorkspace.shared.open
    ) {
        if actionIdentifier == UNNotificationDefaultActionIdentifier,
            let threadURL, let url = AutomationBanner.destination(threadURL)
        {
            _ = open(url)
            return
        }
        if actionIdentifier == stopRecordingAction, let recordingId {
            onStopRecordingRequested?(recordingId)
            return
        }
        if categoryIdentifier == adHocCallCategory {
            guard let eventId, eventId == currentAdHocPromptID?() else { return }
        }
        if let answer = RecordingPromptAnswer(
            actionIdentifier: actionIdentifier, categoryIdentifier: categoryIdentifier, eventId: eventId)
        {
            onRecordingPromptAnswered?(answer)
        }
    }

    @MainActor
    public static func configure() {
        configure(center)
    }

    @MainActor
    static func configure(_ center: (any BannerCenter)?) {
        guard let center else { return }
        center.delegate = foregroundDelegate
        // This call replaces the whole set, so include every category.
        center.setNotificationCategories(categories())
    }

    static func categories() -> Set<UNNotificationCategory> {
        let stop = UNNotificationAction(identifier: stopRecordingAction, title: "Stop recording", options: [])
        let start = UNNotificationAction(identifier: startRecordingAction, title: "Start recording", options: [])
        let skip = UNNotificationAction(identifier: skipRecordingAction, title: "Don't record", options: [])
        return [
            UNNotificationCategory(identifier: meetingOverCategory, actions: [stop], intentIdentifiers: []),
            UNNotificationCategory(identifier: meetingStartCategory, actions: [start, skip], intentIdentifiers: []),
            UNNotificationCategory(identifier: adHocCallCategory, actions: [start, skip], intentIdentifiers: []),
        ]
    }

    /// Share one prompt between Settings and any simultaneous notification posts.
    @MainActor private static var pendingRequest: Task<Bool, Never>?

    @MainActor
    @discardableResult
    public static func requestAuthorization() async -> Bool {
        await requestAuthorization(using: center)
    }

    @MainActor
    static func requestAuthorization(using center: (any BannerCenter)?) async -> Bool {
        guard let center else { return false }
        return await authorize(
            status: { await center.authorizationStatus() },
            prompt: { try await center.requestAuthorization(options: [.alert, .sound]) })
    }

    @MainActor
    static func authorize(
        status: @escaping @Sendable () async -> AccessStatus,
        prompt: @escaping @Sendable () async throws -> Bool
    ) async -> Bool {
        if let pendingRequest { return await pendingRequest.value }
        let request = Task.detached {
            switch await status() {
            case .unrequested: return (try? await prompt()) == true
            case .allowed, .quiet: return true
            default: return false
            }
        }
        pendingRequest = request
        defer { pendingRequest = nil }
        return await request.value
    }

    /// `stillRelevant` is checked after any permission prompt, so a late "Allow" never posts a stale banner.
    public static func post(
        identifier: String,
        title: String,
        body: String,
        categoryIdentifier: String? = nil,
        recordingId: String? = nil,
        eventId: String? = nil,
        threadURL: URL? = nil,
        stillRelevant: (@MainActor @Sendable () -> Bool)? = nil
    ) {
        post(
            requestBuilder(
                identifier: identifier, title: title, body: body, categoryIdentifier: categoryIdentifier,
                recordingId: recordingId, eventId: eventId, threadURL: threadURL, stillRelevant: stillRelevant))
    }

    static func requestBuilder(
        identifier: String, title: String, body: String, categoryIdentifier: String? = nil,
        recordingId: String? = nil, eventId: String? = nil, threadURL: URL? = nil,
        stillRelevant: (@MainActor @Sendable () -> Bool)? = nil
    ) -> RequestBuilder {
        { authorized in
            await makeRequest(
                identifier: identifier, title: title, body: body, categoryIdentifier: categoryIdentifier,
                recordingId: recordingId, eventId: eventId, threadURL: threadURL,
                authorized: authorized, stillRelevant: stillRelevant)
        }
    }

    typealias RequestBuilder = @Sendable (Bool) async -> UNNotificationRequest?

    @discardableResult
    static func post(_ build: @escaping RequestBuilder, using center: (any BannerCenter)? = center) -> Task<
        Void, Never
    >? {
        guard let center else { return nil }
        return Task.detached {
            await deliver(
                build, authorize: { await requestAuthorization(using: center) },
                add: { request in try await center.add(request) })
        }
    }

    static func deliver(
        _ build: RequestBuilder, authorize: () async -> Bool, add: (UNNotificationRequest) async throws -> Void
    ) async {
        guard let request = await build(await authorize()) else { return }
        try? await add(request)
    }

    static func makeRequest(
        identifier: String, title: String, body: String, categoryIdentifier: String? = nil,
        recordingId: String? = nil, eventId: String? = nil, threadURL: URL? = nil,
        authorized: Bool, stillRelevant: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> UNNotificationRequest? {
        guard authorized else { return nil }
        if let stillRelevant, !(await stillRelevant()) { return nil }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let categoryIdentifier {
            content.categoryIdentifier = categoryIdentifier
        }
        var userInfo: [String: String] = [:]
        if let recordingId { userInfo[SedaNotifications.recordingIdKey] = recordingId }
        if let eventId { userInfo[SedaNotifications.eventIdKey] = eventId }
        if let threadURL { userInfo[threadURLKey] = threadURL.absoluteString }
        if !userInfo.isEmpty { content.userInfo = userInfo }
        return UNNotificationRequest(
            identifier: "\(identifier)-\(UUID().uuidString)", content: content, trigger: nil)
    }
}

/// The user's answer to a "Meeting starting" or "Call detected" banner.
public enum RecordingPromptAnswer: Sendable, Equatable {
    case startScheduled(eventId: String)
    case skipScheduled(eventId: String)
    case startAdHoc
    case skipAdHoc

    /// `nil` for any other banner or action (a plain click on the banner body, a dismiss).
    init?(actionIdentifier: String, categoryIdentifier: String, eventId: String?) {
        let start: Bool
        switch actionIdentifier {
        case SedaNotifications.startRecordingAction: start = true
        case SedaNotifications.skipRecordingAction: start = false
        default: return nil
        }
        switch categoryIdentifier {
        case SedaNotifications.meetingStartCategory:
            guard let eventId else { return nil }
            self = start ? .startScheduled(eventId: eventId) : .skipScheduled(eventId: eventId)
        case SedaNotifications.adHocCallCategory:
            self = start ? .startAdHoc : .skipAdHoc
        default:
            return nil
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

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let answer = BannerResponse(action: response.actionIdentifier, content: response.notification.request.content)
        await answer.route()
    }
}

// Copy only Sendable values before leaving the notification delegate.
struct BannerResponse: Sendable {
    let action: String
    let category: String
    let recordingId: String?
    let eventId: String?
    let threadURL: String?

    init(action: String, content: UNNotificationContent) {
        self.action = action
        category = content.categoryIdentifier
        recordingId = content.userInfo[SedaNotifications.recordingIdKey] as? String
        eventId = content.userInfo[SedaNotifications.eventIdKey] as? String
        threadURL = content.userInfo[SedaNotifications.threadURLKey] as? String
    }

    @MainActor func route() {
        SedaNotifications.handleResponse(
            actionIdentifier: action, categoryIdentifier: category, recordingId: recordingId,
            eventId: eventId, threadURL: threadURL)
    }
}
