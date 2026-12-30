@preconcurrency import AVFoundation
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
    private var timer: Timer?
    private var loadedPath: String?

    init(open: @escaping (URL) throws -> any ReviewAudioPlaying = { try AVAudioPlayer(contentsOf: $0) }) {
        self.open = open
    }

    func load(audioPath: String?, fallbackDuration: TimeInterval) {
        if player != nil, loadedPath == audioPath {
            if duration == 0 { duration = fallbackDuration }
            return
        }
        stop()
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
        let clamped = min(max(0, time), max(duration, 0))
        currentTime = clamped
        player?.currentTime = clamped
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        loadedPath = nil
        hasAudioFile = false
        isPlaying = false
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] tick in
            // scheduledTimer runs on the main run loop where we created it.
            MainActor.assumeIsolated {
                guard let self, let player = self.player else {
                    tick.invalidate()
                    return
                }
                self.currentTime = player.currentTime
                if !player.isPlaying {
                    self.isPlaying = false
                    tick.invalidate()
                    self.timer = nil
                }
            }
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
        var value = UInt64(abs(seed.hashValue)) &+ 0x9e37_79b9_7f4a_7c15
        return (0..<64).map { i in
            value = value &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let norm = Double((value >> 33) & 0xFFFF) / Double(0xFFFF)
            let wave = 0.25 + 0.75 * (0.45 * norm + 0.55 * abs(sin(Double(i) * 0.31)))
            return CGFloat(wave)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                player.togglePlayPause()
            } label: {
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

            Text(formatTime(player.currentTime))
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
                            guard player.hasAudioFile, geo.size.width > 0 else { return }
                            let ratio = min(max(value.location.x / geo.size.width, 0), 1)
                            player.seek(to: ratio * player.duration)
                        }
                )
            }
            .frame(height: 26)

            Text(formatTime(player.duration))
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

    private func formatTime(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
