import SwiftUI

struct MeetingReminderView: View {
    let title: String
    var expired = false
    let record: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "calendar")
                    .foregroundStyle(SedaTheme.textSecondary)
                Text(expired ? "Meeting ended" : "Meeting starting").font(.headline)
                Spacer()
                Button(action: dismiss) {
                    Image(systemName: "xmark").frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss meeting reminder")
            }
            Text(title).font(.title3.weight(.medium)).lineLimit(2).help(title)
            if expired {
                Button("Close", action: dismiss)
            } else {
                HStack(spacing: 16) {
                    Button(action: record) {
                        Label("Start recording", systemImage: "record.circle")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(SedaTheme.onAccent)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(SedaTheme.indigo, in: Capsule())
                    }
                    Button("Don't record", action: dismiss)
                        .foregroundStyle(SedaTheme.textSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(width: 340)
        .foregroundStyle(SedaTheme.textPrimary)
        .background(SedaTheme.popoverBackground, in: RoundedRectangle(cornerRadius: 16))
    }
}
