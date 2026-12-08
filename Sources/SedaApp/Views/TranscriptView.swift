import SedaCore
import SwiftUI

struct TranscriptView: View {
    let meeting: MeetingRecord
    let onSeek: (TimeInterval) -> Void
    let onRenameSpeaker: (String, String) -> Void

    var body: some View {
        let utterances = meeting.transcript?.utterances ?? []
        if utterances.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "text.bubble")
                    .font(.largeTitle)
                    .foregroundStyle(.tertiary)
                Text(emptyMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 160)
        } else {
            LazyVStack(alignment: .leading, spacing: 14) {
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
        let isRTL = Self.containsPersianOrArabic(utterance.text)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(needsConfirm ? "\(speakerName)?" : speakerName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(needsConfirm ? .orange : (utterance.channel == 0 ? .primary : .secondary))

                Button {
                    onSeek(utterance.startTime)
                } label: {
                    Text(formatTimestamp(utterance.startTime))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }

            Text(utterance.text)
                .font(.body)
                .textSelection(.enabled)
                .multilineTextAlignment(isRTL ? .trailing : .leading)
                .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
        }
        .padding(.vertical, 2)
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
