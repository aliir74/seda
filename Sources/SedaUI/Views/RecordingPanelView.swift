import SedaCore
import SwiftUI

/// Bind both recording surfaces to the session and pause state shown when drawn.
@MainActor
struct RecordingControls {
    private let state: AppState
    private let recordingID: UUID?
    private let paused: Bool

    init(_ state: AppState) {
        self.state = state
        recordingID = state.activeMeetingRecord?.id
        paused = state.isPaused
    }

    func pauseOrResume() {
        requestPauseChange()
    }

    @discardableResult
    func requestPauseChange() -> Task<Void, Never> {
        Task {
            guard let recordingID, state.activeMeetingRecord?.id == recordingID, state.isPaused == paused else {
                return
            }
            await state.togglePause()
        }
    }

    func stop() {
        guard let recordingID else { return }
        state.stopRecording(ifRecordingId: recordingID.uuidString)
    }
}

/// Compact always-on-top pill shown while Seda records: pulsing dot, title, timer, live levels, Stop.
public struct RecordingPanelView: View {
    @Bindable var appState: AppState
    /// `false` freezes the pulse so offscreen snapshots are deterministic.
    let animatesPulse: Bool
    /// Moves the floating panel while the user drags the pill; `nil` in snapshots and tests.
    let mover: PanelDragMover?

    let compact: Bool

    public init(appState: AppState, animatesPulse: Bool = true) {
        self.init(appState: appState, animatesPulse: animatesPulse, mover: nil)
    }

    init(appState: AppState, animatesPulse: Bool = true, mover: PanelDragMover?, compact: Bool = false) {
        self.appState = appState
        self.animatesPulse = animatesPulse
        self.mover = mover
        self.compact = compact
    }

    public var body: some View {
        let controls = RecordingControls(appState)
        let layout = compact ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
        let left = mover?.dockLeft == true
        let leading: CGFloat = compact ? (left ? 0 : 15) : 23
        let trailing: CGFloat = compact ? (left ? 15 : 0) : 23
        let outline = UnevenRoundedRectangle(
            topLeadingRadius: leading, bottomLeadingRadius: leading,
            bottomTrailingRadius: trailing, topTrailingRadius: trailing, style: .circular
        )
        layout {
            HStack(spacing: 10) {
                if appState.isPaused {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(SedaTheme.amberText)
                        .frame(width: 18, height: 18)
                } else {
                    RecordingDot(animatesPulse: animatesPulse)
                }
                if !compact {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(appState.isPaused ? "Paused" : (appState.activeMeetingTitle ?? "Recording"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(SedaTheme.textPrimary)
                            .lineLimit(1)
                            .frame(maxWidth: 150, alignment: .leading)
                        HStack(spacing: 5) {
                            timerText
                            if appState.scheduledEndPassed {
                                Text("Meeting over")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(SedaTheme.amberText)
                                    .lineLimit(1)
                            }
                        }
                    }

                    LevelMeter(
                        level: appState.isPaused ? 0 : appState.levelSnapshot.micRMS, color: SedaTheme.indigoText)
                    LevelMeter(
                        level: appState.isPaused ? 0 : appState.levelSnapshot.systemRMS, color: SedaTheme.mintText)
                }
            }
            .frame(width: compact ? 28 : nil, height: compact ? 26 : nil)
            .contentShape(Rectangle())
            .onTapGesture { mover?.onClick?() }
            .help(compact ? "Expand recording controls" : "Minimize to screen edge")

            Button(action: controls.pauseOrResume) {
                Image(systemName: appState.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 12, weight: .bold))
                    .frame(width: 24, height: 24)
                    .background(SedaTheme.trackFill, in: Circle())
            }
            .buttonStyle(.plain)
            .help(appState.isPaused ? "Resume recording" : "Pause recording")

            if !compact {
                Button(action: controls.stop) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(SedaTheme.onAccent)
                        .frame(width: 24, height: 24)
                        .background(SedaTheme.pink, in: Circle())
                }
                .buttonStyle(.plain)
                .help("Stop recording")
            }
        }
        .padding(.leading, compact ? 6 : 12)
        .padding(.trailing, compact ? 6 : 8)
        .padding(.vertical, 8)
        .background(
            outline
                .fill(SedaTheme.panelBackground)
        )
        .overlay(
            outline
                .strokeBorder(SedaTheme.pink.opacity(0.45), lineWidth: 1)
        )
        .fixedSize()
        .foregroundStyle(SedaTheme.textPrimary)
        // A drag moves the panel while a click still reaches each control.
        .contentShape(outline)
        .gesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .onChanged { _ in mover?.drag(to: NSEvent.mouseLocation) }
                .onEnded { _ in mover?.endDrag() }
        )
    }

    /// Wall clock from the moment capture started, so it never freezes if one audio input stalls.
    @ViewBuilder
    private var timerText: some View {
        if let started = appState.captureStartedAt {
            TimelineView(.periodic(from: started, by: 1)) { context in
                elapsedLabel((appState.pausedAt ?? context.date).timeIntervalSince(started) - appState.pausedDuration)
            }
        } else {
            elapsedLabel(appState.levelSnapshot.durationSeconds)
        }
    }

    private func elapsedLabel(_ seconds: TimeInterval) -> some View {
        Text(Self.formatElapsed(seconds))
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(SedaTheme.pinkText)
    }

    static func formatElapsed(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, sec)
        }
        return String(format: "%02d:%02d", m, sec)
    }
}

private struct RecordingDot: View {
    let animatesPulse: Bool
    @State private var pulse = false

    var body: some View {
        ZStack {
            Circle()
                .fill(SedaTheme.pink.opacity(0.35))
                .frame(width: 18, height: 18)
                .scaleEffect(pulse ? 1.0 : 0.55)
                .opacity(pulse ? 0 : 1)
                // Limit the repeating animation to the halo. The panel can
                // still be resizing from its previous layout on appearance.
                .animation(.easeOut(duration: 1.3).repeatForever(autoreverses: false), value: pulse)
                .onAppear { pulse = animatesPulse }
            Circle()
                .fill(SedaTheme.pink)
                .frame(width: 9, height: 9)
                .shadow(color: SedaTheme.pink.opacity(0.9), radius: 4)
        }
        .frame(width: 18, height: 18)
    }
}

/// Five-bar level meter; RMS around 0.2 fills it.
struct LevelMeter: View {
    let level: Float
    let color: Color

    private static let barCount = 5

    var body: some View {
        let lit = Self.litBars(for: level)
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<Self.barCount, id: \.self) { idx in
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(idx < lit ? color : SedaTheme.trackFill)
                    .frame(width: 2.5, height: CGFloat(6 + idx * 3))
            }
        }
        .frame(height: 18)
        .animation(.easeOut(duration: 0.12), value: lit)
    }

    static func litBars(for level: Float) -> Int {
        let scaled = min(1, max(0, level) * 5)
        return Int((scaled * Float(barCount)).rounded(.up))
    }
}
