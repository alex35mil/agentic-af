import { type Static, Type } from "typebox"

import { ForgeRecordSchema } from "../integrations/records.js"
import { datePrefix, type TrackerReference } from "./domain.js"

// A Task that ships in parts: several PRs from one issue, one after another. Its `parts` record is a small state
// machine: it works on one part branch at a time, or sits between parts with no branch. The transitions below are
// the only way it changes.

const OneLineSchema = Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" })

/** The current part's PR intent: the forge record plus the part's own PR title, which says what the part does. */
export const PartIntentSchema = Type.Object(
    { ...ForgeRecordSchema.properties, title: OneLineSchema },
    { additionalProperties: false },
)
export type PartIntent = Static<typeof PartIntentSchema>

/** A part that is done with: its PR merged, or it was dropped by closing the PR. */
export const ShippedPartSchema = Type.Object(
    {
        branch: OneLineSchema,
        title: OneLineSchema,
        pullRequest: Type.Object(
            { number: Type.Integer({ minimum: 1 }), url: OneLineSchema },
            { additionalProperties: false },
        ),
        outcome: Type.Enum(["merged", "dropped"], { type: "string" }),
    },
    { additionalProperties: false },
)
export type ShippedPart = Static<typeof ShippedPartSchema>

export const CurrentPartSchema = Type.Union([
    Type.Object(
        { state: Type.Literal("working"), branch: OneLineSchema, forge: Type.Optional(PartIntentSchema) },
        { additionalProperties: false },
    ),
    Type.Object({ state: Type.Literal("between") }, { additionalProperties: false }),
])
export type CurrentPart = Static<typeof CurrentPartSchema>

export const TaskPartsSchema = Type.Object(
    { shipped: Type.Array(ShippedPartSchema), current: CurrentPartSchema },
    { additionalProperties: false },
)
export type TaskParts = Static<typeof TaskPartsSchema>

/** Why a parts transition can't happen, with what the caller needs to report it. */
export type PartTransitionRefusal =
    | { reason: "submitted"; detail: string }
    | { reason: "notWorking"; detail: string }
    | { reason: "notBetween"; detail: string }
    | { reason: "noIntent"; detail: string }
    | { reason: "intentExists"; detail: string }
    | { reason: "branchMismatch"; detail: string }
    | { reason: "branchUsed"; detail: string }

export class PartTransitionError extends Error {
    constructor(readonly refusal: PartTransitionRefusal) {
        super(refusal.detail)
        this.name = "PartTransitionError"
    }
}

const refuse = (refusal: PartTransitionRefusal): never => {
    throw new PartTransitionError(refusal)
}

/** What happens to a Task in parts. */
export type PartEvent =
    | { kind: "intentSaved"; intent: PartIntent }
    | { kind: "closed"; pullRequest: ShippedPart["pullRequest"]; outcome: ShippedPart["outcome"] }
    | { kind: "discarded" }
    | { kind: "nextStarted"; branch: string }

/** The parts record a Task starts with when it's marked: working on the Task's own branch, nothing shipped. */
export function partsStarted(branch: string): TaskParts {
    return { shipped: [], current: { state: "working", branch } }
}

/** The next state of a Task in parts after an event, or a typed refusal. */
export function nextParts(parts: TaskParts, event: PartEvent): TaskParts {
    const current = parts.current
    switch (event.kind) {
        case "intentSaved":
            if (current.state !== "working")
                return refuse({ reason: "notWorking", detail: "between parts there's no branch to open a PR for" })
            if (current.forge)
                return refuse({
                    reason: "intentExists",
                    detail: "this part already has PR intent; reconcile it instead of creating a replacement",
                })
            if (event.intent.head !== current.branch)
                return refuse({
                    reason: "branchMismatch",
                    detail: `the PR head ${event.intent.head} isn't the current part's branch ${current.branch}`,
                })
            return { ...parts, current: { ...current, forge: event.intent } }
        case "closed":
            if (current.state !== "working")
                return refuse({ reason: "notWorking", detail: "between parts no part PR is open to record" })
            if (!current.forge)
                return refuse({ reason: "noIntent", detail: "the current part has no PR intent, so no PR to record" })
            return {
                shipped: [
                    ...parts.shipped,
                    {
                        branch: current.branch,
                        title: current.forge.title,
                        pullRequest: event.pullRequest,
                        outcome: event.outcome,
                    },
                ],
                current: { state: "between" },
            }
        case "discarded":
            if (current.state !== "working")
                return refuse({ reason: "notWorking", detail: "between parts there's no part branch to discard" })
            if (current.forge)
                return refuse({
                    reason: "submitted",
                    detail: "the current part has a PR; drop it by closing the PR instead of discarding the branch",
                })
            return { ...parts, current: { state: "between" } }
        case "nextStarted":
            if (current.state !== "between")
                return refuse({
                    reason: "notBetween",
                    detail: `the part on ${current.state === "working" ? current.branch : ""} isn't finished; record, drop, or discard it first`,
                })
            if (parts.shipped.some((part) => part.branch === event.branch))
                return refuse({ reason: "branchUsed", detail: `an earlier part already used ${event.branch}` })
            return { ...parts, current: { state: "working", branch: event.branch } }
    }
}

