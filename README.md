# Seda

Native macOS (14.2+) menu bar meeting recorder and transcription app built in Swift 6 and SwiftUI.

## Highlights

- **Dual-channel capture:** Local microphone (with optional macOS VoiceProcessing echo cancellation) on Left + system audio via Core Audio Process Taps (no Screen Recording permission) on Right, saved as stereo `.m4a`.
- **Direct Google Calendar OAuth (multi-account):** Loopback PKCE OAuth 2.0 with refresh tokens in macOS Keychain.
- **Persian + English code-switching:** Splits stereo channels before calling ElevenLabs Scribe v2 (`Ch0` local without diarization, `Ch1` remote with diarization) and merges utterances chronologically.
- **Speaker attribution:** Deterministic naming for you (`Ch0`) and 1-1 calls, LLM attendee inference for 3+ speaker calls, and 1-click inline renaming in the Split-Pane Native Inspector.
- **Surgical Obsidian export:** Routes transcripts by calendar/title rules, co-locates `.m4a` beside the markdown file by default (configurable), and updates frontmatter + fenced transcript blocks in place without touching your manual notes.

## Build & Test

```bash
# Run unit tests (works with CommandLineTools, no full Xcode needed)
swift test --disable-xctest --enable-swift-testing

# Build Seda.app bundle
./scripts/build-app.sh

# Launch with sample bilingual fixtures (never touches your vault)
.build/Seda.app/Contents/MacOS/SedaApp --demo
```

## Google Calendar OAuth Setup

1. Create a **Desktop app** OAuth 2.0 Client ID in Google Cloud Console with the **Google Calendar API** enabled.
2. In **OAuth consent screen**, publish the app to **In production** (or stay in Testing if you are fine re-authenticating every 7 days).
3. Open **Seda → Settings → Calendars**, paste your Client ID and Client Secret, and click **Connect Google Account**.
