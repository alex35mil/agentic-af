import CoreGraphics
import Foundation
import Testing

@testable import Mermaid

#if canImport(UIKit)
    import UIKit
#else
    import AppKit
#endif

private let theme = DiagramTheme(background: .black, foreground: .white, transparent: true)

/// One sample per drawn type, and a few with the syntax agents reach for.
private let samples: [String] = [
    """
    graph TD
     subgraph ci [CI Pipeline]
     A[Push Code] --> B{Tests Pass?}
     B -->|Yes| C[Build Image]
     B -->|No| D[Fix & Retry]
     D -.-> A
     end
     C --> E([Deploy Staging])
     E --> F{QA Approved?}
     F -->|Yes| G((Production))
     F -->|No| D
    """,
    """
    flowchart LR
      client[pi.nvim] -->|attach| daemon((piton daemon))
      daemon --> pi[pi --mode rpc]
      app[Piton app] -->|websocket| daemon
      style app fill:#f9f
      classDef x fill:#f00
      class pi x
      linkStyle 0 stroke:#f00
    """,
    """
    sequenceDiagram
     actor U as User
     participant A as App
     participant D as Daemon
     U->>A: open
     A->>D: view
     D-->>A: state
     loop every delta
     D-->>A: change
     end
     alt ok
     A->>U: show
     else failed
     A-xU: error
     end
     Note over A,D: streaming
     Note right of D: kept
     rect rgb(1,2,3)
     U->>A: r
     end
    """,
    """
    erDiagram
     SESSION ||--o{ MESSAGE : has
     MESSAGE }|..|{ BLOCK : holds
     SESSION {
      string id PK
      string cwd UK
     }
     MESSAGE {
      int seq PK
      text body
      string session_id FK
     }
    """,
    """
    classDiagram
     class Store {
      <<abstract>>
      +sessions: [Session]
      +highlight() void
     }
     Store <|-- LiveStore
     Store *-- Session : owns
     Session ..> Message
     Store "1" --> "*" Session
    """,
    """
    stateDiagram-v2
     [*] --> Idle
     state Running {
      [*] --> Thinking
      Thinking --> Writing
      Writing --> [*]
     }
     Idle --> Running : prompt
     Running --> Idle : done
     state fork <<fork>>
     note right of Idle : waits
     Running --> [*]
    """,
    """
    xychart-beta
     title "Sales"
     x-axis [jan, feb, mar, apr]
     y-axis "Revenue" 0 --> 100
     bar [10, 50, 90, 40]
     line [20, 40, 80, 60]
    """,
    """
    xychart-beta horizontal
     x-axis "Q" 1 --> 10
     bar [1, 2, 3]
    """,
]

private func draw(_ source: String) throws -> MermaidDiagram {
    let diagram = try MermaidDiagram(source: source, theme: theme)
    let width = Int(min(diagram.size.width, 4000))
    let height = Int(min(diagram.size.height, 4000))
    let context = CGContext(
        data: nil, width: max(width, 1), height: max(height, 1), bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    diagram.draw(in: context)
    return diagram
}

/// Every sample parses, lays out at a positive size, and draws.
@Test func mermaidDrawsEachType() throws {
    for sample in samples {
        let diagram = try draw(sample)
        #expect(diagram.size.width > 0 && diagram.size.height > 0, "\(sample.prefix(20))")
    }
}

/// An empty fence, one of comments, and the types it doesn't draw are typed errors.
@Test func mermaidRefusesWhatItDoesntDraw() {
    #expect(throws: MermaidError.empty) { try MermaidDiagram(source: "", theme: theme) }
    #expect(throws: MermaidError.empty) { try MermaidDiagram(source: "%% just a comment\n\n", theme: theme) }
    for (source, type) in [
        ("pie title Pets\n \"Dogs\" : 386", "pie"), ("gantt\n title A", "gantt"), ("mindmap\n root", "mindmap"),
        ("gitGraph\n commit", "gitGraph"), ("journey\n title x", "journey"),
    ] {
        #expect(throws: MermaidError.unsupportedType(type)) { try MermaidDiagram(source: source, theme: theme) }
    }
}

/// A flowchart header without a direction is a parse error, not a crash or an empty diagram.
@Test func mermaidReportsInvalidDiagrams() {
    #expect {
        try MermaidDiagram(source: "graph\n A --> B", theme: theme)
    } throws: { error in
        if case .invalid = error as? MermaidError { true } else { false }
    }
}

/// The x-axis inputs that trapped in upstream's parser (a `]` before the `[`) draw or throw.
@Test func mermaidSurvivesTheXYChartCrash() {
    let crashes = [
        "xychart-beta\n title \"T\"\n x-axis ][a, b, c]\n y-axis \"Y\" 0 --> 10\n bar [1, 5, 9]",
        "xychart-beta\n x-axis ;a, b c][\n bar [1, 5, 9]",
        "xychart-bet\n titl- \"T\"\n x-axis ][a, b c",
        "xychart-beta\n x-axis][a]\n line [2, ]4, 8]",
        "xychart-beta\n x-axis[a, b]\n bar [1e308, -1e308, 5]",
        "xychart-beta\n y-axis 5 --> 5\n bar [5, 5]",
    ]
    for source in crashes { _ = try? draw(source) }
}

/// Seeded mutations of every sample never trap: each is drawn or refused. `MERMAID_FUZZ_ROUNDS` and
/// `MERMAID_FUZZ_SEED` run a longer or different search.
@Test func mermaidSurvivesMutatedInput() {
    let environment = ProcessInfo.processInfo.environment
    var random = SeededRandom(seed: environment["MERMAID_FUZZ_SEED"].flatMap(UInt64.init) ?? 670)
    let rounds = environment["MERMAID_FUZZ_ROUNDS"].flatMap(Int.init) ?? 3000
    let alphabet = Array("ABxy01-->|[](){}:;\"'%\n  .=*o|<>,")
    for round in 0..<rounds {
        var source = Array(samples[round % samples.count])
        for _ in 0..<Int.random(in: 1...6, using: &random) where !source.isEmpty {
            let at = Int.random(in: 0..<source.count, using: &random)
            switch Int.random(in: 0..<4, using: &random) {
            case 0: source.remove(at: at)
            case 1: source.insert(alphabet.randomElement(using: &random)!, at: at)
            case 2: source[at] = alphabet.randomElement(using: &random)!
            default: source = Array(source[..<at])
            }
        }
        _ = try? draw(String(source))
    }
}

/// Labels are measured in the theme's family: a wider family makes a wider node.
@Test func mermaidMeasuresWithTheThemeFonts() throws {
    let source = "graph LR\n A[Some fairly long label] --> B[Another label]"
    let system = try MermaidDiagram(source: source, theme: theme)
    var mono = theme
    mono.fonts = DiagramFonts(text: .family("Courier New"))
    let wide = try MermaidDiagram(source: source, theme: mono)
    #expect(wide.size.width > system.size.width)
}

/// The theme's size scales the whole diagram: twice the text, twice the diagram.
@Test func mermaidScalesWithTheThemeSize() throws {
    let source = "graph LR\n A[Label] --> B[Other]"
    let base = try MermaidDiagram(source: source, theme: theme)
    var large = theme
    large.fonts = DiagramFonts(size: 26)
    let doubled = try MermaidDiagram(source: source, theme: large)
    #expect(abs(doubled.size.width - base.size.width * 2) <= 2)
    #expect(abs(doubled.size.height - base.size.height * 2) <= 2)
}

/// A deterministic generator, so a failing mutation reproduces.
private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
