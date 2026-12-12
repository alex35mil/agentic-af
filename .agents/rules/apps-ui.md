---
paths:
    - "apps/**"
---

# Apps UI: Piton's components only

Every screen, control, and surface the apps draw is built from Piton's own components and theme
(`apps/packages/PitonUI/Sources/Components/`, the theme's tokens), never assembled from SwiftUI's default chrome.

- **Use the components.** Buttons are `PitonButton` styles, fields `PitonTextField`/`PitonSearchField`, lists
  `PitonRow`, menus `PitonMenuList`, selects (dropdowns) `PitonSelect`, steppers `PitonStepper`, toggles, segmented controls, badges, keycaps, sections,
  cards, spinners (`PitonSpinner`, for any working or loading state), banners, overlays, toasts, empty states, and pickers (`PitonPicker`, a searchable list over the window) are the components of those names; code (highlighted
  blocks, files, diffs) is `PitonCode`, and Markdown is `PitonMarkdown`. Colors, fonts,
  spacing, corners, and borders come from the theme (`@Environment(\.theme)`), never literals.
- **No default system chrome in a Piton surface:** no `.borderedProminent`/`.bordered` buttons, system `Menu` or
  `Picker` styles, `List`/`Form` default rows, `.toolbar` items drawn as the system's (Liquid Glass) buttons,
  `.navigationTitle` as a screen's title, or `ProgressView` spinners (`PitonSpinner` replaces them). System
  presentation (a sheet, a popover) is fine; what's drawn in it is Piton's.
- **Missing a component? Build it first.** When a screen needs something the library doesn't have, add the component
  (or extend one) in `Components/`, themed by tokens, then use it. Never inline a one-off look in the screen.
- **Touching a screen moves it on.** A change to a screen that still uses default chrome moves the part it touches onto
  the components, or says why it can't in the same change.
- **Labels have no articles.** Action titles, menu entries, buttons, section titles, and badges drop "a", "an", and
  "the": "Empty Prompt in New Worker", "From Tracker", "In Worker". Sentences (placeholders, errors, explanations)
  keep them.
- **Keyboard and touch are both designed.** Keyboard flows (pickers, ⌘K, arrow keys) are the Mac's and an iPad's
  with a keyboard; on touch, a flow gets its own touch design, not the keyboard UI shrunk.
