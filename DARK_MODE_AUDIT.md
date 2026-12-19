# Dark Mode Audit

## Result

Legacy light-only surfaces and text colors now use the active Material `ColorScheme`. The existing Today screen keeps its separate `TodayColors` theme extension and green identity. This is a source-level audit; device screenshots and accessibility testing on physical hardware remain outstanding.

## Screen and component changes

| Area | Theme-aware behavior |
|---|---|
| Sign in, sign up, forgot password, verify email | Dynamic scaffold, text, input fills, icon and button foreground/background colors |
| Add/edit medicine | Theme-based inputs, dates, selection surfaces, outlines, app bars and buttons |
| Medicine details | Theme-based cards, AI explanation sheet/disclaimer, text, errors and actions |
| History | Theme-based list/filter surfaces and status colors |
| Refill tracker | Theme-based app bar, cards, buttons, empty state and stock status colors |
| Profile/edit profile/settings | Theme-based profile surfaces, menu icons, forms, theme selector, destructive actions and dialogs |
| Schedule | Calendar header now uses the theme primary/on-primary colors; schedule statuses use explicit contrasting foregrounds |
| Shared text field/button/progress widgets | Dynamic input, surface, outline, primary and progress colors |
| Medicine color markers | Foreground icons/checks choose a readable light or dark color based on the selected swatch |
| Today/home | Existing `TodayColors` extension remains responsible for light/dark palette and is unchanged in identity |
| AI assistant/scanner/medicine hub | Existing scheme-based surfaces retained; scanner review fields inherit the application input theme |

Semantic status colors remain intentional: taken, missed, low-stock, and error states use theme semantic colors. White is retained only where it contrasts with a colored surface (for example, on a dark custom swatch); black shadow values are used only for subtle card shadows.

## Validation

- `flutter analyze --no-pub`: passed with no issues.
- Widget test verifies `AppTextField` uses the active light and dark `surfaceContainerLowest`.
- Existing widget tests continue to exercise dose/status semantics in light and dark themes.
- No Android emulator or Android/iOS device was available for screenshot, system-bar, notification, or platform-native dialog review. Review these on representative devices before release.
