#!/usr/bin/env bash
# Seda has a Light and a Dark theme (plus System). Every view color comes from an adaptive
# SedaTheme token, and NSApp.appearance picks the theme. This lint blocks the two ways a view
# escapes that: semantic/system colors and raw literals (white text vanishes on the Light
# theme, a hard-coded dark fill ignores it), and a per-view color-scheme pin.
# The render-level guard is Tests/SedaUITests/ThemeAppearanceTests.swift.
set -euo pipefail
cd "$(dirname "$0")/.."

semantic='\.(foregroundStyle|foregroundColor|tint|fill|stroke)\(\.(primary|secondary|tertiary|quaternary)\b|Color\.(primary|secondary)\b|Color\(nsColor:|NSColor\.(labelColor|secondaryLabelColor|tertiaryLabelColor|textColor|windowBackgroundColor|controlBackgroundColor)'
literal='Color\.(white|black|red|orange|yellow|green|blue|gray|purple|pink)\b|Color\((red|white|hue):|[(:?] *\.(white|black|red|orange|yellow|green|blue|gray|purple|pink)\b'
pin='preferredColorScheme|NSAppearance\(named:'

status=0
for check in "semantic:$semantic" "literal:$literal" "pin:$pin"; do
  name=${check%%:*}; pattern=${check#*:}
  if hits=$(grep -rnE "$pattern" Sources/SedaUI/Views); then
    echo "❌ $name colors in Sources/SedaUI/Views (use SedaTheme tokens; theme comes from NSApp.appearance):"
    echo "$hits"
    status=1
  fi
done
[[ $status == 0 ]] && echo "✅ Sources/SedaUI/Views draws only with SedaTheme tokens"
exit $status
