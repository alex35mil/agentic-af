import Testing

@testable import PitonKit

/// A 1800 pt window with a 300 pt sidebar: the detail is 1500 pt from x = 300.
private func layout(
    sidebar: Double = 300, window: Double = 1800, maxWidth: Double = 860,
    panel: ConversationLayout.PanelRequest = .docked(width: 320, minColumn: 400)
) -> ConversationLayout {
    ConversationLayout(
        detailMinX: sidebar, detailWidth: window - sidebar, windowWidth: window, maxWidth: maxWidth, panel: panel)
}

@Test func theColumnIsCenteredOnTheWindowNotTheDetail() {
    let wide = layout()
    // The window's center is x = 900, 600 into the detail: the column spans 170...1030 there.
    #expect(wide == ConversationLayout(leading: 170, width: 860, panel: .docked, area: 1030))
    #expect(wide.leading + 300 + wide.width / 2 == 900)
    // With the sidebar collapsed, the same window: still centered on it.
    let collapsed = layout(sidebar: 0)
    #expect(collapsed.leading + collapsed.width / 2 == 900)
    #expect(collapsed.panel == .docked)
    // No panel: the same column, the area the whole detail.
    #expect(layout(panel: .none) == ConversationLayout(leading: 170, width: 860, panel: .hidden, area: 1500))
}

@Test func aColumnThatDoesntFitCenteredMovesOnlyAsFarAsItMust() {
    // 1600 pt window, 400 pt sidebar: centered, the column would start 30 pt left of the detail. It starts at the
    // detail's edge.
    let tight = layout(sidebar: 400, window: 1600)
    #expect(tight == ConversationLayout(leading: 0, width: 860, panel: .docked, area: 860))
    // 1400 pt window, sidebar collapsed: centered, the column would span 270...1130, and the panel would pass the
    // window's edge. The panel's room ends at 1080, so the column ends there.
    let right = layout(sidebar: 0, window: 1400)
    #expect(right == ConversationLayout(leading: 220, width: 860, panel: .docked, area: 1080))
}

@Test func theColumnNarrowsThenThePanelGoes() {
    // 1100 pt detail: room beside the panel is 780, narrower than the column's 860.
    let narrow = layout(window: 1400)
    #expect(narrow == ConversationLayout(leading: 0, width: 780, panel: .docked, area: 780))
    // 700 pt detail: 380 beside the panel, under the minimum 400. No panel; the column takes the whole detail.
    let narrower = layout(window: 1000)
    #expect(narrower == ConversationLayout(leading: 0, width: 700, panel: .hidden, area: 700))
    // A 0-wide detail (the window opening): nothing negative.
    let empty = layout(sidebar: 0, window: 0)
    #expect(empty == ConversationLayout(leading: 0, width: 0, panel: .hidden, area: 0))
}