/** Whether a Task in parts may be set Done: between parts, with at least one merged part. */
export function partsDoneRefusal(parts: TaskParts): string | undefined {
    switch (parts.current.state) {
        case "working":
            return `the part on ${parts.current.branch} isn't finished: ship, drop, or discard it before Done`
        case "between":
            return parts.shipped.some((part) => part.outcome === "merged")
                ? undefined
                : "no part has merged yet, so the Task delivered nothing; ship a part or cancel the Task"
    }
}

/** The token a tracker reference puts in branch names: `465`, `ale-28`, or a local Task's date. */
function referenceToken(reference: TrackerReference): string {
    switch (reference.provider) {
        case "github":
            return String(reference.issueNumber)
        case "linear":
            if ("identifier" in reference) return reference.identifier.toLowerCase()
            return datePrefix(reference.projectCreatedAt)
        case "local":
            return datePrefix(reference.createdAt)
    }
}

/**
 * The prefix every part branch shares: the Task's branch name up to and including its reference and the dash after
 * it (`465-`, `alex/465-`, `alex/ale-28-`). The reference starts the name or follows a `/`.
 */
export function partBranchPrefix(taskBranch: string, reference: TrackerReference): string {
    const token = `${referenceToken(reference)}-`
    const lower = taskBranch.toLowerCase()
    for (let at = lower.indexOf(token); at >= 0; at = lower.indexOf(token, at + 1))
        if (at === 0 || lower[at - 1] === "/") return taskBranch.slice(0, at + token.length)
    throw new Error(`the Task branch ${taskBranch} doesn't carry its reference ${token.slice(0, -1)}`)
}

/** A part's slug: its branch after the shared prefix. */
export function partSlug(branch: string, prefix: string): string {
    if (!branch.startsWith(prefix) || branch.length === prefix.length)
        throw new Error(`the part branch ${branch} doesn't start with the Task's prefix ${prefix}`)
    return branch.slice(prefix.length)
}

/** The directory a finished part's result and review rounds are archived in: `parts/<NN>-<slug>`. */
export function partArchiveName(position: number, branch: string, prefix: string): string {
    return `${String(position).padStart(2, "0")}-${partSlug(branch, prefix)}`
}

export const PARTS_DIR = "parts"

/** Problems with a parts record against its Task's branch contract, for the metadata check. */
export function partsProblems(parts: TaskParts, taskBranch: string, base: string, prefix: string): string[] {
    const problems: string[] = []
    const branches = parts.shipped.map((part) => part.branch)
    const current = parts.current
    switch (current.state) {
        case "working":
            branches.push(current.branch)
            if (parts.shipped.length === 0 && current.branch !== taskBranch)
                problems.push(`the first part works on the Task's branch ${taskBranch}, not ${current.branch}`)
            if (current.forge && (current.forge.head !== current.branch || current.forge.target !== base))
                problems.push("the current part's PR intent must run from its branch to the Task's base")
            break
        case "between":
            break
    }
    if (new Set(branches).size !== branches.length) problems.push("part branches must be distinct")
    if (branches.length && branches[0] !== taskBranch)
        problems.push(`the first part's branch must be the Task's branch ${taskBranch}`)
    for (const branch of branches)
        if (branch !== taskBranch && (!branch.startsWith(prefix) || branch === prefix))
            problems.push(`the part branch ${branch} doesn't start with the Task's prefix ${prefix}`)
    return problems
}
