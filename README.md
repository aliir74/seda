<img src="docs/assets/app-icon.png" width="128" alt="Seda app icon">

# Seda

[![GitHub Sponsors](https://img.shields.io/badge/sponsor-30363D?style=for-the-badge&logo=GitHub-Sponsors&logoColor=#EA4AAA)](https://github.com/sponsors/aliir74)
[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-ffdd00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=black)](https://www.buymeacoffee.com/aliir74)

Native macOS (14.2+) menu bar meeting recorder and transcription app built in Swift 6 and SwiftUI.

## Highlights

- **Call detection:** Seda asks before recording scheduled meetings by default. It recognizes mic activity from Ardia, Chrome, Arc, Safari, Zoom, Slack, Discord and Teams. After detecting a call it stops when the call mic stays inactive for 20 seconds by default. If you press Record and no call is detected, press Stop to finish.
- **Repeat recordings:** Record the same meeting again and Seda saves a separate audio file and note with a numbered suffix. Renaming a speaker or transcribing again keeps that recording's files together.
- **Dual-channel capture:** Local microphone (shared, so it never interrupts the meeting app's own mic) on Left + system audio via Core Audio Process Taps (no Screen Recording permission) on Right, saved as stereo `.m4a`.
- **Direct Google Calendar OAuth (multi-account):** Loopback PKCE OAuth 2.0 with refresh tokens in macOS Keychain.
- **Persian + English code-switching:** Splits stereo channels before calling ElevenLabs Scribe v2 (`Ch0` local without diarization, `Ch1` remote with diarization) and merges utterances chronologically.
- **Speaker attribution:** Deterministic naming for you (`Ch0`) and 1-1 calls, LLM attendee inference for 3+ speaker calls, and 1-click inline renaming in the Split-Pane Native Inspector.
- **Surgical Obsidian export:** Routes transcripts by calendar/title rules, co-locates `.m4a` beside the markdown file by default (configurable), and updates frontmatter + fenced transcript blocks in place without touching your manual notes.
- **After-meeting automation (optional):** Settings → Automation hands each finished recording to an AI agent with your own prompt: a new T3 Code thread (runs `t3-dispatch` in the background by default), or an interactive Claude Code or Codex session in Terminal. Placeholders such as `{{transcript_path}}` and `{{audio_path}}` fill in the meeting; the launch command is editable.

## Permissions

Open **Settings → Permissions** to request microphone access and notifications. If you already declined, use the row’s Settings button to change the decision in macOS. Click a T3 handoff notification to open the thread. The banner shows the meeting title only.

Play sound in another app and click **Test** to request system audio access. The test discards samples and stops within three seconds of capture. Silence alone cannot tell Seda whether access was denied. **Check** requests access to a configured folder and checks that it is writable without creating a file.

### Keeping access across updates

Build on the same Mac with the same signing identity. You may have to approve access once after switching from an older ad hoc build. For distribution, set `CODESIGN_IDENTITY` to your Developer ID Application identity. Without it, the build script creates a self-signed identity in `~/Library/Application Support/Seda Signing` and reuses it for future builds. Keep that folder private and back it up securely. The key stays outside the app. Local signing does not provide Apple notarization.

## Build, Test & Quality Gates

```bash
# Run unit + UI tests (works with CommandLineTools, no full Xcode needed)
swift test --disable-xctest --enable-swift-testing --no-parallel

# Run local checks on macOS with Xcode (Swift 6.1 or later) and Python 3.9+
bash .github/check.sh

# Build Seda.app bundle (debug builds use bundle ID com.aliirani.seda.dev;
# BUILD_CONFIG=release builds the real com.aliirani.seda app)
./scripts/build-app.sh

# Launch with sample bilingual fixtures (never touches your vault)
open -n .build/Seda.app --args --demo
```

The local check runs Swift formatting, the 99% declaration heuristic, theme and microphone source checks, coverage gate tests, a release build with warnings as errors, and the Swift suite. Keychain tests use in-memory operations. The app renders demo previews in a temporary home. Bundle signing runs separately.

Every tracked Swift file in `Sources` must reach 100% of LLVM lines, functions and regions. Missing files and empty metrics fail. Swift does not emit branch counters. The gate checks branches if present.

## GitHub Branch Protection Ruleset

[ci.yml](.github/workflows/ci.yml) runs `Type Coverage (>= 99%)`, `Unit + UI Test Coverage` and `quality` on every PR and push to `main`. Once pushed to GitHub, apply the matching branch ruleset on `main`:

```bash
./scripts/setup-github-rules.sh <owner/repo>
```

## Google Calendar OAuth Setup

1. Create a **Desktop app** OAuth 2.0 Client ID in Google Cloud Console with the **Google Calendar API** enabled.
2. In **OAuth consent screen**, publish the app to **In production** (or stay in Testing if you are fine re-authenticating every 7 days).
3. Open **Seda → Settings → Calendars**, paste your Client ID and Client Secret, and click **Connect Google Account**.

## Support This Project

If you find this project useful, consider supporting its development:

- Star this repo
- Report bugs and submit PRs
- [Sponsor on GitHub](https://github.com/sponsors/aliir74) or [Buy me a coffee](https://www.buymeacoffee.com/aliir74)
