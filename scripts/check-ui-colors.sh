#!/usr/bin/env bash
# Seda's UI is dark-only. Semantic colors (.secondary, Color.primary, NSColor label colors)
# follow the host appearance, and the MenuBarExtra panel stays light on a Light Mode Mac,
# so they render near-black on Seda's dark surfaces. Views must use SedaTheme tokens.
# The render-level guard is Tests/SedaUITests/AppearanceIndependenceTests.swift.
set -euo pipefail
cd "$(dirname "$0")/.."

pattern='\.(foregroundStyle|foregroundColor|tint|fill|stroke)\(\.(primary|secondary|tertiary|quaternary)\b|Color\.(primary|secondary)\b|Color\(nsColor:|NSColor\.(labelColor|secondaryLabelColor|tertiaryLabelColor|textColor|windowBackgroundColor|controlBackgroundColor)'

if hits=$(grep -rnE "$pattern" Sources/SedaUI/Views); then
  echo "❌ Appearance-dependent colors in Sources/SedaUI/Views (use SedaTheme.textPrimary / textSecondary / textMuted / windowBackground):"
  echo "$hits"
  exit 1
fi
echo "✅ No appearance-dependent colors in Sources/SedaUI/Views"
