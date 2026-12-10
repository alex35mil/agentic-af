/**
 * Views a tool declares in its result, for clients that draw tool calls (Piton's apps).
 *
 * A tool's `details.view` is an object tagged by `type`. Piton's core validates it against the views it knows
 * (`cli/src/session/tool_view.rs`) and sends it on the tool item, and the apps draw it in place of the tool's usual
 * rendering. A view the core doesn't know, or one that doesn't match, is ignored: the call renders as any other.
 *
 * A tool that calls others (`codemode`) carries their views in its own result as `details.views`, keyed by each nested
 * call's id (`<calling id>/<n>`): pi never keeps a nested call's result, so its view would be lost otherwise.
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

/** The views of the calls a tool made, by each call's id. */
export type NestedViews = Record<string, DeclaredView>

/** The view a result's `details` declares, when it declares one: an object tagged by a string `type`. */
export function declaredView(details: unknown): DeclaredView | undefined {
    if (typeof details !== "object" || details === null) return undefined
    const view = (details as { view?: unknown }).view
    if (typeof view !== "object" || view === null) return undefined
    return typeof (view as { type?: unknown }).type === "string" ? (view as DeclaredView) : undefined
}

/** A calling tool's `details` with its nested calls' views added; unchanged when there are none. */
export function withNestedViews(details: unknown, views: NestedViews): unknown {
    if (!Object.keys(views).length) return details
    const base = typeof details === "object" && details !== null ? details : {}
    return { ...base, views: { ...views } }
}
