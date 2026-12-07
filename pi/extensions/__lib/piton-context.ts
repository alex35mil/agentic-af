import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"

// The contract for Piton's one system-prompt section: what a feature contributes, and how it registers. The section's
// owner is `extensions/piton-context`; contributors import only this file. Contributions are gathered on every agent
// run over pi's event bus, so the owner and the contributors may load in any order, and a feature that's off (the
// workflows, the sandbox) simply doesn't contribute.

export const PITON_CONTEXT_EVENT = "piton:context-request"

/** The run a contribution is gathered for. */
export interface ContributionRun {
    cwd: string
}

/**
 * One feature's part of the section.
 * - `id`: a stable name (`workflows`, `project-policies`).
 * - `order`: where it renders; ties break by `id`.
 * - `title`: its heading.
 * - `content`: Piton's own guidance (`note`, counted against the section's budget), or the user's own text that the
 *   session must carry whole (`userContent`, such as Project Policies, not counted).
 */
export interface Contribution {
    id: string
    order: number
    title: string
    content: ContributionContent
}

export type ContributionContent = { kind: "note"; text: string } | { kind: "userContent"; text: string }

/** What the owner sends with each request: the run, and where contributors add their part. */
export interface ContributionRequest {
    run: ContributionRun
    add(contribution: Contribution): void
}

/**
 * Registers a feature's contribution. `contribute` runs on every agent run, during the owner's request, and returns the
 * feature's part for that run, or nothing when it doesn't apply. It must be synchronous: the owner renders the section
 * as soon as the request returns.
 */
export function contributeToPitonContext(
    pi: Pick<ExtensionAPI, "events" | "on">,
    contribute: (run: ContributionRun) => Contribution | undefined,
): void {
    const dispose = pi.events.on(PITON_CONTEXT_EVENT, (data) => {
        const request = data as ContributionRequest
        const contribution = contribute(request.run)
        if (contribution) request.add(contribution)
    })
    pi.on("session_shutdown", () => dispose())
}
