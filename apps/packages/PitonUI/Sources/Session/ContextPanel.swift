import PitonKit
import SwiftUI

/// What's around a session: its work item and pull requests, what its checkout changes, how full its context is, its
/// account's limits, and where it runs. The boxes and their order are `[context] panels` for this device, each Default
/// or Extended as `[context] extended` says; a box's header button switches it in this session alone, until the app
/// quits, without touching the setting. A box with nothing
/// to show (no item, no changes, no stats, no limits) is left out. Starts at the very top of the panel's column, where
/// the conversation's visible area starts under the toolbar.
struct ContextPanel: View {
    let store: Store
    let session: SessionKey
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: theme.space.s + 2) {
                if let context = store.contexts[session] {
                    ForEach(panels, id: \.self) { panel in
                        box(panel, context)
                    }
                } else {
                    PitonProgressBar(active: true)
                }
            }
            // No inset above: it starts where the conversation's area does. The history's inset on the far side; its
            // own cards' inset is the gap on this side.
            .padding(.trailing, theme.space.l)
            .padding(.bottom, theme.space.l)
        }
        .scrollIndicators(.never)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var panels: [ContextBox] { ContextPreferences().panels(store.daemon) }

    @ViewBuilder
    private func box(_ panel: ContextBox, _ context: SessionContext) -> some View {
        switch panel {
        case .work:
            if let work = context.work {
                // The tracker and forge feed this box alone: their failed reads are its warning mark.
                WorkBox(
                    work: work, checkedAt: context.checkedAt, problems: context.problems, extended: extended(.work))
            }
        case .changes:
            if let changes = context.changes { ChangesBox(changes: changes, extended: extended(.changes)) }
        case .context:
            if let usage = context.context { ContextUseBox(usage: usage, extended: extended(.context)) }
        case .limits:
            if let limits = context.limits { LimitsBox(limits: limits) }
        case .environment:
            EnvironmentBox(environment: context.environment, extended: extended(.environment))
        }
    }

    /// A box's mode in this session: switched here, or the setting's.
    private func extended(_ panel: ContextBox) -> Binding<Bool> {
        Binding(
            get: {
                store.contextModes.extended(
                    panel, in: session, defaults: ContextPreferences().extended(store.daemon))
            },
            set: { _ in
                store.contextModes.toggle(
                    panel, in: session, defaults: ContextPreferences().extended(store.daemon))
            })
    }
}
