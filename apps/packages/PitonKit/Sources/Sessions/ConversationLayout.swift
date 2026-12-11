import Foundation

/// Where a session's conversation column, and the side panel of the session's widgets docked to its right edge, go in
/// the detail beside the session list. The column is centered on the window, not on the detail: the sidebar doesn't
/// push it off center. When
/// the detail can't hold the column centered (a narrow window, a wide sidebar), the column keeps its width and moves
/// only as far as it must; when the detail is narrower than the column, the column takes all of it. The panel needs
/// the column to keep at least its minimum width beside it, else it isn't shown.
///
/// Lengths are points, in the detail's coordinates: 0 is the detail's leading edge.
public struct ConversationLayout: Equatable, Sendable {
    /// From the detail's leading edge to the column's.
    public let leading: Double
    public let width: Double
    public let panel: Panel
    /// The conversation's area, from the detail's leading edge: the scroll view spans it, so its scroll bar sits at
    /// the panel's edge when the panel is shown, at the detail's otherwise.
    public let area: Double

    public enum Panel: Equatable, Sendable {
        case hidden
        /// Right after the column, at `leading + width`.
        case docked
    }

    /// What the panel asks for.
    public enum PanelRequest: Equatable, Sendable {
        /// No panel: no session selected, or a touch device (its panel slides over the conversation instead).
        case none
        /// Docked, `width` wide, beside a column at least `minColumn` wide.
        case docked(width: Double, minColumn: Double)
    }

    /// - Parameters:
    ///   - detailMinX: the detail's leading edge in the window (the sidebar's width while it's shown).
    ///   - detailWidth: the detail's width.
    ///   - windowWidth: the window's width.
    ///   - maxWidth: the widest the column gets (`[layout] column_max_width`).
    public init(detailMinX: Double, detailWidth: Double, windowWidth: Double, maxWidth: Double, panel: PanelRequest) {
        let center = windowWidth / 2 - detailMinX
        // The column in `room` points from the detail's leading edge: its width, centered on the window as far as it
        // fits.
        func place(in room: Double) -> (leading: Double, width: Double) {
            let room = max(room, 0)
            let width = min(maxWidth, room)
            return (min(max(center - width / 2, 0), room - width), width)
        }
        switch panel {
        case .docked(let panelWidth, let minColumn) where detailWidth - panelWidth >= minColumn:
            let column = place(in: detailWidth - panelWidth)
            self.init(leading: column.leading, width: column.width, panel: .docked, area: column.leading + column.width)
        case .docked, .none:
            let column = place(in: detailWidth)
            self.init(leading: column.leading, width: column.width, panel: .hidden, area: max(detailWidth, 0))
        }
    }

    init(leading: Double, width: Double, panel: Panel, area: Double) {
        self.leading = leading
        self.width = width
        self.panel = panel
        self.area = area
    }
}
