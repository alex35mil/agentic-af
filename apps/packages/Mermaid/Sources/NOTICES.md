# Notices

## beautiful-mermaid-swift

This package's sources are vendored from [beautiful-mermaid-swift](https://github.com/lukilabs/beautiful-mermaid-swift)
at commit `6a23a29e91af8f5b3e9fc09945332ca193bd69ec` (2026-04-27), MIT licensed: Copyright (c) 2026 Craft Docs. The
licence is `LICENSE`, beside this file.

Piton's changes:

- Kept the parsers, layouts, and Core Graphics renderer; removed the ASCII and SVG output, the SwiftUI, AppKit, UIKit,
  and CALayer views, the theme presets and VS Code theme import, the playground, and the tests.
- `MermaidDiagram` and `MermaidError` (`Mermaid.swift`) are the entry point; an unknown diagram type or an empty source
  is an error instead of a flowchart.
- Text is drawn and measured in the theme's font families (`DiagramFonts`, `Fonts.swift`) instead of the system font
  and a character-width estimate; the theme's size scales the drawing, and its line width sets the strokes.
- Only the entry point and the theme are public.
- Labels draw upright in a flipped view (`LabelRenderer`): upstream drew them mirrored there.
- Input that trapped (crashed) or looped without end is guarded: see the `Piton:` comments in the sources.

## elk-swift

The layout engine, [elk-swift](https://github.com/lukilabs/elk-swift), is the `ElkSwift` target beside this one
(`apps/packages/ElkSwift/`), vendored unmodified, with its own notices: a Swift port of the Eclipse Layout Kernel under
the Eclipse Public License 2.0.
