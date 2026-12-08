import SedaCore
import SwiftUI

struct TranscriptView: View {
    let meeting: MeetingRecord
    let onSeek: (TimeInterval) -> Void
    let onRenameSpeaker: (String, String) -> Void

    var body: some View {
        let utterances = meeting.transcript?.utterances ?? []
        if utterances.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "waveform")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(emptyMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
        } else {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(utterances) { utterance in
                    utteranceRow(utterance)
                }
            }
        }
    }

    private var emptyMessage: String {
        switch meeting.status {
        case .recording: return "Recording in progress…"
        case .transcribing: return "Transcribing with ElevenLabs Scribe v2…"
        case .failed: return meeting.lastError ?? "Transcription failed."
        default: return "No transcript utterances available."
        }
    }

    private func utteranceRow(_ utterance: Utterance) -> some View {
        let mapping = meeting.speakerMappings.first { $0.speakerId == utterance.speakerId }
        let speakerName = mapping?.displayName ?? utterance.speakerId
        let needsConfirm = mapping?.needsConfirmation ?? false
        let accent = SedaTheme.speakerColor(for: utterance.speakerId, needsConfirmation: needsConfirm)
        let isRTL = Self.containsPersianOrArabic(utterance.text)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SpeakerAvatar(name: speakerName, color: accent, size: 20)

                Text(needsConfirm ? "\(speakerName)?" : speakerName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(needsConfirm ? SedaTheme.amber : .primary)

                if needsConfirm {
                    Text("Unconfirmed")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SedaTheme.amber)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(SedaTheme.amber.opacity(0.14), in: Capsule())
                }

                Spacer()

                Button {
                    onSeek(utterance.startTime)
                } label: {
                    Text(formatTimestamp(utterance.startTime))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.04), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Text(utterance.text)
                .font(.system(size: 14, weight: .regular))
                .lineSpacing(5)
                .foregroundStyle(.primary.opacity(0.92))
                .textSelection(.enabled)
                .multilineTextAlignment(isRTL ? .trailing : .leading)
                .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
                .padding(.leading, isRTL ? 8 : 28)
                .padding(.trailing, isRTL ? 4 : 8)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            needsConfirm ? SedaTheme.amber.opacity(0.05) : Color.white.opacity(0.025),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(needsConfirm ? SedaTheme.amber.opacity(0.25) : Color.white.opacity(0.05), lineWidth: 1)
        )
    }

    private func formatTimestamp(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    static func containsPersianOrArabic(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0600...0x06FF, 0x0750...0x077F, 0xFB50...0xFDFF, 0xFE70...0xFEFF:
                return true
            default:
                continue
            }
        }
        return false
    }
}
