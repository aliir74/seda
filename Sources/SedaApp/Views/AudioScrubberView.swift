@preconcurrency import AVFoundation
import SwiftUI

@MainActor
@Observable
final class AudioPlayerController {
    var isPlaying: Bool = false
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var hasAudioFile: Bool = false

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var loadedPath: String?

    func load(audioPath: String?, fallbackDuration: TimeInterval) {
        if loadedPath == audioPath {
            if duration == 0 { duration = fallbackDuration }
            return
        }
        stop()
        loadedPath = audioPath
        duration = fallbackDuration
        currentTime = 0

        guard let audioPath, FileManager.default.fileExists(atPath: audioPath) else {
            hasAudioFile = false
            return
        }
        do {
            let p = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: audioPath))
            p.prepareToPlay()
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
        } else {
            player.play()
            isPlaying = true
            startTimer()
        }
    }

    func seek(to time: TimeInterval) {
        let clamped = min(max(0, time), max(duration, 1))
        currentTime = clamped
        player?.currentTime = clamped
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        isPlaying = false
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                if !player.isPlaying {
                    self.isPlaying = false
                    self.timer?.invalidate()
                }
            }
        }
    }
}

struct AudioScrubberView: View {
    @Bindable var player: AudioPlayerController

    var body: some View {
        HStack(spacing: 10) {
            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 14)
            }
            .buttonStyle(.plain)
            .disabled(!player.hasAudioFile)

            Text(formatTime(player.currentTime))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .leading)

            Slider(
                value: Binding(
                    get: { player.currentTime },
                    set: { player.seek(to: $0) }
                ),
                in: 0...max(player.duration, 1)
            )
            .disabled(!player.hasAudioFile)

            Text(formatTime(player.duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
        )
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
