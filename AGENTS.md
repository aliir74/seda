# Seda agent rules

## UI colors (Light, Dark and System themes)
- Every color in `Sources/SedaUI/Views` comes from `SedaTheme` (`textPrimary`, `textSecondary`, `textMuted`, `windowBackground`, `popoverBackground`, `chipFill`, `trackFill`, `onAccent`, the `*Text` accents). Each token has a light and a dark value. Never use semantic colors (`.secondary`, `Color.primary`, `Color(nsColor:)`) or literals (`.white`, `Color.black`, `Color(red:)`) in views; add a token instead.
- The theme comes only from `NSApp.appearance`, set by `SedaAppearance.apply` from `config.appearance` (System = `nil`, Light = Aqua, Dark = Dark Aqua). `AppState.config`'s `didSet` re-applies it. Never pin a view with `.preferredColorScheme` or a window/panel with `NSAppearance(named:)`: the `MenuBarExtra` panel ignores `.preferredColorScheme`, and a pin breaks the other theme.
- Each view root sets `.foregroundStyle(SedaTheme.textPrimary)`, so a `Text` with no style still renders in the theme's text color.
- Guards (both run in CI): `scripts/check-ui-colors.sh` (source lint for semantic colors, literals and pins) and `Tests/SedaUITests/ThemeAppearanceTests.swift` (renders each view in Light and Dark and requires a light and a dark result; checks every text token for 4.5:1 contrast on both themes). A new popover state or view gets a case in that test.
