# Seda agent rules

## UI colors (dark-only app)
- Every color in `Sources/SedaUI/Views` comes from `SedaTheme` (`textPrimary`, `textSecondary`, `textMuted`, `windowBackground`, the `*Text` accents). Never use semantic colors (`.secondary`, `.tertiary`, `Color.primary`, `Color(nsColor:)`, `NSColor.labelColor`).
- Why: on a Light Mode Mac the `MenuBarExtra` panel ignores `.preferredColorScheme(.dark)`, so semantic colors resolve to near-black on Seda's dark surfaces. `SedaApp` pins `NSApp.appearance` to Dark Aqua as the app-level fix; the tokens keep views correct even without it.
- Each view root sets `.foregroundStyle(SedaTheme.textPrimary)`, so a `Text` with no style still renders light.
- Guards (both run in CI): `scripts/check-ui-colors.sh` (source lint) and `Tests/SedaUITests/AppearanceIndependenceTests.swift` (renders each popover state on a dark host and a simulated light host and requires identical pixels). A new popover state or view gets a case in that test.
