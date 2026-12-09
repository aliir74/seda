#!/usr/bin/env bash
# Regenerates Resources/AppIcon.icns from Resources/Icon/AppIcon.svg.
# Uses Quick Look (WebKit) to rasterize: ImageMagick's built-in SVG renderer drops gradients and arcs.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${ROOT_DIR}/Resources/Icon/AppIcon.svg"
OUT="${ROOT_DIR}/Resources/AppIcon.icns"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

qlmanage -t -s 1024 -o "${WORK}" "${SRC}" >/dev/null 2>&1
MASTER="${WORK}/AppIcon.svg.png"
[[ -f "${MASTER}" ]] || { echo "Quick Look failed to render ${SRC}" >&2; exit 1; }

SET="${WORK}/AppIcon.iconset"
mkdir -p "${SET}"
for size in 16 32 128 256 512; do
  sips -z "${size}" "${size}" "${MASTER}" --out "${SET}/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "${double}" "${double}" "${MASTER}" --out "${SET}/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "${SET}" -o "${OUT}"
echo "Wrote ${OUT}"
