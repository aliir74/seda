import SedaCore
import SwiftUI

struct TranscriptView: View {
    let meeting: MeetingRecord
    let onSeek: (TimeInterval) -> Void

    var body: some View {
        let utterances = meeting.transcript?.utterances ?? []
        if utterances.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "waveform")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(SedaTheme.textMuted)
                Text(emptyMessage)
                    .font(.subheadline)
                    .foregroundStyle(SedaTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
        } else {
            let groups = meeting.speakerGroups
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(utterances) { utterance in
                    utteranceRow(utterance, groups: groups)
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

    func seekAction(for utterance: Utterance) -> () -> Void {
        { [onSeek, time = utterance.startTime] in onSeek(time) }
    }

    static func colorKey(for mapping: SpeakerMapping?, in groups: [SpeakerGroup]) -> String? {
        guard let mapping else { return nil }
        return groups.first { $0.mappings.contains(mapping) }?.id
    }

    private func utteranceRow(_ utterance: Utterance, groups: [SpeakerGroup]) -> some View {
        let mapping = meeting.speakerMappings.first { $0.speakerId == utterance.speakerId }
        let speakerName = meeting.resolvedSpeakerName(for: utterance.speakerId)
        let needsConfirm = mapping?.needsConfirmation ?? false
        let colorKey = Self.colorKey(for: mapping, in: groups) ?? utterance.speakerId
        let accent = SedaTheme.speakerColor(for: colorKey, needsConfirmation: needsConfirm)
        let isRTL = Self.containsPersianOrArabic(utterance.text)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SpeakerAvatar(name: speakerName, color: accent, size: 20)

                Text(needsConfirm ? "\(speakerName)?" : speakerName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(needsConfirm ? SedaTheme.amberText : SedaTheme.textPrimary)

                if needsConfirm {
                    Text("Unconfirmed")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(SedaTheme.amberText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(SedaTheme.amber.opacity(0.22), in: Capsule())
                }

                Spacer()

                Button(action: seekAction(for: utterance)) {
                    Text(MeetingTime.minutes.label(utterance.startTime))
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(SedaTheme.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(SedaTheme.chipFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Text(utterance.text)
                .font(.system(size: 14.5, weight: .regular))
                .lineSpacing(5)
                .foregroundStyle(SedaTheme.textPrimary)
                .textSelection(.enabled)
                .multilineTextAlignment(isRTL ? .trailing : .leading)
                .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
                .padding(.leading, isRTL ? 8 : 28)
                .padding(.trailing, isRTL ? 4 : 8)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(
            needsConfirm ? SedaTheme.amber.opacity(0.08) : SedaTheme.surfaceElevated,
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(needsConfirm ? SedaTheme.amberText.opacity(0.45) : SedaTheme.hairline, lineWidth: 1)
        )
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
