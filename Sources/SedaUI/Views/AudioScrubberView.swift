@preconcurrency import AVFoundation
import SedaCore
import SwiftUI

@MainActor
protocol ReviewAudioPlaying: AnyObject {
    var duration: TimeInterval { get }
    var currentTime: TimeInterval { get set }
    var isPlaying: Bool { get }
    func prepareToPlay() -> Bool
    func play() -> Bool
    func pause()
    func stop()
}

extension AVAudioPlayer: ReviewAudioPlaying {}

@MainActor
@Observable
final class AudioPlayerController {
    var isPlaying: Bool = false
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var hasAudioFile: Bool = false

    private let open: (URL) throws -> any ReviewAudioPlaying
    private var player: (any ReviewAudioPlaying)?
    private(set) var timer: Timer?
    private var loadedPath: String?

    init(open: @escaping (URL) throws -> any ReviewAudioPlaying = { try AVAudioPlayer(contentsOf: $0) }) {
        self.open = open
    }

    private var meetingID: UUID?

    func load(audioPath: String?, fallbackDuration: TimeInterval, meetingID: UUID? = nil) {
        if player != nil, loadedPath == audioPath, self.meetingID == meetingID {
            if duration == 0 { duration = fallbackDuration }
            return
        }
        stop()
        self.meetingID = meetingID
        duration = fallbackDuration
        currentTime = 0

        guard let audioPath, FileManager.default.fileExists(atPath: audioPath) else {
            hasAudioFile = false
            return
        }
        do {
            let p = try open(URL(fileURLWithPath: audioPath))
            _ = p.prepareToPlay()
            loadedPath = audioPath
            player = p
            duration = p.duration > 0 ? p.duration : fallbackDuration
            hasAudioFile = true
        } catch {
            hasAudioFile = false
        }
    }

    // A transcript click or drag can arrive after the Inspector switches meetings.
    @MainActor struct Controls {
        let player: AudioPlayerController
        let meetingID: UUID

        func toggle() {
            guard player.meetingID == meetingID else { return }
            player.togglePlayPause()
        }

        func seek(_ time: TimeInterval) {
            guard player.meetingID == meetingID else { return }
            player.seek(to: time)
        }

        func scrub(x: CGFloat, width: CGFloat) {
            guard player.meetingID == meetingID else { return }
            player.scrub(x: x, width: width)
        }
    }

    func togglePlayPause() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            timer?.invalidate()
            timer = nil
        } else {
            isPlaying = player.play()
            if isPlaying { startTimer() }
        }
    }

    func seek(to time: TimeInterval) {
        guard time.isFinite else { return }
        let clamped = min(max(0, time), max(duration, 0))
        currentTime = clamped
        player?.currentTime = clamped
    }

    func scrub(x: CGFloat, width: CGFloat) {
        guard hasAudioFile, width.isFinite, width > 0, x.isFinite else { return }
        seek(to: min(max(x / width, 0), 1) * duration)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        meetingID = nil
        loadedPath = nil
        hasAudioFile = false
        isPlaying = false
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] tick in
            // scheduledTimer runs on the main run loop where we created it.
            let keepRunning = MainActor.assumeIsolated {
                guard let self, let player = self.player else { return false }
                self.currentTime = player.currentTime
                guard !player.isPlaying else { return true }
                self.isPlaying = false
                self.timer = nil
                return false
            }
            if !keepRunning { tick.invalidate() }
        }
    }
}

/// Modern slim waveform audio scrubber (replaces stock macOS Slider).
struct AudioScrubberView: View {
    @Bindable var player: AudioPlayerController
    let seed: UUID

    private var progress: Double {
        guard player.duration > 0 else { return 0 }
        return min(max(player.currentTime / player.duration, 0), 1)
    }

    private var bars: [CGFloat] {
        // Deterministic pleasing waveform silhouette per meeting
        var value = UInt64(seed.hashValue.magnitude) &+ 0x9e37_79b9_7f4a_7c15
        return (0..<64).map { i in
            value = value &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let norm = Double((value >> 33) & 0xFFFF) / Double(0xFFFF)
            let wave = 0.25 + 0.75 * (0.45 * norm + 0.55 * abs(sin(Double(i) * 0.31)))
            return CGFloat(wave)
        }
    }

    var body: some View {
        let controls = AudioPlayerController.Controls(player: player, meetingID: seed)
        return HStack(spacing: 12) {
            Button(action: controls.toggle) {
                ZStack {
                    Circle()
                        .fill(player.hasAudioFile ? SedaTheme.indigo : SedaTheme.chipFill)
                        .frame(width: 28, height: 28)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(player.hasAudioFile ? SedaTheme.onAccent : SedaTheme.textSecondary)
                        .offset(x: player.isPlaying ? 0 : 1)
                }
            }
            .buttonStyle(.plain)
            .disabled(!player.hasAudioFile)

            Text(MeetingTime.minutes.label(player.currentTime))
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(SedaTheme.textSecondary)
                .frame(width: 40, alignment: .leading)

            GeometryReader { geo in
                let barCount = bars.count
                let spacing: CGFloat = 2.5
                let barWidth = max(2, (geo.size.width - CGFloat(barCount - 1) * spacing) / CGFloat(barCount))
                HStack(alignment: .center, spacing: spacing) {
                    ForEach(Array(bars.enumerated()), id: \.offset) { idx, amp in
                        let frac = Double(idx) / Double(max(1, barCount - 1))
                        let isPlayed = frac <= progress && player.currentTime > 0
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(isPlayed ? SedaTheme.indigoText : SedaTheme.trackFill)
                            .frame(width: barWidth, height: max(4, amp * 24))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            controls.scrub(x: value.location.x, width: geo.size.width)
                        }
                )
            }
            .id(seed)  // Retire the active drag when the Inspector switches meetings.
            .frame(height: 26)

            Text(MeetingTime.minutes.label(player.duration))
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(SedaTheme.textSecondary)
                .frame(width: 40, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(SedaTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(SedaTheme.hairline, lineWidth: 1)
        )
    }

}
