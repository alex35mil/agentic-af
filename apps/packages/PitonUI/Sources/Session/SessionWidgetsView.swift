import PitonKit
import SwiftUI

/// What's around a session, in widgets: its work item and pull requests, what its checkout changes, how full its
/// context is, its account's limits, and where it runs. The widgets and their order are `[session] widgets` for this
/// device, each Default or Extended as its entry says; a widget's header button switches it in this session alone,
/// until the app quits, without touching the setting. A widget with nothing to show (no item, no changes, no stats, no
/// limits) is left out. Starts at the very top of the side panel's column, where the conversation's visible area starts
/// under the toolbar.
struct SessionWidgetsView: View {
    let store: Store
    let session: SessionKey
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: theme.space.s + 2) {
                if let context = store.contexts[session] {
                    ForEach(list.widgets, id: \.self) { widget in
                        view(widget, context)
                    }
                } else {
                    PitonProgressBar(active: true)
                }
            }
            // No inset above: it starts where the conversation's area does. The conversation's inset on the far side; on
            // this side its own cards' inset, and on the Mac, docked beside it, a little more so the two read apart.
            .padding(.trailing, theme.space.l)
            #if os(macOS)
                .padding(.leading, theme.space.xs)
            #endif
            .padding(.bottom, theme.space.l)
        }
        .scrollIndicators(.never)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var list: SessionWidgetList { SessionWidgetPreferences().widgets(store.daemon) }

    @ViewBuilder
    private func view(_ widget: SessionWidget, _ context: SessionContext) -> some View {
        switch widget {
        case .work:
            if let work = context.work {
                // The tracker and forge feed this widget alone: their failed reads are its warning mark.
                WorkWidget(
                    work: work, checkedAt: context.checkedAt, problems: context.problems,
                    extended: extended(.work, context), extends: SessionWidget.work.extends(in: context))
            }
        case .diff:
            if let diff = context.diff {
                DiffWidget(
                    diff: diff, extended: extended(.diff, context), extends: SessionWidget.diff.extends(in: context))
            }
        case .context:
            if let usage = context.context { ContextWidget(usage: usage, extended: extended(.context, context)) }
        case .limits:
            if let limits = context.limits { LimitsWidget(limits: limits) }
        case .environment:
            EnvironmentWidget(environment: context.environment, extended: extended(.environment, context))
        }
    }

    /// A widget's mode in this session: switched here, or the setting's. Default while extending would show nothing
    /// more (`SessionWidget.extends(in:)`), so an extended widget with nothing to add draws as its default form.
    private func extended(_ widget: SessionWidget, _ context: SessionContext) -> Binding<Bool> {
        guard widget.extends(in: context) else { return .constant(false) }
        return Binding(
            get: { store.widgetModes.extended(widget, in: session, defaults: list.extended) },
            set: { _ in store.widgetModes.toggle(widget, in: session, defaults: list.extended) })
    }
}
