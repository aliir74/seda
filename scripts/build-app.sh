#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_CONFIG="${BUILD_CONFIG:-debug}"
APP_BUNDLE="${ROOT_DIR}/.build/Seda.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

cd "${ROOT_DIR}"
swift build -c "${BUILD_CONFIG}" --product SedaApp

BIN_PATH="$(swift build -c "${BUILD_CONFIG}" --show-bin-path)/SedaApp"

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BIN_PATH}" "${MACOS_DIR}/SedaApp"
cp "${ROOT_DIR}/Resources/Info.plist" "${CONTENTS_DIR}/Info.plist"
cp "${ROOT_DIR}/Resources/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"
chmod +x "${MACOS_DIR}/SedaApp"

# Only release builds use the real bundle ID. Notification Center looks up the
# banner icon by bundle ID, so an old debug build left in some .build folder
# under com.aliirani.seda can give the installed app's banners its icon (or a
# blank placeholder). Debug builds get their own ID and name.
PLIST="${CONTENTS_DIR}/Info.plist"
if [[ "${BUILD_CONFIG}" != "release" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.aliirani.seda.dev" "${PLIST}"
  /usr/libexec/PlistBuddy -c "Set :CFBundleName Seda Dev" "${PLIST}"
fi

# Fail loudly if the bundle would ship without its icon.
ICON_NAME="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconFile" "${PLIST}")"
if [[ ! -s "${RESOURCES_DIR}/${ICON_NAME}.icns" ]]; then
  echo "error: ${RESOURCES_DIR}/${ICON_NAME}.icns is missing; banners would show a blank icon" >&2
  exit 1
fi

SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"

echo "Built ${APP_BUNDLE} as $(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${PLIST}") (signed with: ${SIGN_IDENTITY})"
