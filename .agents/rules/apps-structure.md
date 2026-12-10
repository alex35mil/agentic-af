---
paths:
    - "apps/packages/**"
---

# Apps code structure

All app code lives in two Swift packages: PitonKit (models, the daemon connection, no UI frameworks) and PitonUI
(SwiftUI). Both group their sources by the same feature folders, so one feature's model and its views sit under the
same folder name in each package. Swift packages pick up subfolders, so `apps/Package.swift` doesn't list them.

- **PitonKit:**
  - `Connection/`: the daemon connection and its transports, JSON, request generations.
  - `Protocol/`: the `view` protocol's wire types, one file per area (`Sessions`, `Projects`, `Items`, `State`,
    `Changes`, `Incoming`, `Settings`, `Workspaces`, `Tracker`, `Creation`, `Requests`, `Code`). They mirror the daemon's
    protocol files and change with them, so they stay here rather than in each feature's folder.
  - `Sessions/`, `Drafts/`, `NewSession/`, `Selector/`, `Settings/`, `Theme/`, `Logging/`, `Keyboard/`, `Inspector/`: each
    feature's models.
  - `Code/`: what code views draw (`CodeRow`) and the cache of highlighted code (`CodeHighlights`), shared by every
    surface that shows code; its view is PitonUI's `PitonCode` component.
  - `Markdown/`: Markdown as blocks (`MarkdownDocument`), parsed by segment so a growing message parses only what
    changed; its view is PitonUI's `PitonMarkdown` component.
- **PitonUI:**
  - `Components/` and `Theme/`: the component library and theme (`.agents/rules/apps-ui.md`).
  - `Session/`, `SessionList/`, `NewSession/`, `Settings/`, `Onboarding/`, `Actions/`, `Inspector/` (the full-window
    view, `InspectorFrame` every kind shares, and each kind's content): the feature folders, matching
    PitonKit's where both packages have the feature.
  - `Shared/`: views several features use that aren't components.
- **Mermaid** and **ElkSwift** (`apps/packages/Mermaid/`, `apps/packages/ElkSwift/`): vendored code, each with its
  `LICENSE` and `NOTICES.md` shipped as resources. Mermaid (beautiful-mermaid-swift) is owned: change it as needed,
  mark each change with a `Piton:` comment, and list it in its `NOTICES.md`; its public surface is only `MermaidDiagram`,
  `MermaidError`, `DiagramTheme`, and `DiagramFonts` (with the `BMColor` alias), everything else internal; its tests (`Mermaid/Tests/`) are Piton's style. ElkSwift (EPL-2.0)
  stays unmodified. Both keep their upstream style (format and lint skip them) and build in Swift 5 mode. Only PitonUI
  depends on Mermaid: it draws with UIKit/AppKit.
- **PitonBench** (`apps/packages/PitonBench/`): development tools that are never part of an app. `Fixture/` (the
  `PitonBenchFixture` target: the fixed long conversation, which PitonKit's tests also use) and `Bench/` (the
  `piton-bench` executable, `mise run apps:bench`). It uses PitonUI's public API only.
- **New code** goes in its feature's folder in each package. A new feature gets the same folder name in both. A file
  at a package's `Sources/` root is only the package's entry (`RootView.swift`).
- **One name per concept per layer.** The model in PitonKit takes the concept's name (`NewSessionFlow`). A PitonUI type
  that wraps it is named for what it adds (`NewSessionPickerModel`, the picker's pages and view state), never a second
  name for the same concept.
- **Tests** sit in `PitonKit/Tests/`, one file per model, named after it (`NewSessionFlowTests.swift`). PitonUI's
  window logic that needs no window (the action handler's keys) is tested in `PitonUI/Tests/`, the same way.
