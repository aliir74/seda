#!/usr/bin/env bash
# Seda records while a meeting app uses the same mic. Voice processing and device-level writes change the
# physical mic for every app: on 2026-12-22 they cut the user's voice in live calls. Seda must stay a plain,
# shared reader, so this lint blocks the APIs that reconfigure, duck or seize an audio device.
set -euo pipefail
cd "$(dirname "$0")/.."

pattern='setVoiceProcessingEnabled|voiceProcessingOtherAudioDucking|VoiceProcessingIO|AudioDeviceDuck|AudioObjectSetPropertyData|AudioUnitSetProperty|HogMode|\.muted(WhenTapped)?\b.*[tT]ap|muteBehavior *= *\.muted'
if hits=$(grep -rnE "$pattern" Sources); then
  echo "❌ Audio code that changes the shared mic or speaker for other apps:"
  echo "$hits"
  exit 1
fi
echo "✅ Mic capture stays a plain shared reader"
