/**
 * Views a tool declares in its result, for clients that draw tool calls (Piton's apps).
 *
 * A tool's `details.view` is an object tagged by `type`. Piton's core validates it against the views it knows
 * (`cli/src/session/tool_view.rs`) and sends it on the tool item, and the apps draw it in place of the tool's usual
 * rendering. A view the core doesn't know, or one that doesn't match, is ignored: the call renders as any other.
 *
 * Only the tool's code writes `details`, never the model, so a view is exactly what the tool built. Each view's shape
 * belongs to the tool that owns it (the review view is the review report); this file holds only the convention.
 */

/** A view: its `type`, and the fields that view has. */
export interface DeclaredView {
    type: string
}

/** A tool result's `details` declaring `view`. */
export function withView<V extends DeclaredView>(view: V): { view: V } {
    return { view }
}
