import type { EntityStatus } from "../__lib/entity.js"
import type { GitHubForge, TrackerConfig } from "./config.js"
import { requireTrackerItem } from "./records.js"

/** The entity has a tracker item, and it belongs to the configured tracker. */
export function assertEntityTracker(status: EntityStatus, configured: TrackerConfig): void {
    const tracker = requireTrackerItem(status.tracker, "this tracker step")
    if (tracker.provider !== configured.provider)
        throw new Error(`${status.slug} is bound to ${tracker.provider}, not the configured tracker`)
    if (
        tracker.provider === "github" &&
        configured.provider === "github" &&
        !sameRepository(tracker.repository, configured.repository)
    )
        throw new Error(`${status.slug} tracker repository differs from the configured repository`)
}

/** The entity's saved PR intent, when it has one, belongs to the configured forge. */
export function assertEntityForge(status: EntityStatus, forge: GitHubForge): void {
    const saved = (() => {
        switch (status.entity) {
            // A Task in parts keeps the current part's intent; between parts there's none.
            case "task": {
                const current = status.parts?.current
                if (!current) return status.forge
                switch (current.state) {
                    case "working":
                        return current.forge
                    case "between":
                        return undefined
                }
            }
            // A parent's PR ships its umbrella branch, so its intent lives there.
            case "epic":
            case "parentTask":
                return status.umbrella?.forge
        }
    })()
    if (saved && !sameRepository(saved.repository, forge.repository))
        throw new Error(`${status.slug} forge repository differs from the configured repository`)
}

// A Project is identified by owner login and number; logins are unique across users and organizations,
// so `owner_type` is only a hint the server detects when absent. A passed `owner_type` must still match.
export function matchesGitHubProjectAddress(
    args: Record<string, unknown>,
    project: { owner: string; ownerType: "user" | "org"; number: number },
): boolean {
    return (
        typeof args.owner === "string" &&
        args.owner.toLowerCase() === project.owner.toLowerCase() &&
        args.project_number === project.number &&
        (args.owner_type === undefined || args.owner_type === project.ownerType)
    )
}

export function sameRepository(left: { owner: string; repo: string }, right: { owner: string; repo: string }) {
    return (
        left.owner.toLowerCase() === right.owner.toLowerCase() && left.repo.toLowerCase() === right.repo.toLowerCase()
    )
}
